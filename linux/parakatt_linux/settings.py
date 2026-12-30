"""Settings pages for the Linux desktop; values persist through the shared engine."""

import os
from pathlib import Path

from PySide6.QtCore import Qt
from PySide6.QtGui import QPixmap
from PySide6.QtWidgets import (
    QAbstractItemView,
    QApplication,
    QComboBox,
    QDialog,
    QDialogButtonBox,
    QDoubleSpinBox,
    QFormLayout,
    QFrame,
    QGridLayout,
    QHBoxLayout,
    QHeaderView,
    QLabel,
    QLineEdit,
    QMessageBox,
    QPlainTextEdit,
    QScrollArea,
    QSpinBox,
    QStackedWidget,
    QTableWidget,
    QTableWidgetItem,
    QTabWidget,
    QVBoxLayout,
    QWidget,
)

from .appearance import label as ui_label
from .backend import audio_sources
from .chatgpt import BASIC_MODES, BUILTIN_MODES, cleanup_description, cleanup_title
from .chatgpt_settings import ChatGptSettings
from .desktop_widgets import Switch, ask, button, empty_state, icon
from .editors import ModeEditor, RuleEditor
from .providers import provider_destination


def group_box():
    box = QFrame()
    box.setObjectName("settingsGroup")
    layout = QVBoxLayout(box)
    layout.setContentsMargins(16, 14, 16, 14)
    layout.setSpacing(12)
    return box, layout


def scroll_page(widget: QWidget) -> QScrollArea:
    scroll = QScrollArea()
    scroll.setWidgetResizable(True)
    scroll.setWidget(widget)
    return scroll


def behavior_row(layout, title, description, control, symbol="check", color="#0a84ff"):
    row = QHBoxLayout()
    image = QLabel()
    image.setPixmap(icon(symbol, color, 27).pixmap(27, 27))
    row.addWidget(image)
    text = QVBoxLayout()
    text.setSpacing(3)
    text.addWidget(ui_label(title, "section"))
    helper = ui_label(description)
    helper.setWordWrap(True)
    text.addWidget(helper)
    row.addLayout(text, 1)
    row.addSpacing(12)
    row.addWidget(control)
    layout.addLayout(row)


