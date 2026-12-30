//! Explicit cleanup with a stable preview. A parent transcript owns all its attachments.
use crate::{storage::Storage, CoreError};
use rusqlite::{params, TransactionBehavior};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, uniffi::Record)]
pub struct RetentionPreview {
    pub transcripts: u32,
    pub notes: u32,
    pub actions: u32,
    pub revision: String,
}

fn invalid(error: impl std::fmt::Display) -> CoreError {
    CoreError::IoError(format!("History cleanup: {error}"))
}

#[derive(Default)]
struct Plan {
    transcripts: Vec<String>,
    notes: Vec<String>,
    actions: Vec<(String, String)>,
    revisions: Vec<String>,
}

impl Plan {
    fn preview(&self, days: u32, notes_days: u32) -> Result<RetentionPreview, CoreError> {
        let data = serde_json::to_vec(&(
            days,
            notes_days,
            &self.transcripts,
            &self.notes,
            &self.actions,
            &self.revisions,
        ))
        .map_err(invalid)?;
        Ok(RetentionPreview {
            transcripts: u32::try_from(self.transcripts.len()).map_err(invalid)?,
            notes: u32::try_from(self.notes.len()).map_err(invalid)?,
            actions: u32::try_from(self.actions.len()).map_err(invalid)?,
            revision: crate::util::hex_lower(&Sha256::digest(data)),
        })
    }
}

impl Storage {
    fn retention_plan(&self, days: u32, notes_days: u32) -> Result<Plan, CoreError> {
        if days > 36500 || notes_days > 36500 {
            return Err(invalid("Use a period of 0 to 36500 days"));
        }
        let mut plan = Plan::default();
        if days == 0 && notes_days == 0 {
            return Ok(plan);
        }
        // Hold one SQLite snapshot for the parent and child lists. A recording being
        // recovered or an unfinished video job must not be deleted mid-operation.
        // Leave link imports in the media manager so their downloads stay removable.
        let mut query=self.conn.prepare(
            "WITH expired AS MATERIALIZED (
                SELECT t.id FROM transcriptions t
                WHERE ?1>0 AND unixepoch(t.created_at)<unixepoch()-86400*?1
                  AND NOT EXISTS (SELECT 1 FROM recording_drafts d WHERE d.id=t.id)
                  AND NOT EXISTS (SELECT 1 FROM import_jobs j WHERE j.id=t.id
                                  AND (json_extract(j.job,'$.state') IS NOT 'completed'
                                       OR json_extract(j.job,'$.kind') IS NOT 'file'))
             )
             SELECT 0,id,NULL FROM expired
             UNION ALL SELECT 1,id,NULL FROM meeting_minutes
                WHERE transcription_id IN expired OR (?2>0 AND confirmed_at<unixepoch()-86400*?2)
             UNION ALL SELECT 2,id,payload FROM meeting_actions WHERE transcription_id IN expired
             UNION ALL SELECT 3,revision,NULL FROM transcription_revisions WHERE transcription_id IN expired
             ORDER BY 1,2").map_err(invalid)?;
        let mut rows = query.query(params![days, notes_days]).map_err(invalid)?;
        while let Some(row) = rows.next().map_err(invalid)? {
            let id: String = row.get(1).map_err(invalid)?;
            match row.get::<_, u8>(0).map_err(invalid)? {
                0 => plan.transcripts.push(id),
                1 => plan.notes.push(id),
                2 => {
                    let payload: String = row.get(2).map_err(invalid)?;
                    let digest = crate::util::hex_lower(&Sha256::digest(payload.as_bytes()));
                    plan.actions.push((id, digest));
                }
                _ => plan.revisions.push(id),
            }
        }
        Ok(plan)
    }

    pub fn preview_retention(
        &self,
        days: u32,
        notes_days: u32,
    ) -> Result<RetentionPreview, CoreError> {
        self.retention_plan(days, notes_days)?
            .preview(days, notes_days)
    }

    pub(crate) fn apply_retention(
        &self,
        days: u32,
        notes_days: u32,
        expected: Option<&str>,
    ) -> Result<RetentionPreview, CoreError> {
        let tx = rusqlite::Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)
            .map_err(invalid)?;
        let plan = self.retention_plan(days, notes_days)?;
        let preview = plan.preview(days, notes_days)?;
        if expected.is_some_and(|revision| revision != preview.revision) {
            return Err(invalid(
                "History or settings changed. Preview cleanup again.",
            ));
        }
        for (sql, ids) in [
            ("DELETE FROM meeting_minutes WHERE id=?1", &plan.notes),
            ("DELETE FROM transcriptions WHERE id=?1", &plan.transcripts),
        ] {
            let mut statement = self.conn.prepare(sql).map_err(invalid)?;
            for id in ids {
                if statement.execute([id]).map_err(invalid)? != 1 {
                    return Err(invalid("History changed during cleanup"));
                }
            }
        }
        tx.commit().map_err(invalid)?;
        Ok(preview)
    }
}
