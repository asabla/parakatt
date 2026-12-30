/// SQLite-backed storage for transcription history with FTS5 full-text search.
use std::path::Path;

use rusqlite::{params, Connection};

use crate::{CoreError, TimestampedSegment};

/// A persisted transcription record.
#[derive(Debug, Clone, uniffi::Record)]
pub struct StoredTranscription {
    pub id: String,
    pub created_at: String,
    pub duration_secs: f64,
    /// "push_to_talk" or "meeting"
    pub source: String,
    pub mode: String,
    pub audio_source: Option<String>,
    pub app_context: Option<String>,
    pub title: Option<String>,
    pub text: String,
}

/// Query parameters for listing/searching transcriptions.
#[derive(Debug, Clone, uniffi::Record)]
pub struct TranscriptionQuery {
    /// FTS5 search query (if empty, no text filter is applied).
    pub search_text: Option<String>,
    /// Exact stored source, desktop category ("meetings" or "media"), or None for all.
    pub source_filter: Option<String>,
    pub limit: u32,
    pub offset: u32,
}

/// Apply the same category before pagination for plain and full-text results.
/// Keep singular source filters exact for existing API clients.
fn source_predicate(
    source: &str,
    values: &mut Vec<Box<dyn rusqlite::types::ToSql>>,
) -> &'static str {
    match source {
        "meetings" => "(t.source = 'meeting' OR (t.source = 'import' AND t.audio_source IN ('teams','slack')))",
        "media" => "(t.source = 'import' AND (t.audio_source IS NULL OR t.audio_source NOT IN ('teams','slack')))",
        exact => {
            values.push(Box::new(exact.to_owned()));
            "t.source = ?"
        }
    }
}

/// Manages the transcription SQLite database.
pub struct Storage {
    pub(crate) conn: Connection,
}

impl Storage {
    /// Open or create the database at the given directory.
    /// The database file will be `transcriptions.db` inside `data_dir`.
    pub fn open(data_dir: &Path) -> Result<Self, CoreError> {
        std::fs::create_dir_all(data_dir)
            .map_err(|e| CoreError::IoError(format!("Failed to create data dir: {e}")))?;

        let db_path = data_dir.join("transcriptions.db");
        let conn = Connection::open(&db_path)
            .map_err(|e| CoreError::IoError(format!("Failed to open database: {e}")))?;

        // Enable WAL mode for better concurrent read/write performance.
        conn.execute_batch("PRAGMA journal_mode=WAL;")
            .map_err(|e| CoreError::IoError(format!("Failed to set WAL mode: {e}")))?;

        // Enable foreign key constraints for CASCADE deletes.
        conn.execute_batch("PRAGMA foreign_keys=ON;")
            .map_err(|e| CoreError::IoError(format!("Failed to enable foreign keys: {e}")))?;

        // SQLite's built-in lower()/NOCASE are ASCII-only. Local and provider
        // speaker labels need Unicode-aware matching (for example Åsa/åsa).
        conn.create_scalar_function(
            "parakatt_name_contains",
            2,
            rusqlite::functions::FunctionFlags::SQLITE_UTF8
                | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC,
            |context| {
                let name: Option<String> = context.get(0)?;
                let search: String = context.get(1)?;
                Ok(name.is_some_and(|name| name.to_lowercase().contains(&search.to_lowercase())))
            },
        )
        .map_err(|e| CoreError::IoError(format!("Failed to register speaker search: {e}")))?;

        let storage = Self { conn };
        storage.migrate_all()?;
        Ok(storage)
    }

    /// Keep a failed upgrade retryable, including upgrades of staged backups.
    fn migrate_all(&self) -> Result<(), CoreError> {
        let migration = rusqlite::Transaction::new_unchecked(
            &self.conn,
            rusqlite::TransactionBehavior::Immediate,
        )
        .map_err(|error| CoreError::IoError(format!("Cannot start history upgrade: {error}")))?;
        let had_search_index =
            self.conn
                .table_exists(None, "transcriptions_fts")
                .map_err(|error| {
                    CoreError::IoError(format!("Cannot inspect history index: {error}"))
                })?;

        self.migrate()?;
        self.migrate_recovery()?;
        self.migrate_imports()?;
        self.migrate_transcript_imports()?;
        self.migrate_speaker_review()?;
        self.migrate_meeting_actions()?;
        self.migrate_minutes()?;
        self.migrate_archive()?;

        self.ensure_history_index(had_search_index)?;
        migration
            .commit()
            .map_err(|error| CoreError::IoError(format!("Cannot commit history upgrade: {error}")))
    }

    fn ensure_history_index(&self, had_search_index: bool) -> Result<(), CoreError> {
        // Version zero includes databases upgraded by releases that installed
        // FTS triggers without indexing rows already in the content table.
        let version: i32 = self
            .conn
            .pragma_query_value(None, "user_version", |row| row.get(0))
            .map_err(|error| CoreError::IoError(format!("Cannot read history version: {error}")))?;
        if version >= 1 && had_search_index {
            return Ok(());
        }
        let rebuild = if had_search_index {
            // rank=1 compares the index to the external content, once per upgrade.
            match self.conn.execute(
                "INSERT INTO transcriptions_fts(transcriptions_fts, rank) VALUES('integrity-check', 1)",
                [],
            ) {
                Ok(_) => false,
                Err(rusqlite::Error::SqliteFailure(code, _))
                    if code.extended_code == rusqlite::ffi::SQLITE_CORRUPT_VTAB => true,
                Err(error) => return Err(CoreError::IoError(format!("Cannot verify history index: {error}"))),
            }
        } else {
            true
        };
        if rebuild {
            self.conn
                .execute(
                    "INSERT INTO transcriptions_fts(transcriptions_fts) VALUES('rebuild')",
                    [],
                )
                .map_err(|error| {
                    CoreError::IoError(format!("Cannot index existing history: {error}"))
                })?;
        }
        if version < 1 {
            self.conn
                .pragma_update(None, "user_version", 1)
                .map_err(|error| {
                    CoreError::IoError(format!("Cannot record history upgrade: {error}"))
                })?;
        }
        Ok(())
    }

