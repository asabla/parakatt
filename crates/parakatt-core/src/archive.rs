//! Evidence comes directly from reviewed source passages. Never index generated notes.
use crate::{storage::Storage, transcript_import::TranscriptUtterance, CoreError};
use chrono::NaiveDate;
use regex::Regex;
use rusqlite::{params, OptionalExtension};

const PAGE_SIZE: usize = 25;

#[derive(Clone, Debug, Default, uniffi::Record)]
pub struct ArchiveQuery {
    pub phrase: String,
    pub participant: String,
    pub source: String,
    pub project: String,
    pub from_date: String,
    pub through_date: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ArchiveHit {
    pub record_id: String,
    pub title: String,
    pub date: String,
    pub source: String,
    pub project: String,
    pub position: u32,
    pub passage: TranscriptUtterance,
}

#[derive(Debug, uniffi::Record)]
pub struct ArchivePage {
    pub hits: Vec<ArchiveHit>,
    pub has_more: bool,
}

#[derive(Debug, uniffi::Record)]
pub struct ArchiveContext {
    pub before: Option<TranscriptUtterance>,
    pub after: Option<TranscriptUtterance>,
    pub masked: String,
}

fn invalid(error: impl std::fmt::Display) -> CoreError {
    CoreError::IoError(format!("Meeting archive: {error}"))
}

fn date(value: &str) -> Result<Option<String>, CoreError> {
    let value = value.trim();
    if value.is_empty() {
        return Ok(None);
    }
    let parsed = value
        .parse::<NaiveDate>()
        .map_err(|_| invalid("Use dates in YYYY-MM-DD format"))?;
    if value.len() != 10 || parsed.to_string() != value {
        return Err(invalid("Use dates in YYYY-MM-DD format"));
    }
    Ok(Some(value.to_owned()))
}

fn project_name(name: &str) -> Result<&str, CoreError> {
    let name = name.trim();
    if name.len() > 256 || name.chars().any(char::is_control) {
        return Err(invalid("Choose a project name up to 256 bytes on one line"));
    }
    Ok(name)
}

// Conservative masking for a copy preview. Names and other free text still need review.
fn mask_contacts(text: &str) -> Result<String, CoreError> {
    let contacts =
        Regex::new(r"(?i)(?:[a-z][a-z0-9+.-]*://|www\.)\S+|\S+@\S+|(?:\+?\d[\d\s().-]*\d|\d)")
            .map_err(invalid)?;
    Ok(contacts.replace_all(text, "[redacted]").into_owned())
}

impl Storage {
    /// A scan can visit the entire history. Use a separate read-only connection so
    /// the desktop can keep writing audio checkpoints and completing recordings.
    pub(crate) fn archive_reader(directory: &std::path::Path) -> Result<Self, CoreError> {
        let conn = rusqlite::Connection::open_with_flags(
            directory.join("transcriptions.db"),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .map_err(invalid)?;
        Ok(Self { conn })
    }

    pub(crate) fn migrate_archive(&self) -> Result<(), CoreError> {
        self.conn
            .execute_batch(
                "CREATE TABLE IF NOT EXISTS archive_projects (
                transcription_id TEXT PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE,
                name TEXT NOT NULL
            );",
            )
            .map_err(invalid)
    }
    pub fn archive_project(&self, id: &str) -> Result<String, CoreError> {
        self.conn
            .query_row(
                "SELECT name FROM archive_projects WHERE transcription_id=?1",
                [id],
                |row| row.get(0),
            )
            .optional()
            .map(|name| name.unwrap_or_default())
            .map_err(invalid)
    }
    pub fn set_archive_project(&self, id: &str, name: &str) -> Result<(), CoreError> {
        let name = project_name(name)?;
        if name.is_empty() {
            self.conn
                .execute(
                    "DELETE FROM archive_projects WHERE transcription_id=?1",
                    [id],
                )
                .map_err(invalid)?;
        } else {
            let count = self
                .conn
                .execute(
                    "INSERT INTO archive_projects(transcription_id,name)
                 SELECT id,?2 FROM transcriptions WHERE id=?1 AND source IN ('meeting','import')
                 ON CONFLICT(transcription_id) DO UPDATE SET name=excluded.name",
                    params![id, name],
                )
                .map_err(invalid)?;
            if count != 1 {
                return Err(invalid("Select an existing meeting or import"));
            }
        }
        Ok(())
    }

