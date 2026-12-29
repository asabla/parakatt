use parakatt_core::{
    minutes::MinutesTemplate,
    storage::{Storage, StoredTranscription, TranscriptionQuery},
    transcript_import::{TranscriptImportRequest, TranscriptProvider},
    TimestampedSegment,
};

fn local(db: &Storage) -> String {
    db.save(&StoredTranscription {
        id: "local".into(),
        source: "meeting".into(),
        title: None,
        created_at: "2026-12-01".into(),
        duration_secs: 50.0,
        mode: "dictation".into(),
        audio_source: Some("system".into()),
        app_context: None,
        text: "User notes".into(),
    })
    .unwrap()
}

fn turn(start: f64, speaker: &str, text: &str) -> TimestampedSegment {
    TimestampedSegment {
        start_secs: start,
        end_secs: start + 2.0,
        speaker: Some(speaker.into()),
        text: text.into(),
    }
}

#[test]
fn edits_follow_original_segments_and_reject_stale_selections() {
    let dir = tempfile::tempdir().unwrap();
    let db = Storage::open(dir.path()).unwrap();
    let id = local(&db);
    db.save_segments(
        &id,
        &[
            turn(1.0, "Speaker 1", "one"),
            turn(4.0, "Speaker 1", "two"),
            turn(6.0, "Overlapping speech", "three"),
        ],
        None,
    )
    .unwrap();
    let review = db.speaker_review(&id).unwrap();
    assert!(review.passages.iter().all(|r| r.uncertain));
    for name in ["", " ", "bad\nname"] {
        assert!(db
            .edit_speakers(&id, &review.revision, &[0], Some(name))
            .is_err());
    }
    assert!(db
        .edit_speakers(&id, &review.revision, &[0, 99], Some("Lee"))
        .is_err());
    assert!(!db.speaker_review(&id).unwrap().can_undo);
    db.edit_speakers(&id, &review.revision, &[1], Some("Åsa"))
        .unwrap();
    assert!(db
        .edit_speakers(&id, &review.revision, &[0], Some("Lee"))
        .is_err());
    assert!(db.undo_speakers(&id, &review.revision).is_err());
    db.set_speaker_alias(&id, "Speaker 1", "Robin").unwrap();
    let next = db.speaker_review(&id).unwrap();
    assert_eq!(next.passages[1].original.as_deref(), Some("Speaker 1"));
    assert!(!next.passages[1].uncertain);
    db.save_segments(&id, &[turn(0.0, "Speaker 2", "earlier chunk")], Some(1))
        .unwrap();
    assert!(db
        .edit_speakers(&id, &next.revision, &[0], Some("Lee"))
        .is_err());
    let timeline = db.get_segments(&id).unwrap();
    assert_eq!(timeline[1].speaker.as_deref(), Some("Robin"));
    assert_eq!(timeline[2].speaker.as_deref(), Some("Åsa"));
    assert_eq!(db.get(&id).unwrap().text, "User notes");
    let search = TranscriptionQuery {
        search_text: Some("åSA".into()),
        source_filter: None,
        limit: 10,
        offset: 0,
    };
    assert_eq!(db.list(&search).unwrap().len(), 1);
    db.undo_speakers(&id, &db.speaker_review(&id).unwrap().revision)
        .unwrap();
    assert!(db.list(&search).unwrap().is_empty());
    assert_eq!(
        db.get_segments(&id).unwrap()[2].speaker.as_deref(),
        Some("Robin")
    );
}

#[test]
fn merge_and_restore_are_reversible_across_restarts_and_untimed_imports() {
    let dir = tempfile::tempdir().unwrap();
    let db = Storage::open(dir.path()).unwrap();
    let request = TranscriptImportRequest {
        provider: TranscriptProvider::Slack,
        title: "Huddle".into(),
        source_id: None,
        content: include_str!("../../../Tests/Fixtures/huddle.json").into(),
    };
    let id = db.import_transcript(&request).unwrap().id;
    let original = db.speaker_review(&id).unwrap();
    let action = db
        .add_meeting_action(&id, "Follow up", None, None, 1)
        .unwrap();
    db.edit_speakers(&id, &original.revision, &[0, 1, 1], Some("Sam"))
        .unwrap();
    drop(db);
    let db = Storage::open(dir.path()).unwrap();
    assert!(!db.import_transcript(&request).unwrap().created);
    let merged = db.speaker_review(&id).unwrap();
    assert!(merged
        .passages
        .iter()
        .all(|p| p.corrected && p.passage.speaker.as_deref() == Some("Sam")));
    assert_eq!(
        db.transcript_origin(&id).unwrap().original_content,
        request.content
    );
    assert_eq!(
        db.meeting_actions(&id).unwrap()[0].source_quote,
        action.source_quote
    );
    assert_eq!(
        db.render_minutes(&id, MinutesTemplate::Full)
            .unwrap()
            .matches("Sam:")
            .count(),
        2
    );
    db.edit_speakers(&id, &merged.revision, &[1], None).unwrap();
    assert_eq!(
        db.get_segments(&id).unwrap()[0].speaker.as_deref(),
        Some("U456")
    );
    assert_eq!(
        db.imported_utterances(&id).unwrap()[0].speaker.as_deref(),
        Some("Sam")
    );
    db.undo_speakers(&id, &db.speaker_review(&id).unwrap().revision)
        .unwrap();
    assert_eq!(
        db.get_segments(&id).unwrap()[0].speaker.as_deref(),
        Some("Sam")
    );
    db.undo_speakers(&id, &merged.revision).unwrap();
    assert_eq!(db.speaker_review(&id).unwrap().revision, original.revision);
    db.delete(&id).unwrap();
    assert!(db.speaker_review(&id).is_err());
}
