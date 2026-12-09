//! Benchmark-only speaker-targeted TDT candidate. Not selectable in the app.
mod meeting_support;
use parakatt_core::diarization::{MODEL_FILE, MODEL_ID};
use parakeet_rs::{ExecutionConfig, MultitalkerTDT};
use std::{io::BufRead, path::Path, time::Instant};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let root = std::env::args().nth(1).ok_or("missing model root")?;
    let root = Path::new(&root);
    let threads: usize = std::env::args()
        .nth(2)
        .unwrap_or_else(|| "4".into())
        .parse()?;
    let start = Instant::now();
    let config = ExecutionConfig::default()
        .with_environment(ort::init().build()?)
        .with_intra_threads(threads);
    let mut model = MultitalkerTDT::from_pretrained(
        meeting_support::model_directory(root, "multitalker-parakeet-ultra", true)?,
        meeting_support::model_directory(root, MODEL_ID, false)?.join(MODEL_FILE),
        Some(config),
    )?;
    println!(
        "{}",
        serde_json::json!({"load_secs":start.elapsed().as_secs_f64(),"backend":"Cpu","cpu_threads":threads})
    );
    for line in std::io::stdin().lock().lines() {
        let path = line?;
        let samples = meeting_support::read_audio(&path)?;
        let start = Instant::now();
        let utterances = model.transcribe(&samples, 16000, 1)?;
        let segments = utterances
            .into_iter()
            .map(|utterance| {
                serde_json::json!({
                    "text":utterance.text,"start_secs":utterance.start,"end_secs":utterance.end,
                    "speaker":format!("Speaker {}", utterance.speaker_id + 1)
                })
            })
            .collect::<Vec<_>>();
        println!(
            "{}",
            serde_json::json!({"backend":"Cpu","path":path,"audio_secs":samples.len() as f64/16000.0,"inference_secs":start.elapsed().as_secs_f64(),"segments":segments})
        );
    }
    Ok(())
}