def stat_cards(stats, keys):
    widget = QWidget()
    grid = QGridLayout(widget)
    grid.setContentsMargins(0, 0, 0, 0)
    grid.setSpacing(10)
    for index, key in enumerate(keys):
        card, content = group_box()
        value = ui_label(stats.get(key, "—"), "stat")
        value.setWordWrap(True)
        value.setAlignment(Qt.AlignmentFlag.AlignCenter)
        content.addWidget(value)
        title = ui_label(key)
        title.setAlignment(Qt.AlignmentFlag.AlignCenter)
        content.addWidget(title)
        grid.addWidget(card, index // 3, index % 3)
    return widget


class Settings(QDialog):
    def __init__(self, backend, parent, chatgpt_service=None):
        super().__init__(parent)
        self.backend, self.core = backend, backend.engine
        self.setWindowTitle("Parakatt Settings")
        self.resize(820, 680)
        self.setMinimumSize(730, 500)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(12, 12, 12, 12)
        self.tabs = tabs = QTabWidget()
        tabs.setObjectName("settingsTabs")
        layout.addWidget(tabs)
        stats = dict(self.core.get_statistics())
        dashboard = QWidget()
        content = QVBoxLayout(dashboard)
        content.setContentsMargins(22, 24, 22, 24)
        content.setSpacing(20)
        brand = QHBoxLayout()
        logo = QLabel()
        logo.setPixmap(
            QPixmap(str(Path(__file__).parent / "assets" / "appicon.png")).scaled(
                60,
                60,
                Qt.AspectRatioMode.KeepAspectRatio,
                Qt.TransformationMode.SmoothTransformation,
            )
        )
        brand.addWidget(logo)
        name = QVBoxLayout()
        name.addWidget(ui_label("Parakatt", "heading"))
        name.addWidget(ui_label("Linux desktop · Shared Parakatt engine"))
        brand.addLayout(name, 1)
        content.addLayout(brand)
        content.addWidget(ui_label("●  STATUS", "eyebrow"))
        card, items = group_box()
        settings = self.core.get_llm_settings()
        for title, value in [
            ("Speech Model", "parakeet-tdt-0.6b-v3"),
            ("Processing Mode", self.core.get_active_mode().capitalize()),
            ("LLM Provider", settings.provider or "None"),
        ]:
            row = QHBoxLayout()
            row.addWidget(QLabel(title))
            row.addStretch()
            row.addWidget(ui_label(value))
            items.addLayout(row)
        content.addWidget(card)
        content.addWidget(ui_label("▥  ACTIVITY", "eyebrow"))
        content.addWidget(
            stat_cards(stats, ["Total transcriptions", "Total duration", "Total words"])
        )
        content.addWidget(ui_label("DESKTOP ACCESS", "eyebrow"))
        card, items = group_box()
        helper = ui_label(
            "Microphone and output audio use your desktop audio service. Device availability is shown in General. Set a global shortcut in GNOME Settings."
        )
        helper.setWordWrap(True)
        items.addWidget(helper)
        items.addWidget(
            ui_label("Wayland: open History to copy recordings made in the background.")
        )
        content.addWidget(card)
        content.addStretch()
        tabs.addTab(scroll_page(dashboard), "Dashboard")

        general = QWidget()
        content = QVBoxLayout(general)
        content.setContentsMargins(18, 22, 18, 22)
        content.setSpacing(18)
        content.addWidget(ui_label("⌨  SHORTCUT", "eyebrow"))
        card, items = group_box()
        keys = ui_label("Ctrl + Space", "section")
        items.addWidget(keys)
        items.addWidget(ui_label("Toggle · Tap to start and stop while Parakatt is focused."))
        shortcut = ui_label(
            "For a global shortcut, add parakatt-desktop --toggle in GNOME Settings → Keyboard → Custom Shortcuts. Hold-to-talk is not available yet."
        )
        shortcut.setWordWrap(True)
        items.addWidget(shortcut)
        content.addWidget(card)
        content.addWidget(ui_label("Text cleanup", "section"))
        card, items = group_box()
        self.cleanup = QComboBox()
        self.populate_cleanup(self.cleanup)
        items.addWidget(self.cleanup)
        self.cleanup_hint = ui_label(cleanup_description(self.cleanup.currentData()))
        self.cleanup_hint.setWordWrap(True)
        items.addWidget(self.cleanup_hint)
        helper = ui_label(
            "When AI processing is enabled, up to 120 preceding words from the same recording and speaker provide context automatically. Remote providers receive this text. Changes apply to the next recording; failed processing keeps your original text."
        )
        helper.setWordWrap(True)
        items.addWidget(helper)
        content.addWidget(card)
        content.addWidget(ui_label("BEHAVIOR", "eyebrow"))
        card, items = group_box()
        self.copy = Switch("Copy completed dictation")
        self.copy.setChecked(backend.preferences.get("copy", True))
        behavior_row(
            items,
            "Copy completed dictation",
            "Copy text after recording. On Wayland, Parakatt needs keyboard focus to copy.",
            self.copy,
            "copy",
        )
        self.paste = Switch("Auto-paste transcription")
        self.paste.setChecked(self.core.get_auto_paste())
        supports_paste = os.environ.get(
            "XDG_SESSION_TYPE"
        ) == "x11" and not QApplication.platformName().startswith("wayland")
        self.paste.setEnabled(supports_paste and self.copy.isChecked())
        self.copy.toggled.connect(lambda checked: self.paste.setEnabled(supports_paste and checked))
        behavior_row(
            items,
            "Auto-paste transcription",
            "Requires copying, X11 and xdotool. On Wayland, copy from History and paste with Ctrl+V.",
            self.paste,
            "copy",
        )
        self.overlay = Switch("Show recording overlay")
        self.overlay.setChecked(self.core.get_show_overlay())
        behavior_row(
            items,
            "Show recording overlay",
            "Display compact recording controls. On Wayland, dictation shortcuts leave the active app in focus.",
            self.overlay,
            "sidebar",
            "#30d158",
        )
        self.recovery = Switch("Temporary audio for recovery")
        self.recovery.setChecked(self.core.get_recovery_audio())
        behavior_row(
            items,
            "Temporary audio for recovery",
            "Retain recovery audio for up to 24 hours. Turning this off clears stored audio when saved.",
            self.recovery,
            "wave",
        )
        self.debug = Switch("Debug mode")
        self.debug.setChecked(self.core.get_debug_mode())
        behavior_row(
            items,
            "Debug mode",
            "Enable diagnostic logging without transcript contents",
            self.debug,
            "document",
            "#ff9f32",
        )
        self.labels = Switch("Microphone and system audio labels")
        self.labels.setChecked(self.core.get_speaker_labels_enabled())
        behavior_row(
            items,
            "Microphone and system audio labels",
            "Label microphone speech as Me and use one system-audio speaker label unless separation is enabled.",
            self.labels,
            "people",
            "#dc45f5",
        )
        self.diarization = Switch("Local speaker separation")
        self.diarization.setChecked(self.core.get_diarization_enabled())
        self.diarization.toggled.connect(
            lambda enabled: self.labels.setChecked(True) if enabled else None
        )
        self.labels.toggled.connect(
            lambda enabled: self.diarization.setChecked(False) if not enabled else None
        )
        behavior_row(
            items,
            "Local speaker separation (experimental)",
            "Install Nemotron 3 Diarization in Models. Separate system speakers without guessing names; overlapping and uncertain speech remains unattributed. If unavailable, system audio is retained.",
            self.diarization,
            "people",
            "#dc45f5",
        )
        content.addWidget(card)
        content.addWidget(ui_label("AUDIO & HISTORY", "eyebrow"))
        card, items = group_box()
        form = QFormLayout()
        self.microphone, self.system_audio = QComboBox(), QComboBox()
        self.microphone.addItem("System default microphone", "")
        self.system_audio.addItem("Monitor of default output", "")
        try:
            for name, description in audio_sources():
                self.microphone.addItem(description, name)
                self.system_audio.addItem(description, name)
        except Exception as error:
            notice = ui_label("Audio devices will appear when the audio service is available.")
            notice.setToolTip(str(error))
            notice.setWordWrap(True)
            items.addWidget(notice)
        for widget, key in [(self.microphone, "microphone"), (self.system_audio, "system_audio")]:
            saved = backend.preferences.get(key, "")
            if saved and widget.findData(saved) < 0:
                widget.addItem(saved + " (unavailable)", saved)
            widget.setCurrentIndex(max(0, widget.findData(saved)))
        form.addRow("Microphone", self.microphone)
        form.addRow("Meeting system audio", self.system_audio)
        self.chunk = QSpinBox()
        self.chunk.setRange(10, 30)
        self.chunk.setValue(self.core.get_chunk_duration())
        self.chunk.setSuffix(" seconds")
        form.addRow("Audio batch", self.chunk)
        self.retention = QSpinBox()
        self.retention.setRange(0, 36500)
        self.retention.setSpecialValueText("Keep all")
        self.retention.setValue(self.core.get_retention_days())
        form.addRow("Transcript retention in days", self.retention)
        self.note_retention = QSpinBox()
        self.note_retention.setRange(0, 36500)
        self.note_retention.setSpecialValueText("Keep all")
        self.note_retention.setValue(self.core.get_note_retention_days())
        form.addRow("Notes and decisions in days", self.note_retention)
        info = ui_label(
            "Save, then preview cleanup in Tools. Deleting a transcript removes every attached note, decision and action. Manage link imports separately."
        )
        info.setWordWrap(True)
        form.addRow(info)
        items.addLayout(form)
        content.addWidget(card)
        content.addWidget(ui_label("CUSTOM MODES", "eyebrow"))
        self.modes = QTableWidget(0, 4)
        self.modes.setHorizontalHeaderLabels(["Name", "LLM provider", "Instructions", "Dictionary"])
        self.original_modes = {mode.name: mode for mode in self.core.list_modes()}
        for mode in self.original_modes.values():
            self.add_mode(mode)
        self.modes.setMinimumHeight(180)
        self.modes.verticalHeader().hide()
        self.modes.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.modes.setSelectionMode(QAbstractItemView.SelectionMode.SingleSelection)
        self.modes.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.modes.horizontalHeader().setSectionResizeMode(2, QHeaderView.ResizeMode.Stretch)
        self.modes.setColumnWidth(0, 125)
        self.modes.setColumnWidth(1, 120)
        self.modes.setColumnWidth(3, 85)
        self.modes.cellDoubleClicked.connect(lambda row, column: self.edit_mode(row))
        content.addWidget(self.modes)
        row = QHBoxLayout()
        button("+ New mode", lambda: self.edit_mode(), row)
        button("Edit…", lambda: self.edit_mode(self.modes.currentRow()), row)
        button("Remove custom mode", self.remove_mode, row)
        row.addStretch()
        content.addLayout(row)
        tabs.addTab(scroll_page(general), "General")

        speech = QWidget()
        content = QVBoxLayout(speech)
        content.setContentsMargins(22, 24, 22, 24)
        content.setSpacing(18)
        content.addWidget(ui_label("Speech models", "heading"))
        content.addWidget(ui_label("Local recognition and optional streaming previews."))
        card, items = group_box()
        row = QHBoxLayout()
        row.addWidget(ui_label("parakeet-tdt-0.6b-v3", "section"), 1)
        button("Manage downloads…", lambda: parent.open_panel("models", self), row)
        items.addLayout(row)
        self.model_availability = ui_label("")
        items.addWidget(self.model_availability)
        content.addWidget(card)
        card, items = group_box()
        items.addWidget(ui_label("CPU performance", "section"))
        form = QFormLayout()
        selected = self.core.get_speech_settings()
        self.threads = QSpinBox()
        self.threads.setRange(0, 64)
        self.threads.setValue(selected.cpu_threads)
        self.threads.setSpecialValueText("Automatic")
        form.addRow("CPU threads", self.threads)
        items.addLayout(form)
        helper = ui_label(
            "Automatic lets the speech engine choose its thread count. Linux recognition runs on the CPU."
        )
        helper.setWordWrap(True)
        items.addWidget(helper)
        content.addWidget(card)
        card, items = group_box()
        items.addWidget(ui_label("Streaming preview", "section"))
        form = QFormLayout()
        self.language = QComboBox()
        self.language.addItems(["Automatic", "English", "Swedish"])
        self.language.setCurrentIndex(
            [
                backend.api.SpeechLanguage.AUTOMATIC,
                backend.api.SpeechLanguage.ENGLISH,
                backend.api.SpeechLanguage.SWEDISH,
            ].index(selected.language)
        )
        self.preview = QComboBox()
        self.preview.addItem("Disabled", None)
        if selected.preview_model:
            self.preview.addItem(selected.preview_model, selected.preview_model)
            self.preview.setCurrentIndex(1)
        self.update_model_catalog("models", parent.model_catalog)
        parent.events.message.connect(self.update_model_catalog)
        self.catalog_attached = True
        self.catalog_events = parent.events
        self.finished.connect(self.detach_catalog)
        form.addRow("Preview model", self.preview)
        form.addRow("Preview language", self.language)
        items.addLayout(form)
        helper = ui_label(
            "A preview model provides tentative text while recording. Final transcription still uses the main speech model."
        )
        helper.setWordWrap(True)
        items.addWidget(helper)
        content.addWidget(card)
        content.addStretch()
        tabs.addTab(speech, "Models")

        llm = QWidget()
        content = QVBoxLayout(llm)
        content.setContentsMargins(22, 24, 22, 24)
        content.setSpacing(18)
        content.addWidget(ui_label("Text processing", "heading"))
        notice = ui_label(
            "Configure the provider used by processing modes. Saving settings does not send transcript text."
        )
        notice.setWordWrap(True)
        content.addWidget(notice)
        card, items = group_box()
        form = QFormLayout()
        self.local_only = Switch("Local-only text processing")
        self.local_only.setChecked(self.core.get_local_only())
        behavior_row(
            items,
            "Local-only text processing",
            "Save to disconnect all text providers, including custom servers. To reconnect, turn this off and choose a provider.",
            self.local_only,
        )
        settings = self.core.get_llm_settings()
        self.provider = QComboBox()
        for value, title in (
            ("none", "None"),
            ("ollama", "Ollama"),
            ("lmstudio", "LM Studio"),
            ("chatgpt", "ChatGPT plan"),
            ("openai", "OpenAI API"),
            ("anthropic", "Anthropic"),
        ):
            self.provider.addItem(title, value)
        self.provider.setCurrentIndex(max(0, self.provider.findData(settings.provider or "none")))
        self.url, self.model, self.key = (
            QLineEdit(settings.base_url),
            QLineEdit(settings.model),
            QLineEdit(),
        )
        self.key.setEchoMode(QLineEdit.EchoMode.Password)
        self.key.setPlaceholderText("Leave blank to keep the stored key")
        self.url_label, self.model_label, self.key_label = (
            QLabel("Server URL"),
            QLabel("Model"),
            QLabel("API key"),
        )
        form.addRow("Provider", self.provider)
        form.addRow(self.url_label, self.url)
        form.addRow(self.model_label, self.model)
        form.addRow(self.key_label, self.key)
        items.addLayout(form)
        self.provider_hint = ui_label("")
        self.provider_hint.setWordWrap(True)
        items.addWidget(self.provider_hint)
        content.addWidget(card)
        self.chatgpt = ChatGptSettings(backend, parent.pool, chatgpt_service)
        self.chatgpt.busy_changed.connect(
            lambda busy: self.provider.setEnabled(not busy and not self.local_only.isChecked())
        )
        self.local_only.toggled.connect(self.toggle_local_only)
        self.provider.setEnabled(not self.local_only.isChecked())
        content.addWidget(self.chatgpt)
        self.finished.connect(lambda _: self.chatgpt.activate(False))
        card, items = group_box()
        items.addWidget(ui_label("Text cleanup", "section"))
        self.llm_cleanup = QComboBox()
        self.populate_cleanup(self.llm_cleanup)
        items.addWidget(self.llm_cleanup)
        self.llm_cleanup_hint = ui_label(cleanup_description(self.llm_cleanup.currentData()))
        self.llm_cleanup_hint.setWordWrap(True)
        items.addWidget(self.llm_cleanup_hint)
        self.no_provider_hint = ui_label("")
        self.no_provider_hint.setWordWrap(True)
        items.addWidget(self.no_provider_hint)
        content.addWidget(card)
        self.cleanup.currentIndexChanged.connect(lambda _: self.sync_cleanup(self.cleanup))
        self.llm_cleanup.currentIndexChanged.connect(lambda _: self.sync_cleanup(self.llm_cleanup))
        card, items = group_box()
        self.output_card = card
        items.addWidget(ui_label("Output", "section"))
        generation = self.core.get_generation_settings()
        self.tokens = QSpinBox()
        self.tokens.setRange(1, 1000000)
        self.tokens.setValue(generation.output_limit)
        form = QFormLayout()
        form.addRow("Output token limit", self.tokens)
        items.addLayout(form)
        helper = ui_label(
            "Context is included automatically from the same recording and speaker. Failed processing keeps the original text."
        )
        helper.setWordWrap(True)
        items.addWidget(helper)
        content.addWidget(card)
        self.provider.currentIndexChanged.connect(
            lambda _: self.provider_changed(self.provider.currentData())
        )
        self.url.textChanged.connect(lambda: self.update_provider_hint(self.provider.currentData()))
        self.update_provider_hint(self.provider.currentData())
        self.chatgpt.activate(self.provider.currentData() == "chatgpt")
        notice = ui_label(
            "API keys and ChatGPT credentials stay in Secret Service / GNOME Keyring, never in settings files. ChatGPT plan usage and OpenAI API billing are separate; Parakatt never switches between them automatically."
        )
        notice.setWordWrap(True)
        content.addWidget(notice)
        content.addStretch()
        tabs.addTab(scroll_page(llm), "LLM")

        dictionary = QWidget()
        form = QVBoxLayout(dictionary)
        form.setContentsMargins(18, 22, 18, 18)
        form.setSpacing(12)
        form.addWidget(ui_label("Dictionary", "heading"))
        hotwords = self.core.get_hotword_settings()
        form.addWidget(ui_label("Recognition hotwords", "section"))
        self.hotwords_enabled = Switch("Recognition hotwords")
        self.hotwords_enabled.setChecked(hotwords.enabled)
        behavior_row(
            form,
            "Prefer these words and phrases",
            "Optional local bias in Parakeet and Nemotron. Changes apply to the next recording.",
            self.hotwords_enabled,
        )
        self.hotword_phrases = QPlainTextEdit("\n".join(hotwords.phrases))
        self.hotword_phrases.setPlaceholderText("One name or technical phrase per line (max 64)")
        self.hotword_phrases.setAccessibleName("Recognition hotwords, one per line")
        self.hotword_phrases.setMaximumHeight(95)
        form.addWidget(self.hotword_phrases)
        self.hotword_strength = QDoubleSpinBox()
        self.hotword_strength.setRange(0.5, 2.0)
        self.hotword_strength.setSingleStep(0.1)
        self.hotword_strength.setDecimals(1)
        self.hotword_strength.setValue(hotwords.strength)
        hotword_form = QFormLayout()
        hotword_form.addRow("Strength", self.hotword_strength)
        form.addLayout(hotword_form)
        notice = ui_label(
            "Strong bias can cause incorrect recognition. The list stays local; recognized text follows existing text-processing settings."
        )
        notice.setWordWrap(True)
        form.addWidget(notice)
        form.addWidget(ui_label("Replacement rules", "section"))
        notice = ui_label(
            "Correct names and phrases consistently. Double-click a rule to edit its pattern, replacement and scope."
        )
        notice.setWordWrap(True)
        form.addWidget(notice)
        row = QHBoxLayout()
        self.rule_search = QLineEdit()
        self.rule_search.setPlaceholderText("Find a rule")
        self.rule_search.setClearButtonEnabled(True)
        self.rule_search.textChanged.connect(self.filter_rules)
        row.addWidget(self.rule_search, 1)
        button("+ Add rule", lambda: self.edit_rule(), row).setProperty("role", "primary")
        form.addLayout(row)
        self.rules = QTableWidget(0, 5)
        self.rules.setHorizontalHeaderLabels(
            ["Pattern", "Replacement", "Apply", "Context", "Enabled"]
        )
        self.rules.verticalHeader().hide()
        self.rules.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.rules.setSelectionMode(QAbstractItemView.SelectionMode.SingleSelection)
        self.rules.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.rules.setAlternatingRowColors(True)
        self.rules.horizontalHeader().setSectionResizeMode(0, QHeaderView.ResizeMode.Stretch)
        self.rules.horizontalHeader().setSectionResizeMode(1, QHeaderView.ResizeMode.Stretch)
        self.rules.setColumnWidth(2, 115)
        self.rules.setColumnWidth(3, 125)
        self.rules.setColumnWidth(4, 70)
        self.rules.cellDoubleClicked.connect(lambda row, column: self.edit_rule(row))
        for rule in self.core.get_dictionary_rules():
            self.add_rule(rule)
        self.rule_stack = QStackedWidget()
        self.rule_stack.addWidget(
            empty_state(
                "Your dictionary is empty", "Add a correction for a name or phrase you use often."
            )
        )
        self.rule_stack.addWidget(self.rules)
        form.addWidget(self.rule_stack, 1)
        self.rule_empty = ui_label(
            "No rules yet. Add a correction for a name or phrase you use often."
        )
        self.rule_empty.setWordWrap(True)
        form.addWidget(self.rule_empty)
        row = QHBoxLayout()
        self.rule_count = ui_label("")
        row.addWidget(self.rule_count)
        row.addStretch()
        self.edit_rule_button = button(
            "Edit…", lambda: self.edit_rule(self.rules.currentRow()), row
        )
        self.remove_rule_button = button("Remove", self.remove_rule, row)
        self.rules.itemSelectionChanged.connect(self.rule_selection_changed)
        form.addLayout(row)
        self.filter_rules()
        self.rule_selection_changed()
        tabs.addTab(scroll_page(dictionary), "Dictionary")

        statistics = QWidget()
        content = QVBoxLayout(statistics)
        content.setContentsMargins(22, 24, 22, 24)
        content.setSpacing(20)
        content.addWidget(ui_label("▥  OVERVIEW", "eyebrow"))
        content.addWidget(
            stat_cards(
                stats,
                [
                    "Total transcriptions",
                    "Total duration",
                    "Total words",
                    "Avg duration",
                    "Total segments",
                    "Database size",
                ],
            )
        )
        content.addWidget(ui_label("BY TYPE", "eyebrow"))
        card, items = group_box()
        for title, value in stats.items():
            if title.startswith("Mode:") or title in ("Meetings", "Voice notes", "import"):
                row = QHBoxLayout()
                row.addWidget(QLabel(title.replace("Mode: ", "")))
                row.addStretch()
                row.addWidget(ui_label(value))
                items.addLayout(row)
        content.addWidget(card)
        if "Longest" in stats:
            longest = ui_label("Longest · " + stats["Longest"])
            longest.setWordWrap(True)
            content.addWidget(longest)
        content.addStretch()
        tabs.addTab(scroll_page(statistics), "Statistics")
        actions = QDialogButtonBox(
            QDialogButtonBox.StandardButton.Save | QDialogButtonBox.StandardButton.Cancel
        )
        actions.accepted.connect(lambda: ask(self, "Settings", self.save))
        actions.rejected.connect(self.reject)
        actions.button(QDialogButtonBox.StandardButton.Save).setProperty("role", "primary")
        layout.addWidget(actions)
        for form in self.findChildren(QFormLayout):
            form.setContentsMargins(16, 18, 16, 14)
            form.setVerticalSpacing(14)

    def update_model_catalog(self, kind, models):
        if kind != "models":
            return
        selected = self.preview.currentData()
        self.preview.clear()
        self.preview.addItem("Disabled", None)
        for model in models:
            if model.provider_type == "nemotron-streaming":
                self.preview.addItem(model.display_name, model.id)
        if selected and self.preview.findData(selected) < 0:
            self.preview.addItem(selected, selected)
        self.preview.setCurrentIndex(max(0, self.preview.findData(selected)))
        main = next((model for model in models if model.id == "parakeet-tdt-0.6b-v3"), None)
        self.model_availability.setText(
            "Downloaded · on-device CPU recognition"
            if main is not None and main.downloaded
            else "Download required before recording"
            if main is not None
            else "Checking model availability…"
        )

    def detach_catalog(self, _result):
        if self.catalog_attached:
            self.catalog_events.message.disconnect(self.update_model_catalog)
            self.catalog_attached = False

    def toggle_local_only(self, enabled):
        if enabled:
            self.provider.setCurrentIndex(0)
        self.provider.setEnabled(not enabled and not self.chatgpt.busy)

    def update_provider_hint(self, provider):
        chatgpt = provider == "chatgpt"
        self.output_card.setVisible(provider not in ("chatgpt", "none"))
        self.chatgpt.setVisible(chatgpt)
        for widget in (self.url, self.url_label, self.model, self.model_label):
            widget.setVisible(not chatgpt and provider != "none")
        for widget in (self.key, self.key_label):
            widget.setVisible(provider in ("openai", "anthropic"))
        self.key.setEnabled(provider in ("openai", "anthropic"))
        self.no_provider_hint.setText(
            "Select and save a provider to enable AI text cleanup. Without one, all modes keep the recognized text and dictionary corrections."
            if provider == "none"
            else "Up to 120 preceding words from the same recording and speaker provide context automatically. Remote providers receive this text. Changes apply to the next recording; failed processing keeps your original text."
        )
        self.provider_hint.setText(
            "No AI provider selected."
            if provider == "none"
            else f"Processing modes can send recognized text and context to {provider_destination(provider, self.url.text())}."
        )

    def provider_changed(self, provider):
        settings = self.core.get_provider_settings(provider)
        self.url.setText(settings.base_url)
        self.model.setText(settings.model)
        self.key.clear()
        self.update_provider_hint(provider)
        self.chatgpt.activate(provider == "chatgpt")

    def populate_cleanup(self, control):
        names = list(BASIC_MODES)
        names.extend(mode.name for mode in self.core.list_modes() if mode.name not in names)
        active = self.core.get_active_mode()
        if active not in names:
            names.append(active)
        for name in names:
            control.addItem(cleanup_title(name), name)
        control.setCurrentIndex(max(0, control.findData(active)))

    def sync_cleanup(self, source):
        name = source.currentData()
        for control, helper in (
            (self.cleanup, self.cleanup_hint),
            (self.llm_cleanup, self.llm_cleanup_hint),
        ):
            if control is not source:
                control.blockSignals(True)
                control.setCurrentIndex(control.findData(name))
                control.blockSignals(False)
            helper.setText(cleanup_description(name))

    def add_rule(self, rule=None):
        row = self.rules.rowCount()
        self.rules.insertRow(row)
        for column, value in zip(
            [0, 1, 3],
            [rule.pattern, rule.replacement, rule.context_value or ""] if rule else ["", "", ""],
            strict=True,
        ):
            self.rules.setItem(row, column, QTableWidgetItem(value))
        context = rule.context_type if rule else "always"
        item = QTableWidgetItem(
            {"always": "Always", "in_app": "Application", "when_mode": "Processing mode"}[context]
        )
        item.setData(Qt.ItemDataRole.UserRole, context)
        self.rules.setItem(row, 2, item)
        enabled = QTableWidgetItem()
        enabled.setCheckState(
            Qt.CheckState.Checked if rule is None or rule.enabled else Qt.CheckState.Unchecked
        )
        self.rules.setItem(row, 4, enabled)
        if hasattr(self, "rule_count"):
            self.filter_rules()

    def edit_rule(self, row=None):
        existing = row is not None and row >= 0
        editor = RuleEditor(
            self,
            *(
                [
                    self.rules.item(row, 0).text(),
                    self.rules.item(row, 1).text(),
                    self.rules.item(row, 2).data(Qt.ItemDataRole.UserRole),
                    self.rules.item(row, 3).text(),
                    self.rules.item(row, 4).checkState() == Qt.CheckState.Checked,
                ]
                if existing
                else []
            ),
        )
        if editor.exec() != QDialog.DialogCode.Accepted:
            return
        rule = self.backend.api.ReplacementRule(
            pattern=editor.pattern.text(),
            replacement=editor.replacement.text(),
            context_type=editor.context.currentData(),
            context_value=editor.value.text().strip()
            if editor.context.currentData() != "always"
            else None,
            enabled=editor.enabled.isChecked(),
        )
        if existing:
            self.rules.removeRow(row)
        self.add_rule(rule)
        self.rules.setCurrentCell(self.rules.rowCount() - 1, 0)

    def filter_rules(self, _text=""):
        query = self.rule_search.text().casefold()
        visible = 0
        for row in range(self.rules.rowCount()):
            match = any(
                query in self.rules.item(row, column).text().casefold() for column in range(4)
            )
            self.rules.setRowHidden(row, not match)
            visible += match
        self.rule_count.setText(
            f"{visible} of {self.rules.rowCount()} rules"
            if query
            else f"{self.rules.rowCount()} rules"
        )
        self.rule_stack.setCurrentIndex(1 if self.rules.rowCount() else 0)
        self.rule_empty.setText("No rules match this search.")
        self.rule_empty.setVisible(self.rules.rowCount() > 0 and visible == 0)

    def rule_selection_changed(self):
        selected = self.rules.currentRow() >= 0
        self.edit_rule_button.setEnabled(selected)
        self.remove_rule_button.setEnabled(selected)

    def remove_rule(self):
        self.rules.removeRow(self.rules.currentRow())
        self.filter_rules()
        self.rule_selection_changed()

    def edit_mode(self, row=None):
        existing = row is not None and row >= 0
        editor = ModeEditor(
            self,
            *(
                [
                    self.modes.item(row, 0).text(),
                    self.modes.item(row, 1).text(),
                    self.modes.item(row, 2).text(),
                    self.modes.item(row, 3).checkState() == Qt.CheckState.Checked,
                ]
                if existing
                else []
            ),
        )
        if editor.exec() != QDialog.DialogCode.Accepted:
            return
        if existing:
            self.modes.item(row, 0).setText(editor.name.text().strip())
            self.modes.item(row, 1).setText(editor.provider.currentData())
            self.modes.item(row, 2).setText(editor.prompt.toPlainText())
            self.modes.item(row, 3).setCheckState(
                Qt.CheckState.Checked if editor.dictionary.isChecked() else Qt.CheckState.Unchecked
            )
        else:
            self.add_mode(
                self.backend.api.ModeConfig(
                    name=editor.name.text().strip(),
                    stt_provider=None,
                    llm_provider=editor.provider.currentData() or None,
                    system_prompt=editor.prompt.toPlainText() or None,
                    dictionary_enabled=editor.dictionary.isChecked(),
                )
            )

        self.refresh_cleanup_modes()

    def refresh_cleanup_modes(self):
        names = list(BASIC_MODES)
        names.extend(self.modes.item(row, 0).text() for row in range(self.modes.rowCount()))
        names = list(dict.fromkeys(names))
        selected = self.cleanup.currentData()
        for control in (self.cleanup, self.llm_cleanup):
            control.blockSignals(True)
            control.clear()
            for name in names:
                control.addItem(cleanup_title(name), name)
            control.setCurrentIndex(max(0, control.findData(selected)))
            control.blockSignals(False)
        self.sync_cleanup(self.cleanup)

    def add_mode(self, mode=None):
        row = self.modes.rowCount()
        self.modes.insertRow(row)
        for column, value in enumerate(
            [mode.name, mode.llm_provider or "", mode.system_prompt or ""]
            if mode
            else ["New mode", "", ""]
        ):
            self.modes.setItem(row, column, QTableWidgetItem(value))
        enabled = QTableWidgetItem()
        enabled.setCheckState(
            Qt.CheckState.Checked
            if mode is None or mode.dictionary_enabled
            else Qt.CheckState.Unchecked
        )
        self.modes.setItem(row, 3, enabled)

    def remove_mode(self):
        row = self.modes.currentRow()
        if row >= 0:
            name = self.modes.item(row, 0).text()
            if name.lower() in BUILTIN_MODES:
                QMessageBox.information(
                    self, "Mode", "Built-in modes can be edited but cannot be removed."
                )
            else:
                self.modes.removeRow(row)
                self.refresh_cleanup_modes()

    def save(self):
        rules = [
            self.backend.api.ReplacementRule(
                pattern=self.rules.item(row, 0).text(),
                replacement=self.rules.item(row, 1).text(),
                context_type=self.rules.item(row, 2).data(Qt.ItemDataRole.UserRole),
                context_value=self.rules.item(row, 3).text() or None,
                enabled=self.rules.item(row, 4).checkState() == Qt.CheckState.Checked,
            )
            for row in range(self.rules.rowCount())
        ]
        modes = []
        for row in range(self.modes.rowCount()):
            name = self.modes.item(row, 0).text().strip()
            if not name or name.lower() in [mode.name.lower() for mode in modes]:
                raise ValueError("Each mode needs a unique, non-empty name")
            original = self.original_modes.get(name)
            modes.append(
                self.backend.api.ModeConfig(
                    name=name,
                    stt_provider=original.stt_provider if original else None,
                    llm_provider=self.modes.item(row, 1).text() or None,
                    system_prompt=self.modes.item(row, 2).text() or None,
                    dictionary_enabled=self.modes.item(row, 3).checkState()
                    == Qt.CheckState.Checked,
                )
            )
        names = {mode.name.lower() for mode in modes}
        if not set(BUILTIN_MODES).issubset(names):
            raise ValueError("Keep the built-in mode names; add a custom mode for a different name")
        for rule in rules:
            message = self.core.validate_dictionary_pattern(rule.pattern)
            if message:
                raise ValueError(message)
        hotwords = self.backend.api.HotwordSettings(
            enabled=self.hotwords_enabled.isChecked(),
            phrases=[
                line.strip()
                for line in self.hotword_phrases.toPlainText().splitlines()
                if line.strip()
            ],
            strength=self.hotword_strength.value(),
        )
        self.core.validate_hotword_settings(hotwords)
        provider = "none" if self.local_only.isChecked() else self.provider.currentData()
        model = self.chatgpt.require_model() if provider == "chatgpt" else self.model.text()
        if self.chatgpt.busy:
            raise ValueError("Wait for the ChatGPT operation to finish before saving.")
        self.core.set_local_only(self.local_only.isChecked())
        if provider == "chatgpt":
            self.core.set_chatgpt_account(self.chatgpt.selected)
        self.backend.configure_llm(provider, self.url.text(), model, self.key.text())
        self.core.set_dictionary_rules(rules)
        self.core.set_hotword_settings(hotwords)
        for mode in modes:
            self.core.save_mode(mode)
        for name in self.original_modes:
            if name.lower() not in names:
                self.core.delete_mode(name)
        self.core.set_chunk_duration(self.chunk.value())
        self.core.set_recovery_audio(self.recovery.isChecked())
        self.core.set_speaker_labels_enabled(self.labels.isChecked())
        self.core.set_diarization_enabled(self.diarization.isChecked())
        self.core.set_retention_periods(self.retention.value(), self.note_retention.value())
        self.core.set_auto_paste(self.paste.isChecked())
        self.core.set_show_overlay(self.overlay.isChecked())
        self.core.set_debug_mode(self.debug.isChecked())
        self.core.set_active_mode(self.cleanup.currentData())
        generation = self.core.get_generation_settings()
        generation.output_limit = self.tokens.value()
        self.core.set_generation_settings(generation)
        speech = self.core.get_speech_settings()
        speech.cpu_threads = self.threads.value()
        speech.language = [
            self.backend.api.SpeechLanguage.AUTOMATIC,
            self.backend.api.SpeechLanguage.ENGLISH,
            self.backend.api.SpeechLanguage.SWEDISH,
        ][self.language.currentIndex()]
        speech.backend = self.backend.api.SpeechBackend.CPU
        speech.preview_model = self.preview.currentData()
        self.core.set_speech_settings(speech)
        self.core.unload_model()
        preferences = dict(
            self.backend.preferences,
            microphone=self.microphone.currentData(),
            system_audio=self.system_audio.currentData(),
            copy=self.copy.isChecked(),
        )
        self.backend.save_preferences(preferences)
        self.accept()
