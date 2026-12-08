//! Real local speaker attribution using the production final recognition model and
//! experimental Sortformer speaker separation. Independent synthetic meeting fixtures.
mod meeting_support;
use parakatt_core::{
    diarization::{attribute_words, LocalDiarizer},
    speech::SpeechBackend,
    stt::{parakeet::ParakeetProvider, SttProvider},
};
use std::{io::BufRead, path::Path, time::Instant};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let root = std::env::args().nth(1).ok_or("missing model root")?;
    let root = Path::new(&root);
    let threads = std::env::args()
        .nth(2)
        .unwrap_or_else(|| "4".into())
        .parse()?;
    let started = Instant::now();
    let mut diarizer = LocalDiarizer::load(root, threads)?;
    let model_id = "parakeet-tdt-0.6b-v3";
    let provider = ParakeetProvider::load_with_backend(
        &meeting_support::model_directory(root, model_id, false)?,
        model_id,
        SpeechBackend::Cpu,
        threads,
        false,
    )?;
    println!(
        "{}",
        serde_json::json!({"load_secs":started.elapsed().as_secs_f64(),"backend":"Cpu","cpu_threads":threads})
    );
    for line in std::io::stdin().lock().lines() {
        let path = line?;
        let samples = meeting_support::read_audio(&path)?;
        diarizer.reset();
        let start = Instant::now();
        let mut activity = Vec::new();
        let mut words = Vec::new();
        let mut offset = 0usize;
        let mut diarization_secs = 0.0;
        for (index, chunk) in samples.chunks(30 * 16000).enumerate() {
            // Reproduce the application overlap: only the new audio enters the speaker cache.
            let history = if index == 0 { 0 } else { 2 * 16000 };
            let window_start = offset.saturating_sub(history);
            let window_end = offset + chunk.len();
            let window = samples
                .get(window_start..window_end)
                .ok_or("invalid slice")?;
            let diar_started = Instant::now();
            let turns = diarizer.activity(chunk)?;
            diarization_secs += diar_started.elapsed().as_secs_f64();
            let result = provider.transcribe_import(window, 16000)?;
            let mut attributed = attribute_words(result.segments, &turns, history as f64 / 16000.0);
            for word in &mut attributed {
                word.start_secs += window_start as f64 / 16000.0;
                word.end_secs += window_start as f64 / 16000.0;
            }
            words.extend(attributed);
            for mut turn in turns {
                turn.start_secs += offset as f64 / 16000.0;
                turn.end_secs += offset as f64 / 16000.0;
                activity.push(turn);
            }
            offset = window_end;
        }
        println!(
            "{}",
            serde_json::json!({"backend":"Cpu","path":path,"audio_secs":samples.len() as f64/16000.0,"inference_secs":start.elapsed().as_secs_f64(),"diarization_secs":diarization_secs,"activity":activity,"segments":words})
        );
    }
    Ok(())
}