    /// Keep one citation per meeting, newest first. Apply both text filters to the
    /// same passage before pagination, including untimed turns from Slack.
    pub fn search_archive(
        &self,
        query: &ArchiveQuery,
        offset: u32,
    ) -> Result<ArchivePage, CoreError> {
        let from = date(&query.from_date)?;
        let through = date(&query.through_date)?;
        if through.is_some() && from > through {
            return Err(invalid("The start date is after the end date"));
        }
        if !matches!(
            query.source.as_str(),
            "" | "teams" | "slack" | "meeting" | "video"
        ) {
            return Err(invalid("Unknown source"));
        }
        let project = project_name(&query.project)?.to_lowercase();
        let phrase = query.phrase.trim().to_lowercase();
        let participant = query.participant.trim().to_lowercase();
        let mut statement=self.conn.prepare(
            "WITH records AS (
                SELECT t.id,coalesce(nullif(t.title,''),'Untitled') AS title,date(t.created_at) AS day,
                       CASE WHEN t.source='meeting' THEN 'meeting'
                            WHEN t.audio_source IN ('teams','slack') THEN t.audio_source ELSE 'video' END AS kind,
                       coalesce(p.name,'') AS project,t.created_at
                FROM transcriptions t LEFT JOIN archive_projects p ON p.transcription_id=t.id
                WHERE t.source IN ('meeting','import')
             )
             SELECT id,title,day,kind,project FROM records
             WHERE (?1='' OR kind=?1) AND (?2 IS NULL OR day>=?2) AND (?3 IS NULL OR day<=?3)
             ORDER BY julianday(created_at) DESC,id"
        ).map_err(invalid)?;
        let mut rows = statement
            .query(params![query.source, from, through])
            .map_err(invalid)?;
        let mut hits = Vec::new();
        let mut skip = offset;
        while let Some(row) = rows.next().map_err(invalid)? {
            let tag: String = row.get(4).map_err(invalid)?;
            if !project.is_empty() && tag.to_lowercase() != project {
                continue;
            }
            let id: String = row.get(0).map_err(invalid)?;
            let found = self
                .reviewed_passages(&id, false)?
                .into_iter()
                .enumerate()
                .find(|(_, (_, item))| {
                    let passage = &item.passage;
                    !passage.text.trim().is_empty()
                        && (participant.is_empty()
                            || passage
                                .speaker
                                .as_ref()
                                .is_some_and(|s| s.to_lowercase().contains(&participant)))
                        && (phrase.is_empty() || passage.text.to_lowercase().contains(&phrase))
                });
            let Some((index, (_, item))) = found else {
                continue;
            };
            if skip > 0 {
                skip -= 1;
                continue;
            }
            if hits.len() == PAGE_SIZE {
                return Ok(ArchivePage {
                    hits,
                    has_more: true,
                });
            }
            hits.push(ArchiveHit {
                record_id: id,
                title: row.get(1).map_err(invalid)?,
                date: row
                    .get::<_, Option<String>>(2)
                    .map_err(invalid)?
                    .unwrap_or_default(),
                source: row.get(3).map_err(invalid)?,
                project: tag,
                position: u32::try_from(index).map_err(invalid)?,
                passage: item.passage,
            });
        }
        Ok(ArchivePage {
            hits,
            has_more: false,
        })
    }

