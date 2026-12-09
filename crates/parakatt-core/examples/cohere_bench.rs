//! Benchmark-only Cohere Nano worker. English audio only; not a production model.
use parakeet_rs::{CohereASR, ExecutionConfig, TimestampMode, TranscriptMode};
use std::{io::BufRead, path::Path, time::Instant};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let directory = std::env::args().nth(1).ok_or("missing model directory")?;
    if std::env::args().nth(2).as_deref() != Some("cpu") {
        return Err("Cohere screening supports CPU only".into());
    }
    let threads: usize = std::env::args()
        .nth(3)
        .unwrap_or_else(|| "4".into())
        .parse()?;
    let start = Instant::now();
    let config = ExecutionConfig::default()
        .with_environment(ort::init().build()?)
        .with_intra_threads(if threads == 0 { 4 } else { threads });
    let mut model = CohereASR::from_pretrained(Path::new(&directory), Some(config))?;
    println!(
        "{}",
        serde_json::json!({"load_secs":start.elapsed().as_secs_f64(),"backend":"Cpu","language":"en","cpu_threads":threads})
    );
    for line in std::io::stdin().lock().lines() {
        let path = line?;
        let mut reader = hound::WavReader::open(&path)?;
        let spec = reader.spec();
        if spec.channels != 1 || spec.sample_rate != 16000 {
            return Err("fixtures must be mono 16 kHz WAV".into());
        }
        let samples = match spec.sample_format {
            hound::SampleFormat::Float => reader.samples::<f32>().collect::<Result<Vec<_>, _>>()?,
            hound::SampleFormat::Int => reader
                .samples::<i32>()
                .map(|s| s.map(|v| v as f32 / 2_f32.powi(spec.bits_per_sample as i32 - 1)))
                .collect::<Result<Vec<_>, _>>()?,
        };
        let start = Instant::now();
        let result = model.transcribe(
            &samples,
            Some("en"),
            TranscriptMode::Verbatim,
            Some(TimestampMode::Words),
        )?;
        let inference_secs = start.elapsed().as_secs_f64();
        let segments = result
            .tokens
            .iter()
            .map(|token| {
                serde_json::json!({
                    "text":token.text,"start_secs":token.start,"end_secs":token.end,"speaker":null
                })
            })
            .collect::<Vec<_>>();
        println!(
            "{}",
            serde_json::json!({"backend":"Cpu","path":path,"text":result.text,"segments":segments,"inference_secs":inference_secs,"audio_secs":samples.len() as f64 / 16000.0})
        );
    }
    Ok(())
}
