use super::*;
use crate::transcript_import::{
    TranscriptImportRequest, TranscriptImportResult, TranscriptOrigin, TranscriptUtterance,
};

#[uniffi::export]
impl Engine {
    /// Validate and inspect a transcript without writing history or loading a model.
    pub fn preview_transcript(
        &self,
        request: TranscriptImportRequest,
    ) -> Result<Vec<TranscriptUtterance>, CoreError> {
        crate::transcript_import::parse_transcript(&request)
    }

    pub fn add_meeting_action(
        &self,
        id: String,
        text: String,
        owner: Option<String>,
        due_date: Option<String>,
        source_utterance: u32,
    ) -> Result<crate::meeting_actions::MeetingAction, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?.add_meeting_action(
            &id,
            &text,
            owner,
            due_date,
            source_utterance,
        )
    }
    pub fn get_meeting_actions(
        &self,
        id: String,
    ) -> Result<Vec<crate::meeting_actions::MeetingAction>, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?.meeting_actions(&id)
    }
    pub fn complete_meeting_action(
        &self,
        id: String,
        action_id: String,
        completed: bool,
    ) -> Result<(), CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .complete_meeting_action(&id, &action_id, completed)
    }
    pub fn list_meeting_actions(
        &self,
        completed: Option<bool>,
        owner: String,
        series: Option<String>,
        offset: u32,
    ) -> Result<Vec<crate::meeting_actions::ActionRow>, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?.action_page(
            completed,
            &owner,
            series.as_deref(),
            offset,
        )
    }

    pub fn assign_meeting_action(
        &self,
        id: String,
        action_id: String,
        owner: Option<String>,
        due_date: Option<String>,
    ) -> Result<(), CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .assign_meeting_action(&id, &action_id, owner.as_deref(), due_date.as_deref())
    }

    pub fn get_meeting_series(&self, id: String) -> Result<Option<String>, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?.meeting_series(&id)
    }

    pub fn set_meeting_series(&self, id: String, series: Option<String>) -> Result<(), CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .set_meeting_series(&id, series.as_deref())
    }

    pub fn import_transcript(
        &self,
        request: TranscriptImportRequest,
    ) -> Result<TranscriptImportResult, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .import_transcript(&request)
    }
    pub fn get_transcript_origin(&self, id: String) -> Result<TranscriptOrigin, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .transcript_origin(&id)
    }
    pub fn get_imported_utterances(
        &self,
        id: String,
    ) -> Result<Vec<TranscriptUtterance>, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .imported_utterances(&id)
    }
    pub fn get_transcript_speaker_labels(
        &self,
        id: String,
    ) -> Result<Vec<crate::transcript_import::SpeakerLabel>, CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?.speaker_labels(&id)
    }

    pub fn set_transcript_speaker_alias(
        &self,
        id: String,
        original: String,
        display: String,
    ) -> Result<(), CoreError> {
        crate::util::lock_named(&self.storage, "storage", CoreError::IoError)?
            .set_speaker_alias(&id, &original, &display)
    }
}