    pub fn archive_context(&self, hit: &ArchiveHit) -> Result<ArchiveContext, CoreError> {
        let items = self.reviewed_passages(&hit.record_id, false)?;
        let index = usize::try_from(hit.position).map_err(invalid)?;
        let passage = |i: usize| items.get(i).map(|(_, item)| &item.passage);
        if passage(index) != Some(&hit.passage) {
            return Err(invalid("Source changed or deleted. Search again."));
        }
        Ok(ArchiveContext {
            before: index.checked_sub(1).and_then(passage).cloned(),
            after: passage(index + 1).cloned(),
            masked: mask_contacts(&hit.passage.text)?,
        })
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::transcript_import::{TranscriptImportRequest, TranscriptProvider};

    fn huddle(db: &Storage, title: &str) -> String {
        db.import_transcript(&TranscriptImportRequest {
            provider: TranscriptProvider::Slack,
            source_id: Some(title.into()),
            title: title.into(),
            content: include_str!("../../../Tests/Fixtures/huddle.json").into(),
        })
        .unwrap()
        .id
    }

    #[test]
    fn search_uses_reviewed_speakers_and_expires_evidence_with_its_source() {
        let dir = tempfile::tempdir().unwrap();
        let db = Storage::open(dir.path()).unwrap();
        let id = huddle(&db, "Planning");
        db.conn
            .execute_batch("UPDATE transcriptions SET created_at='2024-03-01T00:15:00+01:00';")
            .unwrap();
        db.set_speaker_alias(&id, "U123", "Åsa").unwrap();
        db.set_archive_project(&id, "  Malmö ").unwrap();
        let mut query = ArchiveQuery {
            participant: "åSA".into(),
            phrase: "STAMP".into(),
            source: "slack".into(),
            project: "MALMÖ".into(),
            from_date: "2024-02-29".into(),
            through_date: "2024-02-29".into(),
        };
        let find = |q: &ArchiveQuery| db.search_archive(q, 0).unwrap().hits;
        let hit = find(&query).pop().unwrap();
        assert_eq!(hit.project, "Malmö");
        assert_eq!(hit.record_id, id);
        assert!(hit.passage.start_secs.is_none());
        let context = db.archive_context(&hit).unwrap();
        assert!(context.before.is_none());
        assert_eq!(context.after.unwrap().text, "Uppföljning på fredag.");
        query.phrase = "fredag".into();
        assert!(find(&query).is_empty());
        query.phrase.clear();
        db.edit_speakers(
            &id,
            &db.speaker_review(&id).unwrap().revision,
            &[0],
            Some("Lin"),
        )
        .unwrap();
        assert!(db.archive_context(&hit).is_err());
        assert!(find(&query).is_empty());
        query.participant = "lin".into();
        let updated = find(&query).pop().unwrap();
        query.source = "teams".into();
        assert!(find(&query).is_empty());
        query.source.clear();
        query.from_date = "2024-03-01".into();
        assert!(db.search_archive(&query, 0).is_err());
        query.through_date.clear();
        assert!(find(&query).is_empty());
        query.from_date = "2025-02-29".into();
        assert!(db.search_archive(&query, 0).is_err());
        assert_eq!(db.delete_older_than(1).unwrap(), 1);
        assert!(db.archive_project(&id).unwrap().is_empty());
        assert!(db.archive_context(&updated).is_err());
        assert!(find(&ArchiveQuery::default()).is_empty());
    }

    #[test]
    fn read_only_search_sees_committed_source_passages_during_recording() {
        let dir = tempfile::tempdir().unwrap();
        let db = Storage::open(dir.path()).unwrap();
        let reader = Storage::archive_reader(dir.path()).unwrap();
        let id = huddle(&db, "Live");
        assert!(reader.set_archive_project(&id, "Read only").is_err());
        let tx = db.conn.unchecked_transaction().unwrap();
        db.delete(&id).unwrap();
        let search = || {
            reader
                .search_archive(&ArchiveQuery::default(), 0)
                .unwrap()
                .hits
        };
        assert_eq!(search().len(), 1);
        tx.commit().unwrap();
        assert!(search().is_empty());
    }

    #[test]
    fn project_filter_precedes_pagination_and_can_be_cleared() {
        let dir = tempfile::tempdir().unwrap();
        let db = Storage::open(dir.path()).unwrap();
        for index in 0..=PAGE_SIZE {
            let id = huddle(&db, &format!("huddle-{index}"));
            db.set_archive_project(&id, "Staff").unwrap();
        }
        let other = huddle(&db, "other");
        assert!(db.set_archive_project(&other, "bad\nname").is_err());
        db.set_archive_project(&other, "Staff").unwrap();
        db.set_archive_project(&other, " ").unwrap();
        let query = ArchiveQuery {
            project: "Staff".into(),
            ..Default::default()
        };
        let first = db.search_archive(&query, 0).unwrap();
        assert_eq!(first.hits.len(), PAGE_SIZE);
        assert!(first.has_more);
        let last = db
            .search_archive(&query, u32::try_from(first.hits.len()).unwrap())
            .unwrap();
        assert_eq!(last.hits.len(), 1);
        assert!(!last.has_more);
        assert_ne!(last.hits[0].record_id, other);
        assert!(!first
            .hits
            .iter()
            .any(|h| h.record_id == last.hits[0].record_id || h.record_id == other));
    }

    #[test]
    fn masked_excerpt_drops_contacts_and_links_and_preserves_surrounding_words() {
        let masked=mask_contacts("Åsa nås på +46 (0)70-123 45 67 eller åsa@example.org via https://example.org/token?secret=3").unwrap();
        assert_eq!(
            masked,
            "Åsa nås på [redacted] eller [redacted] via [redacted]"
        );
    }
}
