"""Transcript import and read-only connector commands, independent of the desktop UI."""

import argparse
import getpass
import json
import os
import sys
from collections.abc import Callable, Sequence
from pathlib import Path

from .backend import Backend, Paths
from .credentials import secret_service
from .meeting_notes import export_minutes
from .providers import (
    ProviderError,
    slack_speaker_names,
    slack_transcript,
    teams_transcript,
)
from .transcript_service import PreparedTranscript, TranscriptService


def teams_token(client_id: str, tenant: str, announce: Callable[[str], None] = print) -> str:
    """Use the same delegated sign-in and keyring cache as the desktop."""
    from .authentication import TeamsAuthentication

    return TeamsAuthentication(client_id, tenant).token(
        announce=lambda prompt: announce(prompt.message)
    )


def prepare_import(service: TranscriptService, args: argparse.Namespace) -> PreparedTranscript:
    if args.command == "file":
        return service.from_file(args.path, args.provider, args.title or args.path.stem)
    if args.command == "teams":
        token = os.environ.get("PARAKATT_TEAMS_ACCESS_TOKEN") or teams_token(
            args.client_id, args.tenant, lambda message: print(message, file=sys.stderr)
        )
        content = teams_transcript(token, args.meeting_id, args.transcript_id, args.user_id)
        return service.prepare(
            "teams", args.title, content, f"{args.user_id}/{args.meeting_id}/{args.transcript_id}"
        )
    if args.command == "slack":
        token = os.environ.get("PARAKATT_SLACK_ACCESS_TOKEN") or secret_service().get_password(
            "parakatt-integrations", f"slack:{args.workspace}"
        )
        if not token:
            raise ProviderError("Use set-slack-token for this workspace first")
        content = slack_transcript(token, args.file_id)
        names = slack_speaker_names(token, content) if args.resolve_names else {}
        return service.prepare(
            "slack", args.title, content, f"{args.workspace}/{args.file_id}", names
        )
    raise ValueError("Choose a transcript import command")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Import Teams meetings and Slack Huddle transcripts; no speech model required"
    )
    parser.add_argument("--data-dir", type=Path)
    commands = parser.add_subparsers(dest="command", required=True)
    file = commands.add_parser("file", help="Import an exported transcript")
    file.add_argument("path", type=Path)
    file.add_argument("--provider", choices=["teams", "slack"], required=True)
    file.add_argument("--source-id")
    file.add_argument("--title")
    teams = commands.add_parser("teams", help="Read one existing Teams transcript")
    teams.add_argument("--meeting-id", required=True)
    teams.add_argument("--transcript-id", required=True)
    teams.add_argument("--user-id", default="me")
    teams.add_argument("--client-id")
    teams.add_argument("--tenant", default="organizations")
    teams.add_argument("--title", default="Teams meeting")
    slack = commands.add_parser("slack", help="Read an accessible Huddle transcript file")
    slack.add_argument("--workspace", required=True)
    slack.add_argument("--file-id", required=True)
    slack.add_argument("--title", default="Slack Huddle")
    slack.add_argument(
        "--resolve-names",
        action="store_true",
        help="Resolve participant names using optional users:read permission",
    )
    token = commands.add_parser(
        "set-slack-token", help="Store a scoped Slack token in the OS keyring"
    )
    token.add_argument("--workspace", required=True)
    rename = commands.add_parser("speaker", help="Set a reversible speaker display-name correction")
    rename.add_argument("--record-id", required=True)
    rename.add_argument("--original", required=True)
    rename.add_argument("--name", required=True, help="Empty string restores the original label")
    action = commands.add_parser(
        "action", help="Add a confirmed action with a supporting utterance"
    )
    action.add_argument("--record-id", required=True)
    action.add_argument("--text", required=True)
    action.add_argument("--owner")
    action.add_argument("--due-date", help="YYYY-MM-DD; omitted dates remain unknown")
    action.add_argument(
        "--source-utterance", type=int, required=True, help="Zero-based source utterance index"
    )
    complete = commands.add_parser(
        "complete-action", help="Mark a confirmed follow-up item complete"
    )
    complete.add_argument("--record-id", required=True)
    complete.add_argument("--action-id", required=True)
    export = commands.add_parser(
        "export", help="Export meeting minutes as source-attributed Markdown"
    )
    export.add_argument("--record-id", required=True)
    export.add_argument("--template", choices=("full", "brief", "agenda"), default="full")
    export.add_argument("--output", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "set-slack-token":
            value = getpass.getpass("Slack token (hidden): ")
            if not value or any(c.isspace() for c in value):
                raise ValueError("Missing or invalid token")
            secret_service().set_password("parakatt-integrations", f"slack:{args.workspace}", value)
            print("Stored in the desktop keyring")
            return 0
        backend = Backend(Paths.discover(data=args.data_dir))
        if args.command == "action":
            if args.source_utterance < 0:
                raise ValueError("Source utterance index must be non-negative")
            action = backend.engine.add_meeting_action(
                args.record_id, args.text, args.owner, args.due_date, args.source_utterance
            )
            print(json.dumps({"id": action.id, "source_quote": action.source_quote}))
            return 0
        if args.command == "complete-action":
            backend.engine.complete_meeting_action(args.record_id, args.action_id, True)
            print("Action completed")
            return 0
        if args.command == "speaker":
            backend.engine.set_transcript_speaker_alias(args.record_id, args.original, args.name)
            print("Speaker correction saved; original attribution retained")
            return 0
        if args.command == "export":
            text = export_minutes(backend.engine, args.record_id, args.template)
            args.output.write_text(text, encoding="utf-8")
            print(str(args.output))
            return 0
        service = TranscriptService(backend)
        preview = prepare_import(service, args)
        committed = service.commit(preview, preview.title)
        result = committed.result
        for warning in committed.warnings:
            print(f"warning: {warning}", file=sys.stderr)
        print(
            json.dumps(
                {
                    "id": result.id,
                    "created": result.created,
                    "utterance_count": result.utterance_count,
                }
            )
        )
        return 0
    except Exception as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
