//! Recording-local edits. A batch changes speaker attribution only, so passage
//! indexes used by actions, minutes and replay never move during a split or merge.
use crate::{storage::Storage, transcript_import::TranscriptUtterance, CoreError};
use rusqlite::{params, OptionalExtension, TransactionBehavior};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::{BTreeSet, HashMap};

#[derive(Debug, Clone, Serialize, uniffi::Record)]
pub struct SpeakerPassage {
    pub original: Option<String>,
    pub passage: TranscriptUtterance,
    pub corrected: bool,
    pub uncertain: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SpeakerReview {
    pub revision: String,
    pub passages: Vec<SpeakerPassage>,
    pub can_undo: bool,
}

fn invalid(error: impl std::fmt::Display) -> CoreError {
    CoreError::IoError(format!("Speaker review: {error}"))
}

type KeyedPassages = Vec<(i64, TranscriptUtterance)>;

impl Storage {
    pub(crate) fn migrate_speaker_review(&self) -> Result<(), CoreError> {
        self.conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS speaker_edits (
                transcription_id TEXT NOT NULL REFERENCES transcriptions(id) ON DELETE CASCADE,
                batch INTEGER NOT NULL,
                passage INTEGER NOT NULL,
                display_name TEXT,
                PRIMARY KEY(transcription_id,batch,passage));
             CREATE INDEX IF NOT EXISTS idx_speaker_edits_passage
                ON speaker_edits(transcription_id,passage,batch);
             CREATE VIEW IF NOT EXISTS current_speaker_edits AS
                SELECT e.* FROM speaker_edits e WHERE e.batch=(
                    SELECT max(b.batch) FROM speaker_edits b
                    WHERE b.transcription_id=e.transcription_id AND b.passage=e.passage);
             CREATE TRIGGER IF NOT EXISTS forget_segment_speaker AFTER DELETE ON transcript_segments
             BEGIN
                DELETE FROM speaker_edits WHERE transcription_id=OLD.transcription_id AND passage=OLD.id;
             END;"
        ).map_err(invalid)
    }

