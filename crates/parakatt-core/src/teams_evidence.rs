//! Read-only comparison of a chosen recording and an imported Teams transcript.
//! No roster, voice identity, network access or automatic propagation of names.
use crate::{speaker_review::SpeakerPassage, storage::Storage, CoreError};
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, uniffi::Record)]
pub struct TeamsSource {
    pub id: String,
    pub title: String,
    pub imported_at: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct TeamsMatch {
    pub index: u32,
    pub name: String,
    pub quote: String,
    pub teams_start: f64,
}

fn invalid(error: impl std::fmt::Display) -> CoreError {
    CoreError::IoError(format!("Teams comparison: {error}"))
}

impl Storage {
    pub fn teams_sources(&self) -> Result<Vec<TeamsSource>, CoreError> {
        let mut query = self
            .conn
            .prepare(
                "SELECT t.id, COALESCE(t.title,'Teams'), o.imported_at
             FROM transcript_origins o JOIN transcriptions t ON t.id=o.transcription_id
             WHERE o.provider='teams' ORDER BY o.imported_at DESC, t.id",
            )
            .map_err(invalid)?;
        let rows = query
            .query_map([], |r| {
                Ok(TeamsSource {
                    id: r.get(0)?,
                    title: r.get(1)?,
                    imported_at: r.get(2)?,
                })
            })
            .map_err(invalid)?;
        rows.collect::<Result<_, _>>().map_err(invalid)
    }

    pub fn teams_matches(
        &self,
        id: &str,
        revision: &str,
        teams_id: &str,
    ) -> Result<Vec<TeamsMatch>, CoreError> {
        let tx = self.conn.unchecked_transaction().map_err(invalid)?;
        let recording = self.get(id)?;
        let is_local = recording.source == "meeting"
            || (recording.source == "import"
                && !matches!(recording.audio_source.as_deref(), Some("slack" | "teams")));
        let teams:bool=self.conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM transcript_origins WHERE transcription_id=?1 AND provider='teams')",
            [teams_id],|r|r.get(0)).map_err(invalid)?;
        if !is_local || !teams || id == teams_id {
            return Err(invalid(
                "Choose a local meeting or video and an imported Teams transcript",
            ));
        }
        let review = self.review_snapshot(id)?.0;
        if review.revision != revision {
            return Err(invalid("The recording changed. Reopen speaker review."));
        }
        let evidence = self
            .reviewed_passages(teams_id, true)?
            .into_iter()
            .map(|(_, r)| r)
            .collect::<Vec<_>>();
        tx.commit().map_err(invalid)?;
        Ok(compare(&review.passages, &evidence))
    }
}

fn dialogue(text: &str) -> Option<String> {
    let words: Vec<_> = text
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    if words.len() < 4 || words.iter().map(|w| w.chars().count()).sum::<usize>() < 12 {
        return None;
    }
    Some(words.join(" ").to_lowercase())
}

fn interval(row: &SpeakerPassage) -> Option<(f64, f64)> {
    let (a, b) = (row.passage.start_secs?, row.passage.end_secs?);
    (a >= 0.0 && b > a && b.is_finite()).then_some((a, b))
}

/// Exclude both sides of any overlap, including nested or out-of-order cues.
fn overlapping(rows: &[SpeakerPassage]) -> HashSet<usize> {
    let mut times: Vec<_> = rows
        .iter()
        .enumerate()
        .filter_map(|(i, r)| {
            let (start, end) = interval(r)?;
            Some((i, start, end))
        })
        .collect();
    times.sort_by(|a, b| a.1.total_cmp(&b.1));
    let mut active = None;
    let mut conflicts = HashSet::new();
    for (i, start, end) in times {
        if let Some((previous, until)) = active {
            if start < until {
                conflicts.extend([i, previous]);
            }
            if end <= until {
                continue;
            }
        }
        active = Some((i, end));
    }
    conflicts
}

fn unique_dialogue(rows: &[SpeakerPassage]) -> HashMap<String, Option<usize>> {
    let mut unique = HashMap::new();
    for (index, row) in rows.iter().enumerate() {
        if let Some(key) = dialogue(&row.passage.text) {
            unique
                .entry(key)
                .and_modify(|slot| *slot = None)
                .or_insert(Some(index));
        }
    }
    unique
}

struct Anchor {
    start: f64,
    offset: f64,
    candidate: TeamsMatch,
    suggest: bool,
}

fn compare(local: &[SpeakerPassage], teams: &[SpeakerPassage]) -> Vec<TeamsMatch> {
    let left = overlapping(local);
    let right = overlapping(teams);
    let other = unique_dialogue(teams);
    let mut anchors: Vec<_> = unique_dialogue(local)
        .into_iter()
        .filter_map(|(words, index)| {
            let i = index?;
            let j = (*other.get(&words)?)?;
            let source = local.get(i)?;
            let target = teams.get(j)?;
            if left.contains(&i)
                || right.contains(&j)
                || source.original.as_deref() == Some("Overlapping speech")
                || target.uncertain
                || target.corrected
                || target.passage.speaker != target.original
            {
                return None;
            }
            let (start, end) = interval(source)?;
            let (teams_start, teams_end) = interval(target)?;
            if ((end - start) - (teams_end - teams_start)).abs() > 1.5 {
                return None;
            }
            Some(Anchor {
                start,
                offset: teams_start - start,
                suggest: source.uncertain,
                candidate: TeamsMatch {
                    index: u32::try_from(i).ok()?,
                    name: target.original.clone()?,
                    quote: target.passage.text.clone(),
                    teams_start,
                },
            })
        })
        .collect();
    anchors.sort_by(|a, b| a.start.total_cmp(&b.start));
    // Require two independent anchors and a consistent recording offset. A
    // contradictory offset or reversed cue order invalidates the comparison.
    let (Some(first), Some(last)) = (anchors.first(), anchors.last()) else {
        return Vec::new();
    };
    let (min, max) = anchors
        .iter()
        .fold((first.offset, first.offset), |(lo, hi), a| {
            (lo.min(a.offset), hi.max(a.offset))
        });
    if last.start - first.start < 5.0
        || max - min > 1.5
        || anchors
            .iter()
            .zip(anchors.iter().skip(1))
            .any(|(a, b)| a.candidate.teams_start >= b.candidate.teams_start)
    {
        return Vec::new();
    }
    anchors
        .into_iter()
        .filter(|a| a.suggest)
        .map(|a| a.candidate)
        .collect()
}
