//! Explicitly confirmed follow-up items, with an immutable supporting quote.
use crate::{storage::Storage, CoreError};
use chrono::{Days, NaiveDate};
use rusqlite::params;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, uniffi::Record)]
pub struct MeetingAction {
    pub id: String,
    pub text: String,
    pub owner: Option<String>,
    pub due_date: Option<String>,
    pub completed: bool,
    pub source_utterance: u32,
    pub source_quote: String,
}

fn invalid(message: impl std::fmt::Display) -> CoreError {
    CoreError::IoError(format!("Meeting action: {message}"))
}

/// A live reference to the original action, never a copy in another transcript.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ActionRow {
    pub record_id: String,
    pub title: String,
    pub created_at: String,
    pub series: Option<String>,
    pub action: MeetingAction,
}

impl ActionRow {
    fn read(row: &rusqlite::Row<'_>) -> Result<Self, CoreError> {
        Ok(Self {
            record_id: row.get(0).map_err(invalid)?,
            title: row.get(1).map_err(invalid)?,
            created_at: row.get(2).map_err(invalid)?,
            series: row.get(3).map_err(invalid)?,
            action: serde_json::from_str(&row.get::<_, String>(4).map_err(invalid)?)
                .map_err(invalid)?,
        })
    }
}

/// Open actions in a local calendar window. The seven days start tomorrow.
#[derive(Debug, Clone, Copy, uniffi::Enum)]
pub enum ActionWindow {
    Daily,
    Overdue,
    Today,
    Upcoming,
}

#[derive(Debug, uniffi::Record)]
pub struct DailyActionPage {
    pub today: String,
    pub overdue: u32,
    pub due_today: u32,
    pub upcoming: u32,
    pub rows: Vec<ActionRow>,
    pub has_more: bool,
}

fn validate_assignment(owner: Option<&str>, due_date: Option<&str>) -> Result<(), CoreError> {
    if owner.is_some_and(|s| s.trim().is_empty() || s.len() > 512 || s.contains(['\n', '\r', '\0']))
    {
        return Err(invalid("Invalid owner"));
    }
    if let Some(date) = due_date {
        let parsed = chrono::NaiveDate::parse_from_str(date, "%Y-%m-%d").map_err(invalid)?;
        if date.len() != 10 || parsed.format("%Y-%m-%d").to_string() != date {
            return Err(invalid("Use YYYY-MM-DD for the due date"));
        }
    }
    Ok(())
}

