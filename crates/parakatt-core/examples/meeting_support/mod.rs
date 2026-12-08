//! Shared local WAV and provenance helpers for the meeting evaluation workers.
use parakatt_core::models::{self, ModelManifest};
use std::path::{Path, PathBuf};

pub fn read_audio(path: &str) -> Result<Vec<f32>, Box<dyn std::error::Error>> {
    let mut reader = hound::WavReader::open(path)?;
    let spec = reader.spec();
    if spec.channels != 1 || spec.sample_rate != 16000 {
        return Err("fixtures must be mono 16 kHz WAV".into());
    }
    Ok(match spec.sample_format {
        hound::SampleFormat::Float => reader.samples::<f32>().collect::<Result<Vec<_>, _>>()?,
        hound::SampleFormat::Int => reader
            .samples::<i32>()
            .map(|s| s.map(|v| v as f32 / 2_f32.powi(spec.bits_per_sample as i32 - 1)))
            .collect::<Result<Vec<_>, _>>()?,
    })
}

pub fn model_directory(
    root: &Path,
    id: &str,
    candidate: bool,
) -> Result<PathBuf, Box<dyn std::error::Error>> {
    let directory = if candidate {
        let candidates: Vec<ModelManifest> =
            serde_json::from_str(include_str!("../../model-candidates.json"))?;
        let manifest = candidates
            .iter()
            .find(|m| m.id == id)
            .ok_or("candidate not pinned")?;
        let legacy = root.join(id);
        let pinned = legacy.join(&manifest.revision);
        let directory = if pinned.is_dir() { pinned } else { legacy };
        models::verify_model(&directory, manifest)?;
        directory
    } else {
        let directory = models::model_path(root, id);
        models::verify_model(
            &directory,
            models::model_file_set(id).ok_or("model not pinned")?,
        )?;
        directory
    };
    Ok(directory)
}
