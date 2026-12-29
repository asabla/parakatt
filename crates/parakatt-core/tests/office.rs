use parakatt_core::{
    storage::Storage,
    transcript_import::{TranscriptImportRequest, TranscriptProvider},
};

fn meeting(db: &Storage, name: &str) -> String {
    db.import_transcript(&TranscriptImportRequest {
        provider: TranscriptProvider::Slack,
        source_id: Some(name.into()),
        title: "Weekly".into(),
        content: include_str!("../../../Tests/Fixtures/huddle.json").replace("fredag", name),
    })
    .unwrap()
    .id
}

#[test]
fn explicit_series_share_live_actions_without_copying_or_changing_evidence() {
    let dir = tempfile::tempdir().unwrap();
    let db = Storage::open(dir.path()).unwrap();
    let first = meeting(&db, "first");
    let next = meeting(&db, "next");
    let other = meeting(&db, "other");
    let action = db
        .add_meeting_action(&first, "Verify", None, None, 0)
        .unwrap();
    db.add_meeting_action(&other, "Private", None, None, 0)
        .unwrap();
    for id in [&first, &next, &next] {
        db.set_meeting_series(id, Some("  Staff ")).unwrap();
    }
    assert!(db.set_meeting_series(&next, Some("bad\nseries")).is_err());
    let name = db.meeting_series(&next).unwrap();
    assert_eq!(name.as_deref(), Some("Staff"));
    assert!(db.meeting_series(&other).unwrap().is_none());
    assert!(db
        .assign_meeting_action(&next, &action.id, None, None)
        .is_err());
    assert!(db.complete_meeting_action(&next, &action.id, true).is_err());
    db.complete_meeting_action(&first, &action.id, true)
        .unwrap();
    db.assign_meeting_action(&first, &action.id, Some(" Åsa "), Some("2028-02-29"))
        .unwrap();
    assert!(db
        .assign_meeting_action(&first, &action.id, Some("invalid\nowner"), None)
        .is_err());
    assert!(db
        .assign_meeting_action(&first, &action.id, None, Some("2027-02-29"))
        .is_err());
    drop(db);
    let db = Storage::open(dir.path()).unwrap();
    let agenda = || db.action_page(Some(false), "", name.as_deref(), 0).unwrap();
    assert!(agenda().is_empty());
    assert_eq!(db.action_page(Some(true), "åS", None, 0).unwrap().len(), 1);
    db.complete_meeting_action(&first, &action.id, false)
        .unwrap();
    assert_eq!(agenda().len(), 1);
    let row = &agenda()[0];
    assert_eq!(row.record_id, first);
    assert_eq!(row.action.id, action.id);
    assert_eq!(row.action.source_quote, "No timestamp here.");
    assert_eq!(row.action.owner.as_deref(), Some("Åsa"));
    assert_eq!(row.action.due_date.as_deref(), Some("2028-02-29"));
    assert!(db.meeting_actions(&next).unwrap().is_empty());
    db.assign_meeting_action(&first, &action.id, None, None)
        .unwrap();
    assert!(agenda()[0].action.owner.is_none());
    assert!(agenda()[0].action.due_date.is_none());
    db.set_meeting_series(&first, None).unwrap();
    assert!(agenda().is_empty());
    db.set_meeting_series(&first, Some("Staff")).unwrap();
    db.delete(&first).unwrap();
    assert!(agenda().is_empty());
    assert_eq!(db.action_page(None, "", None, 0).unwrap().len(), 1);
}

#[test]
fn action_filters_and_due_dates_precede_the_page_limit() {
    let dir = tempfile::tempdir().unwrap();
    let db = Storage::open(dir.path()).unwrap();
    let id = meeting(&db, "first");
    for i in 0..100 {
        db.add_meeting_action(&id, &format!("Open {i}"), None, None, 1)
            .unwrap();
    }
    let dated = db
        .add_meeting_action(&id, "Due", Some("Sam".into()), Some("2030-01-15".into()), 1)
        .unwrap();
    let page = db.action_page(None, "", None, 0).unwrap();
    assert_eq!(page.len(), 100);
    assert_eq!(page[0].action.id, dated.id);
    let last = db.action_page(None, "", None, 100).unwrap();
    assert_eq!(last.len(), 1);
    assert!(!page.iter().any(|r| r.action.id == last[0].action.id));
    db.assign_meeting_action(&id, &last[0].action.id, Some("Taylor"), None)
        .unwrap();
    assert_eq!(
        db.action_page(None, "Taylor", None, 0).unwrap()[0]
            .action
            .id,
        last[0].action.id
    );
}
