//! Benchmark-only multilingual Unified ASR worker. Shared weights, independent
//! per-recording decoder state. Buffered recomputation is not cache-aware streaming.
use parakeet_rs::{
    ExecutionConfig, ParakeetUnified, ParakeetUnifiedHandle, TimestampMode, Transcriber,
};
use std::{io::BufRead, path::Path, time::Instant};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let directory = std::env::args().nth(1).ok_or("missing model directory")?;
    if std::env::args().nth(2).as_deref() != Some("cpu") {
        return Err("Unified screening currently supports CPU only".into());
    }
    let threads: usize = std::env::args()
        .nth(3)
        .unwrap_or_else(|| "4".into())
        .parse()?;
    let mode = std::env::args().nth(4).ok_or("missing decode mode")?;
    if !matches!(mode.as_str(), "offline" | "streaming") {
        return Err("invalid decode mode".into());
    }
    let language_prompt = std::env::args().nth(5).ok_or("missing language prompt")?;
    if !matches!(language_prompt.as_str(), "fixture" | "auto") {
        return Err("invalid language prompt".into());
    }
    let started = Instant::now();
    let config = ExecutionConfig::default()
        .with_environment(ort::init().build()?)
        .with_intra_threads(if threads == 0 { 4 } else { threads });
    let handle = ParakeetUnifiedHandle::from_pretrained(Path::new(&directory), Some(config))?;
    let initial = ParakeetUnified::from_shared(&handle)?;
    let streaming = initial.streaming_config();
    drop(initial);
    println!(
        "{}",
        serde_json::json!({
            "load_secs": started.elapsed().as_secs_f64(), "backend": "Cpu",
            "decode_mode": mode, "language_prompt": language_prompt, "cpu_threads": threads, "left_context_secs": streaming.left_context_secs,
            "chunk_secs": streaming.chunk_secs, "right_context_secs": streaming.right_context_secs,
            "algorithmic_lookahead_secs": streaming.chunk_secs + streaming.right_context_secs
        })
    );
    for line in std::io::stdin().lock().lines() {
        let request: serde_json::Value = serde_json::from_str(&line?)?;
        let path = request["path"].as_str().ok_or("missing fixture path")?;
        let language = match request["language"].as_str() {
            Some("en_us") => "en",
            Some("sv_se") => "sv",
            _ => return Err("expected a supported explicit fixture language".into()),
        };
        let mut reader = hound::WavReader::open(path)?;
        let spec = reader.spec();
        if spec.channels != 1 || spec.sample_rate != 16000 {
            return Err("fixtures must be mono 16 kHz WAV".into());
        }
        let audio = match spec.sample_format {
            hound::SampleFormat::Float => reader.samples::<f32>().collect::<Result<Vec<_>, _>>()?,
            hound::SampleFormat::Int => reader
                .samples::<i32>()
                .map(|s| s.map(|v| v as f32 / 2_f32.powi(spec.bits_per_sample as i32 - 1)))
                .collect::<Result<Vec<_>, _>>()?,
        };
        let start = Instant::now();
        let mut model = ParakeetUnified::from_shared(&handle)?;
        let prompt = if language_prompt == "auto" {
            "auto"
        } else {
            language
        };
        model.set_target_lang(prompt)?;
        let session_secs = start.elapsed().as_secs_f64();
        let (mut first_compute, mut first_audio) = (None, None);
        let mut chunk_times = Vec::new();
        let mut flush_secs = None;
        let result = if mode == "streaming" {
            let size = streaming.chunk_samples();
            for (index, chunk) in audio.chunks(size).enumerate() {
                let feed = Instant::now();
                model.transcribe_chunk(chunk)?;
                chunk_times.push(feed.elapsed().as_secs_f64());
                if first_compute.is_none() && !model.get_transcript().trim().is_empty() {
                    first_compute = Some(start.elapsed().as_secs_f64());
                    first_audio = Some(((index + 1) * size).min(audio.len()) as f64 / 16000.0);
                }
            }
            let flush = Instant::now();
            model.flush()?;
            flush_secs = Some(flush.elapsed().as_secs_f64());
            if first_compute.is_none() && !model.get_transcript().trim().is_empty() {
                first_compute = Some(start.elapsed().as_secs_f64());
                first_audio = Some(audio.len() as f64 / 16000.0);
            }
            model.get_timed_transcript(TimestampMode::Sentences)
        } else {
            model.transcribe_samples(audio.clone(), 16000, 1, Some(TimestampMode::Sentences))?
        };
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
            serde_json::json!({
                "backend":"Cpu","path":path,"text":result.text,"segments":segments,
                "inference_secs":start.elapsed().as_secs_f64(),"audio_secs":audio.len() as f64/16000.0,
                "language":language,"language_prompt":prompt,"session_create_secs":session_secs,"decode_mode":mode,
                "first_preview_compute_secs":first_compute,"first_preview_audio_secs":first_audio,
                "chunk_inference_secs":chunk_times,"flush_secs":flush_secs
            })
        );
    }
    Ok(())
}
