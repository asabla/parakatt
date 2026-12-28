use super::*;

fn legacy_history(path: &Path) {
    let conn = Connection::open(path).unwrap();
    conn.execute_batch(
        "CREATE TABLE transcriptions (
            id TEXT PRIMARY KEY, created_at TEXT NOT NULL, duration_secs REAL NOT NULL,
            source TEXT NOT NULL, mode TEXT NOT NULL, audio_source TEXT,
            app_context TEXT, title TEXT, text TEXT NOT NULL
        );
        INSERT INTO transcriptions VALUES
            ('old', '2025-01-02T10:00:00Z', 5, 'meeting', 'dictation', NULL, NULL,
             'Veckomöte', 'Uppföljning på fredag');
        CREATE TABLE transcript_segments (
            id INTEGER PRIMARY KEY AUTOINCREMENT, transcription_id TEXT NOT NULL,
            text TEXT NOT NULL, start_secs REAL NOT NULL, end_secs REAL NOT NULL,
            chunk_index INTEGER
        );
        INSERT INTO transcript_segments VALUES (1,'old','Uppföljning på fredag',0,5,NULL);",
    )
    .unwrap();
}

fn matches(storage: &Storage, term: &str) -> Vec<String> {
    storage
        .list(&TranscriptionQuery {
            search_text: Some(term.into()),
            source_filter: Some("meeting".into()),
            limit: 10,
            offset: 0,
        })
        .unwrap()
        .into_iter()
        .map(|record| record.id)
        .collect()
}

#[test]
fn legacy_upgrade_and_restore_index_existing_records_and_preserve_timing() {
    let dir = tempfile::tempdir().unwrap();
    let database = dir.path().join("transcriptions.db");
    legacy_history(&database);
    let backup = dir.path().join("legacy.db");
    std::fs::copy(&database, &backup).unwrap();
    let mut storage = Storage::open(dir.path()).unwrap();
    assert_eq!(matches(&storage, "fredag"), ["old"]);
    storage.delete("old").unwrap();
    storage.import_from(&backup, dir.path()).unwrap();
    drop(storage);
    let storage = Storage::open(dir.path()).unwrap();
    assert_eq!(matches(&storage, "Veckomöte"), ["old"]);
    let segments = storage.get_segments("old").unwrap();
    assert_eq!(segments.len(), 1);
    assert_eq!(segments[0].speaker, None);
    assert_eq!(segments[0].end_secs, 5.0);
    let mut row = storage.get("old").unwrap();
    row.text = "Måndag".into();
    storage.save(&row).unwrap();
    assert!(matches(&storage, "fredag").is_empty());
    assert_eq!(matches(&storage, "Måndag"), ["old"]);
    storage.delete("old").unwrap();
    assert!(matches(&storage, "Måndag").is_empty());
}

#[test]
fn late_schema_failure_rolls_back_and_leaves_existing_history_intact() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("transcriptions.db");
    legacy_history(&path);
    let conn = Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE meeting_actions (incompatible TEXT);")
        .unwrap();
    assert!(Storage::open(dir.path()).is_err());
    let partial: i64 = conn
        .query_row(
            "SELECT count(*) FROM sqlite_schema WHERE name='transcriptions_fts'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(partial, 0);
    conn.execute_batch("DROP TABLE meeting_actions;").unwrap();
    let storage = Storage::open(dir.path()).unwrap();
    assert_eq!(matches(&storage, "fredag"), ["old"]);
}

#[test]
fn repairs_an_index_created_after_the_original_rows() {
    let dir = tempfile::tempdir().unwrap();
    let database = dir.path().join("transcriptions.db");
    legacy_history(&database);
    // Older versions created an empty external-content index over existing rows.
    let conn = Connection::open(&database).unwrap();
    conn.execute_batch(
        "CREATE VIRTUAL TABLE transcriptions_fts USING fts5(
            title, text, content=transcriptions, content_rowid=rowid
        );",
    )
    .unwrap();
    drop(conn);
    let storage = Storage::open(dir.path()).unwrap();
    assert_eq!(matches(&storage, "fredag"), ["old"]);
    drop(storage);
    let storage = Storage::open(dir.path()).unwrap();
    assert_eq!(matches(&storage, "fredag"), ["old"]);
}

#[test]
fn checks_a_healthy_legacy_index_once_and_preserves_newer_versions() {
    let dir = tempfile::tempdir().unwrap();
    legacy_history(&dir.path().join("transcriptions.db"));
    let storage = Storage::open(dir.path()).unwrap();
    storage.conn.pragma_update(None, "user_version", 0).unwrap();
    drop(storage);
    for expected in [1, 2] {
        let storage = Storage::open(dir.path()).unwrap();
        let version: i32 = storage
            .conn
            .pragma_query_value(None, "user_version", |row| row.get(0))
            .unwrap();
        assert_eq!(version, expected);
        assert_eq!(matches(&storage, "fredag"), ["old"]);
        storage.conn.pragma_update(None, "user_version", 2).unwrap();
    }
}