    /// Positive keys follow local segment IDs even when more chunks arrive.
    /// Negative keys follow the immutable provider order, including untimed turns.
    pub(crate) fn source_passages(
        &self,
        id: &str,
        require_import: bool,
    ) -> Result<KeyedPassages, CoreError> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT utterances FROM transcript_origins WHERE transcription_id=?1",
                [id],
                |r| r.get(0),
            )
            .optional()
            .map_err(invalid)?;
        if let Some(json) = json {
            let rows: Vec<TranscriptUtterance> = serde_json::from_str(&json).map_err(invalid)?;
            return Ok((1_i64..)
                .zip(rows)
                .map(|(index, row)| (-index, row))
                .collect());
        }
        if require_import {
            return Err(invalid("Missing imported transcript"));
        }
        let mut query = self
            .conn
            .prepare(
                "SELECT id,text,speaker,start_secs,end_secs FROM transcript_segments
             WHERE transcription_id=?1 ORDER BY start_secs,id",
            )
            .map_err(invalid)?;
        let rows = query
            .query_map([id], |r| {
                Ok((
                    r.get(0)?,
                    TranscriptUtterance {
                        text: r.get(1)?,
                        speaker: r.get(2)?,
                        start_secs: Some(r.get(3)?),
                        end_secs: Some(r.get(4)?),
                    },
                ))
            })
            .map_err(invalid)?;
        rows.collect::<Result<_, _>>().map_err(invalid)
    }

    pub(crate) fn reviewed_passages(
        &self,
        id: &str,
        require_import: bool,
    ) -> Result<Vec<(i64, SpeakerPassage)>, CoreError> {
        let rows = self.source_passages(id, require_import)?;
        let aliases = self.speaker_aliases(id)?;
        let mut query = self
            .conn
            .prepare(
                "SELECT passage, display_name FROM current_speaker_edits
             WHERE transcription_id=?1 AND display_name IS NOT NULL",
            )
            .map_err(invalid)?;
        let edits = query
            .query_map([id], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))
            .map_err(invalid)?
            .collect::<Result<HashMap<_, _>, _>>()
            .map_err(invalid)?;
        Ok(rows
            .into_iter()
            .map(|(key, mut passage)| {
                let original = passage.speaker.take();
                let edited = edits.get(&key);
                let name =
                    edited.or_else(|| original.as_ref().and_then(|label| aliases.get(label)));
                let uncertain = name.is_none()
                    && original.as_deref().is_none_or(|s| {
                        matches!(s, "Unknown speaker" | "Overlapping speech" | "System audio")
                            || s.starts_with("Speaker ")
                    });
                passage.speaker = name.cloned().or_else(|| original.clone());
                (
                    key,
                    SpeakerPassage {
                        original,
                        passage,
                        corrected: edited.is_some(),
                        uncertain,
                    },
                )
            })
            .collect())
    }

    pub(crate) fn review_snapshot(
        &self,
        id: &str,
    ) -> Result<(SpeakerReview, Vec<i64>, i64), CoreError> {
        self.get(id)?;
        let (keys, passages): (Vec<_>, Vec<_>) =
            self.reviewed_passages(id, false)?.into_iter().unzip();
        let batch: i64 = self
            .conn
            .query_row(
                "SELECT COALESCE(max(batch),0) FROM speaker_edits WHERE transcription_id=?1",
                [id],
                |r| r.get(0),
            )
            .map_err(invalid)?;
        let data = serde_json::to_vec(&(id, batch, &keys, &passages)).map_err(invalid)?;
        let revision = crate::util::hex_lower(&Sha256::digest(data));
        Ok((
            SpeakerReview {
                revision,
                passages,
                can_undo: batch > 0,
            },
            keys,
            batch,
        ))
    }

    pub fn speaker_review(&self, id: &str) -> Result<SpeakerReview, CoreError> {
        let tx = self.conn.unchecked_transaction().map_err(invalid)?;
        let (review, _, _) = self.review_snapshot(id)?;
        tx.commit().map_err(invalid)?;
        Ok(review)
    }

    /// One confirmation and one undo step per selection, including multi-speaker merges.
    pub fn edit_speakers(
        &self,
        id: &str,
        revision: &str,
        indices: &[u32],
        display: Option<&str>,
    ) -> Result<(), CoreError> {
        let display = display.map(str::trim);
        if indices.is_empty()
            || display
                .is_some_and(|s| s.is_empty() || s.len() > 512 || s.chars().any(char::is_control))
        {
            return Err(invalid("Select passages and enter a valid speaker name"));
        }
        let tx = rusqlite::Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)
            .map_err(invalid)?;
        let (review, keys, batch) = self.review_snapshot(id)?;
        if review.revision != revision {
            return Err(invalid("The transcript changed. Reopen speaker review."));
        }
        let mut insert = self
            .conn
            .prepare(
                "INSERT INTO speaker_edits(transcription_id,batch,passage,display_name)
             VALUES(?1,?2,?3,?4)",
            )
            .map_err(invalid)?;
        for index in indices.iter().copied().collect::<BTreeSet<_>>() {
            let key = keys
                .get(index as usize)
                .ok_or_else(|| invalid("Invalid passage"))?;
            insert
                .execute(params![id, batch + 1, key, display])
                .map_err(invalid)?;
        }
        drop(insert);
        tx.commit().map_err(invalid)
    }

    pub fn undo_speakers(&self, id: &str, revision: &str) -> Result<(), CoreError> {
        let tx = rusqlite::Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)
            .map_err(invalid)?;
        let (review, _, batch) = self.review_snapshot(id)?;
        if review.revision != revision || !review.can_undo {
            return Err(invalid(
                "No matching change to undo. Reopen speaker review.",
            ));
        }
        self.conn
            .execute(
                "DELETE FROM speaker_edits WHERE transcription_id=?1 AND batch=?2",
                params![id, batch],
            )
            .map_err(invalid)?;
        tx.commit().map_err(invalid)
    }
}
