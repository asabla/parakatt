//! Local, opt-in recognition bias. This is independent of text replacement.
use crate::CoreError;

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
#[serde(default)]
pub struct HotwordSettings {
    pub enabled: bool,
    pub phrases: Vec<String>,
    pub strength: f32,
}

impl Default for HotwordSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            phrases: Vec::new(),
            strength: 1.5,
        }
    }
}

impl HotwordSettings {
    /// Conservative limits derived from upstream's calibration guidance:
    /// boosts above 2 can replace ordinary words with unrelated hotwords.
    pub fn validated(mut self) -> Result<Self, CoreError> {
        if !(0.5..=2.0).contains(&self.strength) {
            return Err(CoreError::ConfigError(
                "Hotword strength must be between 0.5 and 2.0".into(),
            ));
        }
        if self.phrases.len() > 64 {
            return Err(CoreError::ConfigError("Use at most 64 hotwords".into()));
        }
        let mut unique = std::collections::HashSet::new();
        for phrase in &mut self.phrases {
            if phrase.chars().any(char::is_control) {
                return Err(CoreError::ConfigError(
                    "Hotwords cannot contain control characters".into(),
                ));
            }
            *phrase = phrase.split_whitespace().collect::<Vec<_>>().join(" ");
            if phrase.is_empty() || phrase.chars().count() > 80 {
                return Err(CoreError::ConfigError(
                    "Hotwords must contain 1–80 characters".into(),
                ));
            }
            if !unique.insert(phrase.to_lowercase()) {
                return Err(CoreError::ConfigError(
                    "Remove duplicate hotwords (case insensitive)".into(),
                ));
            }
        }
        if self.enabled && self.phrases.is_empty() {
            return Err(CoreError::ConfigError(
                "Add a hotword before enabling recognition bias".into(),
            ));
        }
        Ok(self)
    }

    pub(crate) fn effective_phrases(&self) -> Vec<&str> {
        if self.enabled {
            self.phrases.iter().map(String::as_str).collect()
        } else {
            Vec::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validation_and_defaults() {
        assert!(HotwordSettings::default().effective_phrases().is_empty());
        let settings = HotwordSettings {
            enabled: true,
            phrases: vec!["  Åsa  Lind ".into()],
            strength: 1.5,
        }
        .validated()
        .unwrap();
        assert_eq!(settings.effective_phrases(), vec!["Åsa Lind"]);
        for strength in [f32::NAN, f32::INFINITY, 0.0, 2.01] {
            assert!(HotwordSettings {
                strength,
                ..settings.clone()
            }
            .validated()
            .is_err());
        }
        for phrases in [
            vec![],
            vec![" ".into()],
            vec!["Åsa".into(), "åsa".into()],
            vec!["x\ny".into()],
            vec!["x".repeat(81)],
            vec!["x".into(); 65],
        ] {
            assert!(HotwordSettings {
                phrases,
                ..settings.clone()
            }
            .validated()
            .is_err());
        }
        assert!(HotwordSettings {
            enabled: false,
            ..settings
        }
        .effective_phrases()
        .is_empty());
    }
}