impl Storage {
    pub(crate) fn migrate_meeting_actions(&self) -> Result<(), CoreError> {
        self.conn.execute_batch("CREATE TABLE IF NOT EXISTS meeting_actions (
            id TEXT PRIMARY KEY, transcription_id TEXT NOT NULL REFERENCES transcriptions(id) ON DELETE CASCADE,
            payload TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_meeting_actions_transcription ON meeting_actions(transcription_id);
            CREATE TABLE IF NOT EXISTS meeting_series (
                transcription_id TEXT PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE,
                name TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_meeting_series_name ON meeting_series(name);").map_err(invalid)
    }

    pub fn add_meeting_action(
        &self,
        record_id: &str,
        text: &str,
        owner: Option<String>,
        due_date: Option<String>,
        source_utterance: u32,
    ) -> Result<MeetingAction, CoreError> {
        if text.trim().is_empty() || text.len() > 4096 || text.contains('\0') {
            return Err(invalid("Invalid action"));
        }
        validate_assignment(owner.as_deref(), due_date.as_deref())?;
        let quote = self
            .meeting_passages(record_id)?
            .into_iter()
            .nth(usize::try_from(source_utterance).map_err(invalid)?)
            .ok_or_else(|| invalid("Select an existing source utterance"))?
            .text;
        let action = MeetingAction {
            id: uuid::Uuid::new_v4().to_string(),
            text: text.trim().into(),
            owner,
            due_date,
            completed: false,
            source_utterance,
            source_quote: quote,
        };
        self.conn
            .execute(
                "INSERT INTO meeting_actions VALUES(?1,?2,?3)",
                params![
                    action.id,
                    record_id,
                    serde_json::to_string(&action).map_err(invalid)?
                ],
            )
            .map_err(invalid)?;
        Ok(action)
    }

    pub fn meeting_actions(&self, record_id: &str) -> Result<Vec<MeetingAction>, CoreError> {
        self.get(record_id)?;
        let mut statement = self
            .conn
            .prepare("SELECT payload FROM meeting_actions WHERE transcription_id=?1 ORDER BY rowid")
            .map_err(invalid)?;
        let actions = statement
            .query_map([record_id], |r| r.get::<_, String>(0))
            .map_err(invalid)?
            .map(|row| serde_json::from_str(&row.map_err(invalid)?).map_err(invalid))
            .collect();
        actions
    }

    pub fn complete_meeting_action(
        &self,
        record_id: &str,
        action_id: &str,
        completed: bool,
    ) -> Result<(), CoreError> {
        // A separate CLI process may be editing assignments at the same time.
        // Patch just this field to avoid overwriting the other writer.
        let changed = self
            .conn
            .execute(
                "UPDATE meeting_actions SET payload=json_set(payload,'$.completed',json(?3))
             WHERE transcription_id=?1 AND id=?2",
                params![record_id, action_id, completed.to_string()],
            )
            .map_err(invalid)?;
        require_action(changed)
    }

    pub fn assign_meeting_action(
        &self,
        record_id: &str,
        action_id: &str,
        owner: Option<&str>,
        due_date: Option<&str>,
    ) -> Result<(), CoreError> {
        validate_assignment(owner, due_date)?;
        let changed = self
            .conn
            .execute(
                "UPDATE meeting_actions SET payload=json_set(payload,'$.owner',?3,'$.due_date',?4)
             WHERE transcription_id=?1 AND id=?2",
                params![record_id, action_id, owner.map(str::trim), due_date],
            )
            .map_err(invalid)?;
        require_action(changed)
    }

    pub fn meeting_series(&self, id: &str) -> Result<Option<String>, CoreError> {
        self.conn.query_row(
            "SELECT s.name FROM transcriptions t LEFT JOIN meeting_series s ON s.transcription_id=t.id WHERE t.id=?1",
            [id],|row| row.get(0)).map_err(invalid)
    }

    /// Series are opt-in. The same title or speaker list never links two meetings.
    pub fn set_meeting_series(&self, id: &str, series: Option<&str>) -> Result<(), CoreError> {
        if let Some(name) = series.map(str::trim) {
            if name.is_empty() || name.len() > 256 || name.chars().any(char::is_control) {
                return Err(invalid("Choose a series name of up to 256 bytes"));
            }
            self.conn
                .execute(
                    "INSERT INTO meeting_series (transcription_id,name) VALUES(?1,?2)
                 ON CONFLICT(transcription_id) DO UPDATE SET name=excluded.name",
                    params![id, name],
                )
                .map_err(invalid)?;
        } else {
            self.conn
                .execute("DELETE FROM meeting_series WHERE transcription_id=?1", [id])
                .map_err(invalid)?;
        }
        Ok(())
    }

    /// A named series with completed=false is the agenda for its next meeting.
    /// Sorting and filtering happen before pagination, even for legacy actions.
    pub fn action_page(
        &self,
        completed: Option<bool>,
        owner: &str,
        series: Option<&str>,
        offset: u32,
    ) -> Result<Vec<ActionRow>, CoreError> {
        let mut query = self
            .conn
            .prepare(
                "SELECT t.id,COALESCE(t.title,'Meeting'),t.created_at,s.name,a.payload
             FROM meeting_actions a JOIN transcriptions t ON t.id=a.transcription_id
             LEFT JOIN meeting_series s ON s.transcription_id=t.id
             WHERE (?1 IS NULL OR json_extract(a.payload,'$.completed')=?1)
               AND (?2='' OR parakatt_name_contains(json_extract(a.payload,'$.owner'),?2))
               AND (?3 IS NULL OR s.name=?3)
             ORDER BY json_extract(a.payload,'$.due_date') IS NULL,
                      json_extract(a.payload,'$.due_date'), t.created_at DESC, a.id
             LIMIT 100 OFFSET ?4",
            )
            .map_err(invalid)?;
        let mut rows = query
            .query(params![completed, owner.trim(), series, offset])
            .map_err(invalid)?;
        let mut page = Vec::new();
        while let Some(row) = rows.next().map_err(invalid)? {
            page.push(ActionRow::read(row)?);
        }
        Ok(page)
    }

    /// Keep the counts and selected page in one SQLite snapshot, even when a
    /// second process completes an action. Only fetch quotes for the visible page.
    pub fn daily_action_page(
        &self,
        today: NaiveDate,
        window: ActionWindow,
        owner: &str,
        series: Option<&str>,
        offset: u32,
    ) -> Result<DailyActionPage, CoreError> {
        let end = today
            .checked_add_days(Days::new(7))
            .ok_or_else(|| invalid("Invalid date"))?;
        let today = today.to_string();
        let end = end.to_string();
        let bucket = match window {
            ActionWindow::Daily => None,
            ActionWindow::Overdue => Some(-1),
            ActionWindow::Today => Some(0),
            ActionWindow::Upcoming => Some(1),
        };
        let mut query = self
            .conn
            .prepare(
                "WITH eligible AS (
                SELECT a.id, t.created_at, json_extract(a.payload,'$.due_date') AS due
                FROM meeting_actions a JOIN transcriptions t ON t.id=a.transcription_id
                LEFT JOIN meeting_series s ON s.transcription_id=t.id
                WHERE json_extract(a.payload,'$.completed')=0
                  AND json_extract(a.payload,'$.due_date') <= ?1
                  AND (?2='' OR parakatt_name_contains(json_extract(a.payload,'$.owner'),?2))
                  AND (?3 IS NULL OR s.name=?3)
            ), totals AS (
                SELECT count(*) FILTER (WHERE due < ?4),
                       count(*) FILTER (WHERE due = ?4),
                       count(*) FILTER (WHERE due > ?4)
                FROM eligible
            ), page AS (
                SELECT id, due, created_at FROM eligible
                WHERE ?5 IS NULL OR CASE WHEN due < ?4 THEN -1 WHEN due = ?4 THEN 0 ELSE 1 END = ?5
                ORDER BY due, created_at DESC, id LIMIT 101 OFFSET ?6
            )
            SELECT t.id,COALESCE(t.title,'Meeting'),t.created_at,s.name,a.payload,totals.*
            FROM totals LEFT JOIN page ON 1
            LEFT JOIN meeting_actions a ON a.id=page.id
            LEFT JOIN transcriptions t ON t.id=a.transcription_id
            LEFT JOIN meeting_series s ON s.transcription_id=t.id
            ORDER BY page.due, page.created_at DESC, page.id",
            )
            .map_err(invalid)?;
        let mut rows = query
            .query(params![end, owner.trim(), series, today, bucket, offset])
            .map_err(invalid)?;
        let first = rows
            .next()
            .map_err(invalid)?
            .ok_or_else(|| invalid("Missing action totals"))?;
        let mut page = DailyActionPage {
            today,
            overdue: first.get(5).map_err(invalid)?,
            due_today: first.get(6).map_err(invalid)?,
            upcoming: first.get(7).map_err(invalid)?,
            rows: Vec::new(),
            has_more: false,
        };
        if !matches!(
            first.get_ref(0).map_err(invalid)?,
            rusqlite::types::ValueRef::Null
        ) {
            page.rows.push(ActionRow::read(first)?);
        }
        while let Some(row) = rows.next().map_err(invalid)? {
            if page.rows.len() == 100 {
                page.has_more = true;
                break;
            }
            page.rows.push(ActionRow::read(row)?);
        }
        Ok(page)
    }
}

fn require_action(changed: usize) -> Result<(), CoreError> {
    if changed == 1 {
        Ok(())
    } else {
        Err(invalid("The action is no longer available in this meeting"))
    }
}
