use super::*;

pub(super) fn local_only_error() -> CoreError {
    CoreError::ConfigError(
        "Local-only processing is on. Turn it off before using a text provider.".into(),
    )
}

#[uniffi::export]
impl Engine {
    pub fn get_local_only(&self) -> Result<bool, CoreError> {
        Ok(
            crate::util::lock_named(&self.config, "config", CoreError::ConfigError)?
                .general
                .local_only,
        )
    }

    /// Keep provider settings and credentials, but forget the active destination.
    /// Disabling this preference never reconnects a previous provider.
    pub fn set_local_only(&self, enabled: bool) -> Result<(), CoreError> {
        let mut current = crate::util::lock_named(&self.config, "config", CoreError::ConfigError)?;
        if current.general.local_only == enabled {
            return Ok(());
        }
        let mut provider = crate::util::lock_named(&self.llm, "llm", CoreError::LlmError)?;
        let mut updated = current.clone();
        updated.general.local_only = enabled;
        updated.llm.active_provider = None;
        self.persist_config(&mut current, updated)?;
        if let Some(previous) = provider.take() {
            previous.invalidate();
        }
        Ok(())
    }
}

impl Engine {
    pub(super) fn require_provider_access(&self) -> Result<(), CoreError> {
        if self.get_local_only()? {
            Err(local_only_error())
        } else {
            Ok(())
        }
    }
}
