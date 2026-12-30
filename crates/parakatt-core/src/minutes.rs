//! Source-linked minutes. Suggestions are never stored. Only confirmed records
//! participate in local exports, including the live agenda for a named series.
use crate::{
    meeting_actions::MeetingAction, storage::Storage, transcript_import::TranscriptUtterance,
    CoreError,
};
use rusqlite::params;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum, Serialize, Deserialize)]
pub enum MinuteKind {
    Action,
    Decision,
    Note,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MinutesTemplate {
    Full,
    Brief,
    Agenda,
}

#[derive(Debug, Clone, uniffi::Record, Serialize, Deserialize)]
pub struct MinuteEntry {
    pub id: String,
    pub kind: MinuteKind,
    pub text: String,
    pub source_utterance: u32,
    pub source_quote: String,
}

fn invalid(error: impl std::fmt::Display) -> CoreError {
    CoreError::IoError(format!("Meeting minutes: {error}"))
}

impl Storage {
    pub(crate) fn migrate_minutes(&self) -> Result<(), CoreError> {
        self.conn
            .execute_batch(
                "CREATE TABLE IF NOT EXISTS meeting_minutes (
                id TEXT PRIMARY KEY,
                transcription_id TEXT NOT NULL REFERENCES transcriptions(id) ON DELETE CASCADE,
                payload TEXT NOT NULL);
             CREATE INDEX IF NOT EXISTS idx_meeting_minutes ON meeting_minutes(transcription_id);",
            )
            .map_err(invalid)?;
        // Legacy entries have no confirmation time. Start the clock on upgrade.
        let has_date: bool = self.conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('meeting_minutes') WHERE name='confirmed_at')",
            [], |r|r.get(0)).map_err(invalid)?;
        if !has_date {
            self.conn
                .execute_batch(
                    "ALTER TABLE meeting_minutes ADD COLUMN confirmed_at INTEGER;
                 UPDATE meeting_minutes SET confirmed_at=unixepoch();",
                )
                .map_err(invalid)?;
        }
        // Older clients can still insert a row without an explicit confirmation time.
        self.conn
            .execute_batch(
                "CREATE TRIGGER IF NOT EXISTS date_meeting_minute AFTER INSERT ON meeting_minutes
             WHEN new.confirmed_at IS NULL BEGIN
                UPDATE meeting_minutes SET confirmed_at=unixepoch() WHERE id=new.id;
             END;",
            )
            .map_err(invalid)
    }

    pub(crate) fn meeting_passages(&self, id: &str) -> Result<Vec<TranscriptUtterance>, CoreError> {
        let row = self.get(id)?;
        if row.source == "import" && matches!(row.audio_source.as_deref(), Some("slack" | "teams"))
        {
            return self.imported_utterances(id);
        }
        Ok(self
            .get_segments(id)?
            .into_iter()
            .map(|s| TranscriptUtterance {
                text: s.text,
                speaker: s.speaker,
                start_secs: Some(s.start_secs),
                end_secs: Some(s.end_secs),
            })
            .collect())
    }

    pub(crate) fn verify_passage(
        &self,
        id: &str,
        index: u32,
        quote: &str,
    ) -> Result<(), CoreError> {
        if quote.trim().is_empty()
            || self
                .meeting_passages(id)?
                .get(index as usize)
                .map(|p| p.text.as_str())
                != Some(quote)
        {
            return Err(invalid("The passage changed. Review the source again."));
        }
        Ok(())
    }

    pub fn confirm_minute(
        &self,
        id: &str,
        kind: MinuteKind,
        text: &str,
        index: u32,
        quote: &str,
    ) -> Result<(), CoreError> {
        let text = text.trim();
        if text.is_empty() || text.len() > 4096 || text.contains('\0') {
            return Err(invalid("Enter up to 4096 bytes of text"));
        }
        let transaction = rusqlite::Transaction::new_unchecked(
            &self.conn,
            rusqlite::TransactionBehavior::Immediate,
        )
        .map_err(invalid)?;
        self.verify_passage(id, index, quote)?;
        if kind == MinuteKind::Action {
            // No model-supplied assignments. The action board handles explicit edits.
            self.add_meeting_action(id, text, None, None, index)?;
        } else {
            let item = MinuteEntry {
                id: uuid::Uuid::new_v4().to_string(),
                kind,
                text: text.into(),
                source_utterance: index,
                source_quote: quote.into(),
            };
            self.conn
                .execute(
                    "INSERT INTO meeting_minutes(id,transcription_id,payload) VALUES(?1,?2,?3)",
                    params![item.id, id, serde_json::to_string(&item).map_err(invalid)?],
                )
                .map_err(invalid)?;
        }
        transaction.commit().map_err(invalid)
    }

    pub fn minute_entries(&self, id: &str) -> Result<Vec<MinuteEntry>, CoreError> {
        self.get(id)?;
        let mut query = self
            .conn
            .prepare("SELECT payload FROM meeting_minutes WHERE transcription_id=?1 ORDER BY rowid")
            .map_err(invalid)?;
        let results = query
            .query_map([id], |row| row.get::<_, String>(0))
            .map_err(invalid)?
            .map(|payload| serde_json::from_str(&payload.map_err(invalid)?).map_err(invalid))
            .collect();
        results
    }

    pub fn remove_minute(&self, id: &str, entry_id: &str) -> Result<(), CoreError> {
        let changed = self
            .conn
            .execute(
                "DELETE FROM meeting_minutes WHERE transcription_id=?1 AND id=?2",
                params![id, entry_id],
            )
            .map_err(invalid)?;
        if changed == 0 {
            return Err(invalid("Entry is no longer available"));
        }
        Ok(())
    }

    /// Build one consistent preview. The UI writes these exact bytes after review.
    pub fn render_minutes(&self, id: &str, template: MinutesTemplate) -> Result<String, CoreError> {
        let transaction = self.conn.unchecked_transaction().map_err(invalid)?;
        let row = self.get(id)?;
        let title = escape(row.title.as_deref().unwrap_or("Meeting"));
        if template == MinutesTemplate::Agenda {
            let result = self.agenda(id, &title)?;
            transaction.commit().map_err(invalid)?;
            return Ok(result);
        }
        let origin = if row.source == "import"
            && matches!(row.audio_source.as_deref(), Some("slack" | "teams"))
        {
            let source = self.transcript_origin(id)?;
            format!(
                "{} · {}",
                escape(&source.provider),
                escape(&source.source_id)
            )
        } else {
            format!("local · {}", escape(id))
        };
        let mut lines = vec![format!("# {title}"), format!("Source: {origin}")];
        if template == MinutesTemplate::Full && row.text != self.get_processing(id)?.recognized_text
        {
            lines.extend(["## Edited notes".into(), escape(&row.text)]);
        }
        let entries = self.minute_entries(id)?;
        for (kind, heading) in [
            (MinuteKind::Decision, "Decisions"),
            (MinuteKind::Note, "Notes"),
        ] {
            let mut section = entries.iter().filter(|item| item.kind == kind).peekable();
            if section.peek().is_some() {
                lines.push(format!("## {heading}"));
            }
            for item in section {
                lines.push(format!(
                    "- {}\n  - Source utterance {}: {}",
                    escape(&item.text),
                    item.source_utterance,
                    escape(&item.source_quote)
                ));
            }
        }
        lines.push("## Confirmed actions".into());
        for action in self.meeting_actions(id)? {
            lines.push(action_markdown(&action));
        }
        if template == MinutesTemplate::Full {
            lines.push("## Source transcript".into());
            for passage in self.meeting_passages(id)? {
                let stamp = passage
                    .start_secs
                    .map(|s| format!("[{s:.3}s] "))
                    .unwrap_or_default();
                let speaker = passage
                    .speaker
                    .map(|name| format!("{name}: "))
                    .unwrap_or_default();
                lines.push(escape(&format!("{stamp}{speaker}{}", passage.text)));
            }
        }
        transaction.commit().map_err(invalid)?;
        Ok(lines.join("\n\n") + "\n")
    }

    fn agenda(&self, id: &str, title: &str) -> Result<String, CoreError> {
        let mut lines = Vec::new();
        if let Some(series) = self.meeting_series(id)? {
            lines.push(format!("# Next agenda · {}", escape(&series)));
            let mut offset = 0;
            loop {
                let rows = self.action_page(Some(false), "", Some(&series), offset)?;
                if rows.is_empty() {
                    break;
                }
                offset += u32::try_from(rows.len()).map_err(invalid)?;
                for row in rows {
                    lines.push(format!(
                        "{}\n  - Meeting: {} · {}",
                        action_markdown(&row.action),
                        escape(&row.title),
                        escape(&row.record_id)
                    ));
                }
            }
        } else {
            lines.push(format!("# Next agenda · {title}"));
            for action in self.meeting_actions(id)?.iter().filter(|a| !a.completed) {
                lines.push(action_markdown(action));
            }
        }
        Ok(lines.join("\n\n") + "\n")
    }
}

fn action_markdown(action: &MeetingAction) -> String {
    let details = [action.owner.as_deref(), action.due_date.as_deref()]
        .into_iter()
        .flatten()
        .map(escape)
        .collect::<Vec<_>>()
        .join(" · ");
    let suffix = if details.is_empty() {
        String::new()
    } else {
        format!(" — {details}")
    };
    let checked = if action.completed { "x" } else { " " };
    format!(
        "- [{checked}] {}{suffix}\n  - Source utterance {}: {}",
        escape(&action.text),
        action.source_utterance,
        escape(&action.source_quote)
    )
}

fn escape(text: &str) -> String {
    let mut result = String::new();
    for c in text.chars() {
        match c {
            '&' => result.push_str("&amp;"),
            '<' => result.push_str("&lt;"),
            '>' => result.push_str("&gt;"),
            '\n' | '\r' => result.push(' '),
            '\\' | '`' | '*' | '_' | '{' | '}' | '[' | ']' | '(' | ')' | '#' | '+' | '!' | '|'
            | '-' => {
                result.push('\\');
                result.push(c);
            }
            _ => result.push(c),
        }
    }
    result
}
