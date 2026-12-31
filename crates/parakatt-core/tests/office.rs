use parakatt_core::{
    meeting_actions::ActionWindow,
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

#[test]
fn daily_windows_follow_local_calendar_dates_and_keep_action_evidence() {
    let dir = tempfile::tempdir().unwrap();
    let db = Storage::open(dir.path()).unwrap();
    let id = meeting(&db, "weekly");
    let other = meeting(&db, "private");
    db.set_meeting_series(&id, Some("Staff")).unwrap();
    let today = chrono::NaiveDate::from_ymd_opt(2028, 2, 29).unwrap();
    let load = |window| {
        db.daily_action_page(today, window, " åS ", Some("Staff"), 0)
            .unwrap()
    };
    assert!(load(ActionWindow::Daily).rows.is_empty());
    for (text, due) in [
        ("Old", Some("2028-02-28")),
        ("Today", Some("2028-02-29")),
        ("Tomorrow", Some("2028-03-01")),
        ("Last day", Some("2028-03-07")),
        ("Later", Some("2028-03-08")),
        ("Undated", None),
    ] {
        db.add_meeting_action(&id, text, Some("Åsa".into()), due.map(String::from), 0)
            .unwrap();
    }
    for (record, owner) in [(&id, "Other"), (&other, "Åsa")] {
        db.add_meeting_action(
            record,
            "Not in filter",
            Some(owner.into()),
            Some("2028-02-29".into()),
            1,
        )
        .unwrap();
    }
    let daily = load(ActionWindow::Daily);
    assert_eq!(daily.today, "2028-02-29");
    assert_eq!((daily.overdue, daily.due_today, daily.upcoming), (1, 1, 2));
    assert_eq!(
        daily
            .rows
            .iter()
            .map(|r| r.action.text.as_str())
            .collect::<Vec<_>>(),
        ["Old", "Today", "Tomorrow", "Last day"]
    );
    assert!(!daily.has_more);
    assert_eq!(load(ActionWindow::Upcoming).rows.len(), 2);
    assert_eq!(load(ActionWindow::Overdue).rows[0].action.text, "Old");
    let row = &load(ActionWindow::Today).rows[0];
    assert_eq!(row.action.source_quote, "No timestamp here.");
    db.complete_meeting_action(&id, &row.action.id, true)
        .unwrap();
    let empty = load(ActionWindow::Today);
    assert!(empty.rows.is_empty());
    assert_eq!((empty.overdue, empty.due_today, empty.upcoming), (1, 0, 2));
    db.complete_meeting_action(&id, &row.action.id, false)
        .unwrap();
    db.assign_meeting_action(&id, &row.action.id, Some("Åsa"), Some("2028-03-02"))
        .unwrap();
    assert_eq!(
        load(ActionWindow::Upcoming).rows[1].action.id,
        row.action.id
    );
    db.delete(&id).unwrap();
    assert!(load(ActionWindow::Daily).rows.is_empty());
}

#[test]
fn daily_counts_and_filtering_cover_the_entire_result_before_paging() {
    let dir = tempfile::tempdir().unwrap();
    let db = Storage::open(dir.path()).unwrap();
    let id = meeting(&db, "first");
    let today = chrono::NaiveDate::from_ymd_opt(2027, 12, 31).unwrap();
    for i in 0..100 {
        db.add_meeting_action(
            &id,
            &format!("Late {i}"),
            None,
            Some("2027-12-30".into()),
            0,
        )
        .unwrap();
    }
    let due = db
        .add_meeting_action(&id, "Next year", None, Some("2028-01-07".into()), 1)
        .unwrap();
    let load = |window, offset| {
        db.daily_action_page(today, window, "", None, offset)
            .unwrap()
    };
    let first = load(ActionWindow::Daily, 0);
    assert_eq!(first.rows.len(), 100);
    assert!(first.has_more);
    assert_eq!(
        (first.overdue, first.due_today, first.upcoming),
        (100, 0, 1)
    );
    assert!(!load(ActionWindow::Overdue, 0).has_more);
    let next = load(ActionWindow::Daily, 100);
    assert_eq!(next.rows.len(), 1);
    assert_eq!(next.rows[0].action.id, due.id);
    assert_eq!(next.overdue, 100);
    assert!(!next.has_more);
    assert_eq!(load(ActionWindow::Upcoming, 0).rows[0].action.id, due.id);
    let past = load(ActionWindow::Daily, 200);
    assert!(past.rows.is_empty());
    assert_eq!(past.upcoming, 1);
}

#[test]
fn only_confirmed_entries_are_exported_and_backed_up_with_their_sources() {
    use parakatt_core::minutes::{MinuteKind, MinutesTemplate};
    let dir = tempfile::tempdir().unwrap();
    let mut db = Storage::open(dir.path()).unwrap();
    let first = meeting(&db, "first");
    let other = meeting(&db, "other");
    let quote = "No timestamp here.";
    for (text, index, source) in [
        ("Wrong quote", 0, "wrong"),
        ("", 0, quote),
        ("Missing", 9, quote),
    ] {
        assert!(db
            .confirm_minute(&first, MinuteKind::Note, text, index, source)
            .is_err());
    }
    assert!(db.minute_entries(&first).unwrap().is_empty());
    db.confirm_minute(&first, MinuteKind::Decision, "Choose A", 0, quote)
        .unwrap();
    db.confirm_minute(&first, MinuteKind::Note, "<tag> [x](url)", 0, quote)
        .unwrap();
    db.confirm_minute(&first, MinuteKind::Action, "Review", 0, quote)
        .unwrap();
    db.set_speaker_alias(&first, "U123", "Taylor").unwrap();
    db.edit_transcription(&first, "Edited notes here").unwrap();
    let backup = dir.path().join("backup.db");
    db.export_to(&backup).unwrap();
    db.delete(&first).unwrap();
    db.import_from(&backup, dir.path()).unwrap();
    let entries = db.minute_entries(&first).unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].source_quote, quote);
    let actions = db.meeting_actions(&first).unwrap();
    assert_eq!(actions.len(), 1);
    assert!(actions[0].owner.is_none() && actions[0].due_date.is_none());
    let brief = db.render_minutes(&first, MinutesTemplate::Brief).unwrap();
    assert!(brief.contains("## Decisions") && brief.contains("Choose A"));
    assert!(brief.contains("## Notes") && brief.contains("&lt;tag&gt;"));
    assert!(brief.contains("Source utterance 0: No timestamp here."));
    assert!(
        !brief.contains("[x](url)")
            && !brief.contains("Edited notes here")
            && !brief.contains("## Source transcript")
    );
    let full = db.render_minutes(&first, MinutesTemplate::Full).unwrap();
    assert!(full.contains("Edited notes here") && full.contains("Taylor: No timestamp here."));
    assert!(!full.contains("0.000s"));
    assert!(db.remove_minute(&other, &entries[0].id).is_err());
    db.remove_minute(&first, &entries[0].id).unwrap();
    assert!(!db
        .render_minutes(&first, MinutesTemplate::Full)
        .unwrap()
        .contains("Choose A"));
    assert!(!db
        .render_minutes(&other, MinutesTemplate::Agenda)
        .unwrap()
        .contains("Review"));
    for id in [&first, &other] {
        db.set_meeting_series(id, Some("Staff")).unwrap();
    }
    let agenda = db.render_minutes(&other, MinutesTemplate::Agenda).unwrap();
    assert_eq!(agenda.matches("Review").count(), 1);
    assert!(agenda.replace("\\-", "-").contains(&first));
    assert!(!agenda.contains("## Notes"));
    db.complete_meeting_action(&first, &actions[0].id, true)
        .unwrap();
    assert!(!db
        .render_minutes(&other, MinutesTemplate::Agenda)
        .unwrap()
        .contains("Review"));
}