    /// Run database migrations.
    fn migrate(&self) -> Result<(), CoreError> {
        self.conn
            .execute_batch(
                "
                CREATE TABLE IF NOT EXISTS transcriptions (
                    id TEXT PRIMARY KEY,
                    created_at TEXT NOT NULL,
                    duration_secs REAL NOT NULL,
                    source TEXT NOT NULL,
                    mode TEXT NOT NULL,
                    audio_source TEXT,
                    app_context TEXT,
                    title TEXT,
                    text TEXT NOT NULL
                );

                CREATE VIRTUAL TABLE IF NOT EXISTS transcriptions_fts USING fts5(
                    title, text, content=transcriptions, content_rowid=rowid
                );

                -- Triggers to keep FTS index in sync.
                CREATE TRIGGER IF NOT EXISTS transcriptions_ai AFTER INSERT ON transcriptions BEGIN
                    INSERT INTO transcriptions_fts(rowid, title, text)
                    VALUES (new.rowid, new.title, new.text);
                END;

                CREATE TRIGGER IF NOT EXISTS transcriptions_ad AFTER DELETE ON transcriptions BEGIN
                    INSERT INTO transcriptions_fts(transcriptions_fts, rowid, title, text)
                    VALUES ('delete', old.rowid, old.title, old.text);
                END;

                CREATE TRIGGER IF NOT EXISTS transcriptions_au AFTER UPDATE ON transcriptions BEGIN
                    INSERT INTO transcriptions_fts(transcriptions_fts, rowid, title, text)
                    VALUES ('delete', old.rowid, old.title, old.text);
                    INSERT INTO transcriptions_fts(rowid, title, text)
                    VALUES (new.rowid, new.title, new.text);
                END;

                -- Timestamp segments for timeline navigation.
                CREATE TABLE IF NOT EXISTS transcript_segments (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    transcription_id TEXT NOT NULL,
                    text TEXT NOT NULL,
                    start_secs REAL NOT NULL,
                    end_secs REAL NOT NULL,
                    chunk_index INTEGER,
                    speaker TEXT,
                    FOREIGN KEY (transcription_id) REFERENCES transcriptions(id) ON DELETE CASCADE
                );
                CREATE TABLE IF NOT EXISTS transcription_processing (
                    transcription_id TEXT PRIMARY KEY REFERENCES transcriptions(id) ON DELETE CASCADE,
                    recognized_text TEXT NOT NULL,
                    status TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_segments_transcription
                    ON transcript_segments(transcription_id);

                CREATE INDEX IF NOT EXISTS idx_transcriptions_created_at
                    ON transcriptions(created_at DESC);
                CREATE INDEX IF NOT EXISTS idx_transcriptions_source
                    ON transcriptions(source);
                CREATE INDEX IF NOT EXISTS idx_transcriptions_source_created_at
                    ON transcriptions(source, created_at DESC);
                ",
            )
            .map_err(|e| CoreError::IoError(format!("Database migration failed: {e}")))?;

        // Speaker column added after initial release — add it to existing
        // databases. SQLite has no "ADD COLUMN IF NOT EXISTS", so probe first.
        let has_speaker: bool = self
            .conn
            .prepare("PRAGMA table_info(transcript_segments)")
            .and_then(|mut stmt| {
                let names: Vec<String> = stmt
                    .query_map([], |row| row.get::<_, String>(1))?
                    .filter_map(|r| r.ok())
                    .collect();
                Ok(names.iter().any(|n| n == "speaker"))
            })
            .map_err(|e| {
                CoreError::IoError(format!("Failed to inspect transcript_segments: {e}"))
            })?;
        if !has_speaker {
            self.conn
                .execute_batch("ALTER TABLE transcript_segments ADD COLUMN speaker TEXT;")
                .map_err(|e| CoreError::IoError(format!("Failed to add speaker column: {e}")))?;
        }

        Ok(())
    }

    pub fn save_complete(
        &self,
        transcription: &StoredTranscription,
        segments: &[TimestampedSegment],
        summary: &crate::processing::ProcessingSummary,
    ) -> Result<String, CoreError> {
        let tx = self
            .conn
            .unchecked_transaction()
            .map_err(|e| CoreError::IoError(e.to_string()))?;
        let id = self.save_complete_inner(transcription, segments, summary)?;
        tx.commit().map_err(|e| CoreError::IoError(e.to_string()))?;
        Ok(id)
    }

    pub(crate) fn save_complete_inner(
        &self,
        transcription: &StoredTranscription,
        segments: &[TimestampedSegment],
        summary: &crate::processing::ProcessingSummary,
    ) -> Result<String, CoreError> {
        let id = self.save(transcription)?;
        self.conn
            .execute(
                "DELETE FROM transcript_segments WHERE transcription_id=?1",
                [&id],
            )
            .map_err(|e| CoreError::IoError(e.to_string()))?;
        self.save_segments(&id, segments, None)?;
        self.save_processing(&id, summary)?;
        Ok(id)
    }
    pub fn export_to(&self, path: &Path) -> Result<(), CoreError> {
        #[cfg(unix)]
        if let (Some(database), Ok(target)) = (self.conn.path(), path.metadata()) {
            use std::os::unix::fs::MetadataExt;
            let source = std::fs::metadata(database).map_err(crate::media_import::io)?;
            if (source.dev(), source.ino()) == (target.dev(), target.ino()) {
                return Err(CoreError::IoError(
                    "Choose a backup outside the live database".into(),
                ));
            }
        }
        // A failed scrub must never leave recovery audio at the export destination.
        let mut staged = Connection::open("").map_err(crate::media_import::io)?;
        rusqlite::backup::Backup::new(&self.conn, &mut staged)
            .and_then(|backup| {
                backup.run_to_completion(128, std::time::Duration::from_millis(5), None)
            })
            .map_err(crate::media_import::io)?;
        staged
            .execute_batch(
                "PRAGMA secure_delete=ON;
             UPDATE recording_chunks SET audio=NULL;
             UPDATE capture_blocks SET audio=NULL;
             VACUUM;",
            )
            .map_err(crate::media_import::io)?;
        staged
            .backup(
                rusqlite::MAIN_DB,
                path,
                None::<fn(rusqlite::backup::Progress)>,
            )
            .map_err(crate::media_import::io)
    }
    pub fn import_from(&mut self, source: &Path, work_directory: &Path) -> Result<(), CoreError> {
        let staging = work_directory.join(format!("restore-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&staging).map_err(|e| CoreError::IoError(e.to_string()))?;
        let result = (|| {
            let input =
                Connection::open_with_flags(source, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                    .map_err(|e| CoreError::IoError(e.to_string()))?;
            let integrity: String = input
                .query_row("PRAGMA quick_check", [], |r| r.get(0))
                .map_err(|e| CoreError::IoError(e.to_string()))?;
            if integrity != "ok" {
                return Err(CoreError::IoError(
                    "The backup failed its integrity check".into(),
                ));
            }
            input.prepare("SELECT id,created_at,duration_secs,source,mode,audio_source,app_context,title,text FROM transcriptions LIMIT 0").map_err(|e|CoreError::IoError(e.to_string()))?;
            input
                .backup(
                    rusqlite::MAIN_DB,
                    staging.join("transcriptions.db"),
                    None::<fn(rusqlite::backup::Progress)>,
                )
                .map_err(|e| CoreError::IoError(e.to_string()))?;
            let verified = Self::open(&staging)?;
            verified.clear_recovery_audio()?;
            verified
                .conn
                .execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")
                .map_err(|e| CoreError::IoError(e.to_string()))?;
            drop(verified);
            self.conn
                .restore(
                    rusqlite::MAIN_DB,
                    staging.join("transcriptions.db"),
                    None::<fn(rusqlite::backup::Progress)>,
                )
                .map_err(|e| CoreError::IoError(e.to_string()))?;
            Ok(())
        })();
        if let Err(cleanup) = std::fs::remove_dir_all(staging) {
            log::warn!("Could not remove temporary restore database: {cleanup}");
        }
        result
    }

    pub fn save_processing(
        &self,
        id: &str,
        summary: &crate::processing::ProcessingSummary,
    ) -> Result<(), CoreError> {
        self.conn.execute("INSERT INTO transcription_processing (transcription_id, recognized_text, status) VALUES (?1, ?2, ?3) ON CONFLICT(transcription_id) DO UPDATE SET recognized_text=excluded.recognized_text, status=excluded.status", params![id, summary.recognized_text, summary.status]).map_err(|e|CoreError::IoError(e.to_string()))?;
        Ok(())
    }
    pub fn get_processing(
        &self,
        id: &str,
    ) -> Result<crate::processing::ProcessingSummary, CoreError> {
        self.conn.query_row("SELECT COALESCE(p.recognized_text,t.text), COALESCE(p.status,'legacy') FROM transcriptions t LEFT JOIN transcription_processing p ON p.transcription_id=t.id WHERE t.id=?1", [id], |row| Ok(crate::processing::ProcessingSummary { recognized_text:row.get(0)?,status:row.get(1)? })).map_err(|e|CoreError::IoError(e.to_string()))
    }

    /// Save a new transcription. Returns the generated ID.
    pub fn save(&self, transcription: &StoredTranscription) -> Result<String, CoreError> {
        self.conn
            .execute(
                "INSERT INTO transcriptions (id, created_at, duration_secs, source, mode, audio_source, app_context, title, text)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9) ON CONFLICT(id) DO UPDATE SET text=excluded.text,duration_secs=excluded.duration_secs,source=excluded.source,mode=excluded.mode",
                params![
                    transcription.id,
                    transcription.created_at,
                    transcription.duration_secs,
                    transcription.source,
                    transcription.mode,
                    transcription.audio_source,
                    transcription.app_context,
                    transcription.title,
                    transcription.text,
                ],
            )
            .map_err(|e| CoreError::IoError(format!("Failed to save transcription: {e}")))?;

        Ok(transcription.id.clone())
    }

    /// List transcriptions with optional filtering.
    pub fn list(&self, query: &TranscriptionQuery) -> Result<Vec<StoredTranscription>, CoreError> {
        if let Some(search) = &query.search_text {
            if !search.trim().is_empty() {
                return self.search_fts(search, &query.source_filter, query.limit, query.offset);
            }
        }

        let mut sql = String::from(
            "SELECT id, created_at, duration_secs, source, mode, audio_source, app_context, title, text
             FROM transcriptions AS t"
        );
        let mut param_values: Vec<Box<dyn rusqlite::types::ToSql>> = Vec::new();
        if let Some(source) = &query.source_filter {
            sql.push_str(" WHERE ");
            sql.push_str(source_predicate(source, &mut param_values));
        }
        sql.push_str(" ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?");
        param_values.push(Box::new(query.limit));
        param_values.push(Box::new(query.offset));

        let mut stmt = self
            .conn
            .prepare(&sql)
            .map_err(|e| CoreError::IoError(format!("Query failed: {e}")))?;

        let param_refs: Vec<&dyn rusqlite::types::ToSql> =
            param_values.iter().map(|p| p.as_ref()).collect();
        let rows = stmt
            .query_map(param_refs.as_slice(), |row| {
                Ok(StoredTranscription {
                    id: row.get(0)?,
                    created_at: row.get(1)?,
                    duration_secs: row.get(2)?,
                    source: row.get(3)?,
                    mode: row.get(4)?,
                    audio_source: row.get(5)?,
                    app_context: row.get(6)?,
                    title: row.get(7)?,
                    text: row.get(8)?,
                })
            })
            .map_err(|e| CoreError::IoError(format!("Query failed: {e}")))?;

        let mut results = Vec::new();
        for row in rows {
            results.push(row.map_err(|e| CoreError::IoError(format!("Row read failed: {e}")))?);
        }

        Ok(results)
    }

    /// Full-text search using FTS5.
    fn search_fts(
        &self,
        search_text: &str,
        source_filter: &Option<String>,
        limit: u32,
        offset: u32,
    ) -> Result<Vec<StoredTranscription>, CoreError> {
        let mut sql = String::from(
            "WITH matches AS MATERIALIZED (
                SELECT rowid, rank FROM transcriptions_fts WHERE transcriptions_fts MATCH ?1
             )
             SELECT t.id, t.created_at, t.duration_secs, t.source, t.mode,
                    t.audio_source, t.app_context, t.title, t.text
             FROM transcriptions t LEFT JOIN matches fts ON t.rowid = fts.rowid
             WHERE (fts.rowid IS NOT NULL
                 OR EXISTS (SELECT 1 FROM transcript_segments s WHERE s.transcription_id=t.id
                            AND parakatt_name_contains(s.speaker, ?1))
                 OR EXISTS (SELECT 1 FROM current_speaker_edits e WHERE e.transcription_id=t.id
                            AND parakatt_name_contains(e.display_name, ?1))
                 OR EXISTS (SELECT 1 FROM transcript_speaker_aliases a WHERE a.transcription_id=t.id
                            AND (parakatt_name_contains(a.original, ?1) OR parakatt_name_contains(a.display_name, ?1))))",
        );
        let mut param_values: Vec<Box<dyn rusqlite::types::ToSql>> = Vec::new();
        param_values.push(Box::new(search_text.to_string()));
        if let Some(source) = source_filter {
            sql.push_str(" AND ");
            sql.push_str(source_predicate(source, &mut param_values));
        }
        sql.push_str(
            " ORDER BY fts.rank IS NULL, fts.rank, t.created_at DESC, t.id DESC LIMIT ? OFFSET ?",
        );
        param_values.push(Box::new(limit));
        param_values.push(Box::new(offset));

        let mut stmt = self
            .conn
            .prepare(&sql)
            .map_err(|e| CoreError::IoError(format!("FTS query failed: {e}")))?;

        let param_refs: Vec<&dyn rusqlite::types::ToSql> =
            param_values.iter().map(|p| p.as_ref()).collect();
        let rows = stmt
            .query_map(param_refs.as_slice(), |row| {
                Ok(StoredTranscription {
                    id: row.get(0)?,
                    created_at: row.get(1)?,
                    duration_secs: row.get(2)?,
                    source: row.get(3)?,
                    mode: row.get(4)?,
                    audio_source: row.get(5)?,
                    app_context: row.get(6)?,
                    title: row.get(7)?,
                    text: row.get(8)?,
                })
            })
            .map_err(|e| CoreError::IoError(format!("FTS query failed: {e}")))?;

        let mut results = Vec::new();
        for row in rows {
            results.push(row.map_err(|e| CoreError::IoError(format!("Row read failed: {e}")))?);
        }

        Ok(results)
    }

    /// Get a single transcription by ID.
    pub fn get(&self, id: &str) -> Result<StoredTranscription, CoreError> {
        self.conn
            .query_row(
                "SELECT id, created_at, duration_secs, source, mode, audio_source, app_context, title, text
                 FROM transcriptions WHERE id = ?1",
                params![id],
                |row| {
                    Ok(StoredTranscription {
                        id: row.get(0)?,
                        created_at: row.get(1)?,
                        duration_secs: row.get(2)?,
                        source: row.get(3)?,
                        mode: row.get(4)?,
                        audio_source: row.get(5)?,
                        app_context: row.get(6)?,
                        title: row.get(7)?,
                        text: row.get(8)?,
                    })
                },
            )
            .map_err(|e| CoreError::IoError(format!("Transcription not found: {e}")))
    }

    /// Update the title of a transcription.
    pub fn update_title(&self, id: &str, title: &str) -> Result<(), CoreError> {
        let changed = self
            .conn
            .execute(
                "UPDATE transcriptions SET title = ?1 WHERE id = ?2",
                params![title, id],
            )
            .map_err(|e| CoreError::IoError(format!("Failed to update title: {e}")))?;

        if changed == 0 {
            return Err(CoreError::IoError(format!("Transcription not found: {id}")));
        }

        Ok(())
    }

    /// Save timestamp segments for a transcription (bulk insert).
    pub fn save_segments(
        &self,
        transcription_id: &str,
        segments: &[TimestampedSegment],
        chunk_index: Option<u32>,
    ) -> Result<(), CoreError> {
        if segments.is_empty() {
            return Ok(());
        }

        let mut stmt = self
            .conn
            .prepare(
                "INSERT INTO transcript_segments (transcription_id, text, start_secs, end_secs, chunk_index, speaker)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            )
            .map_err(|e| CoreError::IoError(format!("Failed to prepare segment insert: {e}")))?;

        for seg in segments {
            stmt.execute(params![
                transcription_id,
                seg.text,
                seg.start_secs,
                seg.end_secs,
                chunk_index,
                seg.speaker,
            ])
            .map_err(|e| CoreError::IoError(format!("Failed to save segment: {e}")))?;
        }

        Ok(())
    }

    /// Get timestamp segments for a transcription, ordered by start time.
    pub fn get_segments(
        &self,
        transcription_id: &str,
    ) -> Result<Vec<TimestampedSegment>, CoreError> {
        let mut segments: Vec<_> = self
            .reviewed_passages(transcription_id, false)?
            .into_iter()
            .filter_map(|(_, item)| {
                let row = item.passage;
                Some(TimestampedSegment {
                    text: row.text,
                    speaker: row.speaker,
                    start_secs: row.start_secs?,
                    end_secs: row.end_secs?,
                })
            })
            .collect();
        // Provider order can differ from the timeline. Resolve names before sorting.
        segments.sort_by(|a, b| a.start_secs.total_cmp(&b.start_secs));
        Ok(segments)
    }

    /// Delete a transcription by ID.
    pub fn delete(&self, id: &str) -> Result<(), CoreError> {
        self.conn
            .execute("DELETE FROM transcriptions WHERE id = ?1", params![id])
            .map_err(|e| CoreError::IoError(format!("Failed to delete transcription: {e}")))?;

        Ok(())
    }

    /// Delete multiple transcriptions by IDs.
    ///
    /// Wrapped in a transaction so a mid-loop failure doesn't leave the
    /// caller with a partially-deleted batch (and a stale UI list).
    pub fn delete_many(&self, ids: &[String]) -> Result<u32, CoreError> {
        self.conn
            .execute("BEGIN", [])
            .map_err(|e| CoreError::IoError(format!("Failed to begin delete batch: {e}")))?;

        let mut count = 0u32;
        for id in ids {
            match self
                .conn
                .execute("DELETE FROM transcriptions WHERE id = ?1", params![id])
            {
                Ok(rows) => {
                    count += u32::from(rows != 0);
                }
                Err(e) => {
                    if let Err(rb) = self.conn.execute("ROLLBACK", []) {
                        // ROLLBACK failure leaves the connection in an
                        // open transaction state — surface it so the
                        // next confused write has a breadcrumb.
                        log::error!("delete_many ROLLBACK failed after {id} error: {rb}");
                    }
                    return Err(CoreError::IoError(format!(
                        "Failed to delete transcription {id}: {e}"
                    )));
                }
            }
        }

        self.conn
            .execute("COMMIT", [])
            .map_err(|e| CoreError::IoError(format!("Failed to commit delete batch: {e}")))?;

        Ok(count)
    }

    /// Get usage statistics: total transcriptions, total duration, word count, and per-mode counts.
    pub fn get_statistics(&self) -> Result<Vec<(String, String)>, CoreError> {
        let mut stats = Vec::new();

        // Total count and duration
        let (total_count, total_duration): (u32, f64) = self
            .conn
            .query_row(
                "SELECT COUNT(*), COALESCE(SUM(duration_secs), 0) FROM transcriptions",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(|e| CoreError::IoError(format!("Stats query failed: {e}")))?;

        let hours = total_duration / 3600.0;
        stats.push(("Total transcriptions".into(), total_count.to_string()));
        stats.push(("Total duration".into(), format!("{:.1}h", hours)));

        // Word count
        let word_count: u32 = self.conn.query_row(
            "SELECT COALESCE(SUM(LENGTH(text) - LENGTH(REPLACE(text, ' ', '')) + 1), 0) FROM transcriptions WHERE text != ''",
            [],
            |row| row.get(0),
        ).map_err(|e| CoreError::IoError(format!("Word count query failed: {e}")))?;
        stats.push(("Total words".into(), word_count.to_string()));

        // Per-source counts
        let mut stmt = self
            .conn
            .prepare("SELECT source, COUNT(*) FROM transcriptions GROUP BY source ORDER BY source")
            .map_err(|e| CoreError::IoError(format!("Source stats query failed: {e}")))?;

        let rows = stmt
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, u32>(1)?))
            })
            .map_err(|e| CoreError::IoError(format!("Source stats query failed: {e}")))?;

        for row in rows {
            let (source, count) =
                row.map_err(|e| CoreError::IoError(format!("Row read failed: {e}")))?;
            let label = match source.as_str() {
                "push_to_talk" => "Voice notes".into(),
                "meeting" => "Meetings".into(),
                other => other.to_string(),
            };
            stats.push((label, count.to_string()));
        }

        // Per-mode counts
        let mut stmt = self
            .conn
            .prepare(
                "SELECT mode, COUNT(*) FROM transcriptions GROUP BY mode ORDER BY COUNT(*) DESC",
            )
            .map_err(|e| CoreError::IoError(format!("Mode stats query failed: {e}")))?;

        let rows = stmt
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, u32>(1)?))
            })
            .map_err(|e| CoreError::IoError(format!("Mode stats query failed: {e}")))?;

        for row in rows {
            let (mode, count) =
                row.map_err(|e| CoreError::IoError(format!("Row read failed: {e}")))?;
            stats.push((format!("Mode: {mode}"), count.to_string()));
        }

        // Average duration
        if total_count > 0 {
            let avg_secs = total_duration / total_count as f64;
            let avg_formatted = if avg_secs >= 60.0 {
                format!("{:.0}m {:.0}s", avg_secs / 60.0, avg_secs % 60.0)
            } else {
                format!("{:.1}s", avg_secs)
            };
            stats.push(("Avg duration".into(), avg_formatted));
        }

        // Longest transcription
        let longest: Option<(String, f64)> = self.conn.query_row(
            "SELECT COALESCE(title, 'Untitled'), duration_secs FROM transcriptions ORDER BY duration_secs DESC LIMIT 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        ).ok();
        if let Some((title, dur)) = longest {
            let dur_fmt = if dur >= 3600.0 {
                format!("{:.0}h {:.0}m", dur / 3600.0, (dur % 3600.0) / 60.0)
            } else if dur >= 60.0 {
                format!("{:.0}m {:.0}s", dur / 60.0, dur % 60.0)
            } else {
                format!("{:.0}s", dur)
            };
            stats.push(("Longest".into(), format!("{} ({})", title, dur_fmt)));
        }

        // Total segments (timeline entries)
        let segment_count: u32 = self
            .conn
            .query_row("SELECT COUNT(*) FROM transcript_segments", [], |row| {
                row.get(0)
            })
            .unwrap_or(0);
        stats.push(("Total segments".into(), segment_count.to_string()));

        // Database size
        let db_size: i64 = self
            .conn
            .query_row(
                "SELECT page_count * page_size FROM pragma_page_count, pragma_page_size",
                [],
                |row| row.get(0),
            )
            .unwrap_or(0);
        let size_mb = db_size as f64 / (1024.0 * 1024.0);
        stats.push(("Database size".into(), format!("{:.1} MB", size_mb)));

        Ok(stats)
    }

    /// Delete transcriptions older than the given number of days.
    /// Returns the number of transcriptions deleted.
    ///
    /// Wrapped in a transaction so a mid-statement failure (FTS trigger,
    /// CASCADE on `transcript_segments`, etc.) doesn't leave the DB with
    /// the parent row deleted but child rows orphaned.
    pub fn delete_older_than(&self, days: u32) -> Result<u32, CoreError> {
        Ok(self.apply_retention(days, 0, None)?.transcripts)
    }

    /// Force a WAL checkpoint so all data is written to the main database file.
    /// Useful before copying the database file for backup.
    pub fn checkpoint(&self) -> Result<(), CoreError> {
        self.conn
            .execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .map_err(|e| CoreError::IoError(format!("WAL checkpoint failed: {e}")))?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_storage() -> (Storage, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::open(dir.path()).unwrap();
        (storage, dir)
    }

    fn sample_transcription(source: &str, text: &str) -> StoredTranscription {
        StoredTranscription {
            id: uuid::Uuid::new_v4().to_string(),
            created_at: "2026-03-30T14:30:00Z".to_string(),
            duration_secs: 60.0,
            source: source.to_string(),
            mode: "dictation".to_string(),
            audio_source: Some("mic".to_string()),
            app_context: None,
            title: Some("Test transcription".to_string()),
            text: text.to_string(),
        }
    }

    #[test]
    fn test_save_and_get() {
        let (storage, _dir) = temp_storage();
        let t = sample_transcription("push_to_talk", "hello world");
        let id = storage.save(&t).unwrap();
        let loaded = storage.get(&id).unwrap();
        assert_eq!(loaded.text, "hello world");
        assert_eq!(loaded.source, "push_to_talk");
    }

    #[test]
    fn test_list_all() {
        let (storage, _dir) = temp_storage();
        storage
            .save(&sample_transcription("push_to_talk", "first"))
            .unwrap();
        storage
            .save(&sample_transcription("meeting", "second"))
            .unwrap();

        let query = TranscriptionQuery {
            search_text: None,
            source_filter: None,
            limit: 50,
            offset: 0,
        };
        let results = storage.list(&query).unwrap();
        assert_eq!(results.len(), 2);
    }

    #[test]
    fn test_list_with_source_filter() {
        let (storage, _dir) = temp_storage();
        storage
            .save(&sample_transcription("push_to_talk", "ptt one"))
            .unwrap();
        storage
            .save(&sample_transcription("meeting", "meeting one"))
            .unwrap();

        let query = TranscriptionQuery {
            search_text: None,
            source_filter: Some("meeting".to_string()),
            limit: 50,
            offset: 0,
        };
        let results = storage.list(&query).unwrap();
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].source, "meeting");
    }

    #[test]
    fn meeting_categories_filter_before_search_pagination() {
        let (storage, _dir) = temp_storage();
        for (id, source, audio) in [
            ("a", "import", Some("teams")),
            ("b", "import", None),
            ("c", "meeting", Some("system")),
            ("d", "import", Some("file")),
            ("e", "import", Some("slack")),
            ("f", "push_to_talk", None),
        ] {
            let mut item = sample_transcription(source, "weekly");
            item.id = id.into();
            item.audio_source = audio.map(String::from);
            storage.save(&item).unwrap();
        }
        for search in [None, Some("weekly")] {
            let ids = |source: &str, limit, offset| {
                storage
                    .list(&TranscriptionQuery {
                        search_text: search.map(String::from),
                        source_filter: Some(source.into()),
                        limit,
                        offset,
                    })
                    .unwrap()
                    .into_iter()
                    .map(|row| row.id)
                    .collect::<Vec<_>>()
            };
            assert_eq!(ids("meetings", 2, 0), ["e", "c"]);
            assert_eq!(ids("meetings", 2, 2), ["a"]);
            assert_eq!(ids("media", 10, 0), ["d", "b"]);
            assert_eq!(ids("import", 10, 0), ["e", "d", "b", "a"]);
            assert_eq!(ids("meeting", 10, 0), ["c"]);
            assert_eq!(ids("push_to_talk", 10, 0), ["f"]);
        }
    }

    #[test]
    fn test_fts_search() {
        let (storage, _dir) = temp_storage();
        storage
            .save(&sample_transcription(
                "push_to_talk",
                "the quick brown fox jumps",
            ))
            .unwrap();
        storage
            .save(&sample_transcription(
                "push_to_talk",
                "lazy dog sleeps all day",
            ))
            .unwrap();

        let query = TranscriptionQuery {
            search_text: Some("fox".to_string()),
            source_filter: None,
            limit: 50,
            offset: 0,
        };
        let results = storage.list(&query).unwrap();
        assert_eq!(results.len(), 1);
        assert!(results[0].text.contains("fox"));
    }

    #[test]
    fn test_update_title() {
        let (storage, _dir) = temp_storage();
        let t = sample_transcription("meeting", "some text");
        let id = storage.save(&t).unwrap();

        storage.update_title(&id, "Weekly standup").unwrap();
        let loaded = storage.get(&id).unwrap();
        assert_eq!(loaded.title, Some("Weekly standup".to_string()));
    }

    #[test]
    fn test_delete() {
        let (storage, _dir) = temp_storage();
        let t = sample_transcription("push_to_talk", "delete me");
        let id = storage.save(&t).unwrap();

        storage.delete(&id).unwrap();
        assert!(storage.get(&id).is_err());
    }

    #[test]
    fn test_delete_many_returns_actual_rows_deleted() {
        // Regression guard: delete_many's count is rows actually deleted,
        // not iterations attempted. A non-existent ID contributes 0, not 1.
        let (storage, _dir) = temp_storage();
        let id_a = storage
            .save(&sample_transcription("push_to_talk", "a"))
            .unwrap();
        let id_b = storage
            .save(&sample_transcription("push_to_talk", "b"))
            .unwrap();

        let count = storage
            .delete_many(&[id_a.clone(), id_b.clone(), "does-not-exist".to_string()])
            .unwrap();
        assert_eq!(count, 2, "non-existent IDs must not inflate the count");
        assert!(storage.get(&id_a).is_err());
        assert!(storage.get(&id_b).is_err());
    }

    #[test]
    fn retention_skips_unfinished_work_and_starts_legacy_note_clock_on_upgrade() {
        let (db, dir) = temp_storage();
        let mut old = sample_transcription("import", "unfinished");
        old.created_at = "2020-01-01T00:00:00Z".into();
        let id = db.save(&old).unwrap();
        db.begin_draft(&id, "meeting", "clean").unwrap();
        assert_eq!(db.delete_older_than(1).unwrap(), 0);
        db.conn.execute_batch("DELETE FROM recording_drafts;
            INSERT INTO import_jobs(id,job) SELECT id,json_object('state','paused') FROM transcriptions;
            DROP TRIGGER date_meeting_minute;
            ALTER TABLE meeting_minutes DROP COLUMN confirmed_at;
            INSERT INTO meeting_minutes SELECT 'entry',id,'{}' FROM transcriptions;").unwrap();
        drop(db);
        let db = Storage::open(dir.path()).unwrap();
        assert_eq!(db.preview_retention(1, 1).unwrap().notes, 0);
        assert_eq!(db.delete_older_than(1).unwrap(), 0);
        db.conn
            .execute_batch(
                "UPDATE import_jobs SET job=json_object('state','completed','kind','youtube');",
            )
            .unwrap();
        assert_eq!(db.delete_older_than(1).unwrap(), 0);
        db.conn
            .execute_batch(
                "UPDATE import_jobs SET job=json_object('state','completed','kind','file');",
            )
            .unwrap();
        assert_eq!(db.preview_retention(1, 1).unwrap().notes, 1);
        assert_eq!(db.delete_older_than(1).unwrap(), 1);
    }

    #[test]
    fn test_delete_older_than_commits_and_keeps_connection_usable() {
        // Regression guard: delete_older_than wraps its DELETE in an
        // explicit BEGIN/COMMIT. A bug in the transaction handling
        // (e.g. forgetting COMMIT, double BEGIN) would leave the
        // connection in a stuck transactional state and the next
        // write would fail. Run a follow-up DELETE to prove the
        // transaction was closed cleanly.
        let (storage, _dir) = temp_storage();
        let mut old = sample_transcription("push_to_talk", "ancient");
        old.created_at = "2020-01-01T00:00:00Z".to_string();
        let old_id = storage.save(&old).unwrap();

        let mut fresh = sample_transcription("push_to_talk", "recent");
        fresh.created_at = chrono::Utc::now().to_rfc3339();
        let fresh_id = storage.save(&fresh).unwrap();

        let count = storage.delete_older_than(30).unwrap();
        assert_eq!(count, 1, "only the old row should be deleted");
        assert!(storage.get(&old_id).is_err());
        assert!(storage.get(&fresh_id).is_ok());

        // Connection must still be usable — proves COMMIT ran.
        storage.delete(&fresh_id).unwrap();
        assert!(storage.get(&fresh_id).is_err());
    }

    #[test]
    fn test_delete_many_empty_input_is_noop() {
        // Empty input should still cleanly open + commit a transaction
        // without leaving the connection in a stuck state. Verified by
        // running a successful DELETE afterwards.
        let (storage, _dir) = temp_storage();
        let id = storage
            .save(&sample_transcription("push_to_talk", "still here"))
            .unwrap();

        let count = storage.delete_many(&[]).unwrap();
        assert_eq!(count, 0);
        // Connection still usable.
        storage.delete(&id).unwrap();
        assert!(storage.get(&id).is_err());
    }

    #[test]
    fn test_save_and_get_segments() {
        let (storage, _dir) = temp_storage();
        let t = sample_transcription("push_to_talk", "hello world");
        let id = storage.save(&t).unwrap();

        let segments = vec![
            TimestampedSegment {
                text: "hello".to_string(),
                start_secs: 0.0,
                end_secs: 1.5,
                speaker: None,
            },
            TimestampedSegment {
                text: "world".to_string(),
                start_secs: 1.5,
                end_secs: 3.0,
                speaker: None,
            },
        ];

        storage.save_segments(&id, &segments, None).unwrap();

        let loaded = storage.get_segments(&id).unwrap();
        assert_eq!(loaded.len(), 2);
        assert_eq!(loaded[0].text, "hello");
        assert!((loaded[0].start_secs - 0.0).abs() < 0.01);
        assert!((loaded[0].end_secs - 1.5).abs() < 0.01);
        assert_eq!(loaded[1].text, "world");
    }

    #[test]
    fn test_segments_deleted_with_transcription() {
        let (storage, _dir) = temp_storage();
        let t = sample_transcription("meeting", "test text");
        let id = storage.save(&t).unwrap();

        let segments = vec![TimestampedSegment {
            text: "test text".to_string(),
            start_secs: 0.0,
            end_secs: 2.0,
            speaker: None,
        }];
        storage.save_segments(&id, &segments, Some(0)).unwrap();

        storage.delete(&id).unwrap();
        let loaded = storage.get_segments(&id).unwrap();
        assert!(loaded.is_empty());
    }

    #[test]
    fn test_segments_roundtrip_speaker() {
        let (storage, _dir) = temp_storage();
        let t = sample_transcription("meeting", "mixed speakers");
        let id = storage.save(&t).unwrap();

        let segments = vec![
            TimestampedSegment {
                text: "mic says hi".to_string(),
                start_secs: 0.0,
                end_secs: 1.0,
                speaker: Some("Me".to_string()),
            },
            TimestampedSegment {
                text: "remote reply".to_string(),
                start_secs: 1.0,
                end_secs: 2.0,
                speaker: Some("Speaker 1".to_string()),
            },
            TimestampedSegment {
                text: "unlabelled".to_string(),
                start_secs: 2.0,
                end_secs: 3.0,
                speaker: None,
            },
        ];
        storage.save_segments(&id, &segments, None).unwrap();

        let loaded = storage.get_segments(&id).unwrap();
        assert_eq!(loaded.len(), 3);
        assert_eq!(loaded[0].speaker, Some("Me".to_string()));
        assert_eq!(loaded[1].speaker, Some("Speaker 1".to_string()));
        assert_eq!(loaded[2].speaker, None);
    }

    #[test]
    fn test_migration_adds_speaker_column_to_legacy_db() {
        use tempfile::tempdir;
        let dir = tempdir().unwrap();

        // Hand-craft a DB with the pre-speaker schema to simulate an upgrade.
        {
            let db_path = dir.path().join("transcriptions.db");
            let conn = Connection::open(&db_path).unwrap();
            conn.execute_batch(
                "CREATE TABLE transcript_segments (
                     id INTEGER PRIMARY KEY AUTOINCREMENT,
                     transcription_id TEXT NOT NULL,
                     text TEXT NOT NULL,
                     start_secs REAL NOT NULL,
                     end_secs REAL NOT NULL,
                     chunk_index INTEGER
                 );",
            )
            .unwrap();
        }

        // Re-open via Storage::open — migration must ADD COLUMN speaker.
        let storage = Storage::open(dir.path()).unwrap();
        let has_speaker: bool = storage
            .conn
            .prepare("PRAGMA table_info(transcript_segments)")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(1))
            .unwrap()
            .filter_map(|r| r.ok())
            .any(|n| n == "speaker");
        assert!(has_speaker, "speaker column was not added by migration");
    }

    #[test]
    fn test_pagination() {
        let (storage, _dir) = temp_storage();
        for i in 0..10 {
            storage
                .save(&sample_transcription("push_to_talk", &format!("item {i}")))
                .unwrap();
        }

        let query = TranscriptionQuery {
            search_text: None,
            source_filter: None,
            limit: 3,
            offset: 0,
        };
        let results = storage.list(&query).unwrap();
        assert_eq!(results.len(), 3);

        let query2 = TranscriptionQuery {
            search_text: None,
            source_filter: None,
            limit: 3,
            offset: 7,
        };
        let results2 = storage.list(&query2).unwrap();
        assert_eq!(results2.len(), 3);
    }
    #[test]
    fn completed_record_is_atomic_and_preserves_recognized_text() {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::open(dir.path()).unwrap();
        let row = sample_transcription("meeting", "Polished wording.");
        let summary = crate::processing::ProcessingSummary {
            recognized_text: "raw speech".into(),
            status: "completed".into(),
        };
        storage.conn.execute_batch("CREATE TRIGGER reject_summary BEFORE INSERT ON transcription_processing BEGIN SELECT RAISE(ABORT,'test'); END;").unwrap();
        assert!(storage.save_complete(&row, &[], &summary).is_err());
        assert!(storage.get(&row.id).is_err());
        storage
            .conn
            .execute_batch("DROP TRIGGER reject_summary")
            .unwrap();
        storage.save_complete(&row, &[], &summary).unwrap();
        assert_eq!(
            storage.get_processing(&row.id).unwrap().recognized_text,
            "raw speech"
        );
        assert_eq!(storage.get(&row.id).unwrap().text, "Polished wording.");
        storage.delete(&row.id).unwrap();
        assert!(storage.get_processing(&row.id).is_err());
    }
    #[test]
    fn backup_restore_includes_wal_and_processing_and_rejects_corruption() {
        let dir = tempfile::tempdir().unwrap();
        let mut storage = Storage::open(dir.path()).unwrap();
        let row = sample_transcription("meeting", "display");
        let summary = crate::processing::ProcessingSummary {
            recognized_text: "recognized".into(),
            status: "degraded".into(),
        };
        storage.save_complete(&row, &[], &summary).unwrap();
        let backup = dir.path().join("backup.db");
        storage.export_to(&backup).unwrap();
        storage.delete(&row.id).unwrap();
        storage.import_from(&backup, dir.path()).unwrap();
        assert_eq!(storage.get_processing(&row.id).unwrap().status, "degraded");
        let corrupt = dir.path().join("corrupt.db");
        std::fs::write(&corrupt, b"not sqlite").unwrap();
        assert!(storage.import_from(&corrupt, dir.path()).is_err());
        assert_eq!(storage.get(&row.id).unwrap().text, "display");
        assert_eq!(
            storage
                .list(&TranscriptionQuery {
                    search_text: Some("display".into()),
                    source_filter: None,
                    limit: 10,
                    offset: 0
                })
                .unwrap()
                .len(),
            1
        );
    }
    #[test]
    fn legacy_rows_remain_readable_without_processing_metadata() {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::open(dir.path()).unwrap();
        let row = sample_transcription("push_to_talk", "old history");
        storage.save(&row).unwrap();
        let summary = storage.get_processing(&row.id).unwrap();
        assert_eq!(summary.recognized_text, "old history");
        assert_eq!(summary.status, "legacy");
    }
}

#[cfg(test)]
mod upgrade_tests;
