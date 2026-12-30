"""Read-only provider retrieval. Credentials never cross a redirect or appear in a URL."""

import json
import re
import threading
import time
from dataclasses import dataclass
from typing import Protocol, cast
from urllib.error import HTTPError
from urllib.parse import quote, unquote_to_bytes, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

MAX_BYTES = 8 * 1024 * 1024


class ProviderError(RuntimeError):
    pass


@dataclass(frozen=True)
class Response:
    status: int
    body: bytes
    retry_after: str | None = None


class Transport(Protocol):
    def __call__(self, url: str, token: str, accept: str) -> Response: ...


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(
        self, req: Request, fp: object, code: int, msg: str, headers: object, newurl: str
    ) -> None:
        return None


def http_get(url: str, token: str, accept: str) -> Response:
    if (
        urlsplit(url).hostname not in ("graph.microsoft.com", "slack.com")
        or urlsplit(url).scheme != "https"
        or urlsplit(url).port not in (None, 443)
        or urlsplit(url).username is not None
        or urlsplit(url).password is not None
    ):
        raise ProviderError("Unsupported provider destination")
    if not token or any(char.isspace() for char in token):
        raise ProviderError("Missing or invalid access token")
    request = Request(url, headers={"Authorization": f"Bearer {token}", "Accept": accept})
    try:
        with build_opener(NoRedirect()).open(request, timeout=20) as result:
            body = result.read(MAX_BYTES + 1)
            if len(body) > MAX_BYTES:
                raise ProviderError("Provider response exceeds 8 MiB")
            return Response(result.status, body, result.headers.get("Retry-After"))
    except HTTPError as error:
        # Do not surface server bodies: they may contain meeting data or credentials.
        return Response(error.code, error.read(MAX_BYTES + 1), error.headers.get("Retry-After"))


def get_with_retry(
    url: str, token: str, accept: str, transport: Transport, cancel: threading.Event | None = None
) -> bytes:
    for attempt in range(3):
        if cancel is not None and cancel.is_set():
            raise ProviderError("Request canceled")
        response = transport(url, token, accept)
        if len(response.body) > MAX_BYTES:
            raise ProviderError("Provider response exceeds 8 MiB")
        if response.status == 200:
            return response.body
        if response.status in (429, 503):
            if response.retry_after and not response.retry_after.isdigit():
                raise ProviderError("Provider requested a delayed retry; retry later")
            delay = (
                int(response.retry_after)
                if response.retry_after and response.retry_after.isdigit()
                else 2**attempt
            )
            if attempt == 2 or delay > 30:
                raise ProviderError("Provider is busy or rate limited; retry later")
            if cancel is None:
                time.sleep(delay)
            elif cancel.wait(delay):
                raise ProviderError("Request canceled")
            continue
        if response.status == 401:
            raise ProviderError("Access token expired or was rejected; sign in again")
        if response.status == 403:
            try:
                payload = object_fields(json.loads(response.body))
                error = object_fields(payload.get("error"))
                inner = object_fields(error.get("innerError", {}))
                code = inner.get("code")
            except (ValueError, ProviderError):
                code = None
            if code == "GraphAccessToTranscriptsDisabled":
                raise ProviderError("The Teams administrator has disabled Graph transcript access")
            if code == "SpeakerAttributionNotAllowed":
                raise ProviderError(
                    "The Teams administrator has disabled speaker-attributed transcripts; names will not be inferred"
                )
            raise ProviderError(
                "Access denied. Check meeting access, approved scopes, and tenant transcript/speaker-attribution settings"
            )
        raise ProviderError(f"Provider request failed (HTTP {response.status})")
    raise ProviderError("Provider request failed")


def identifier(value: str) -> str:
    if (
        not value.strip()
        or value in (".", "..")
        or "://" in value
        or len(value.encode()) > 4096
        or any(ord(c) < 32 for c in value)
    ):
        raise ProviderError("Invalid source identifier")
    return quote(value, safe="")


def teams_transcript(
    token: str,
    meeting_id: str,
    transcript_id: str,
    user_id: str = "me",
    transport: Transport = http_get,
    cancel: threading.Event | None = None,
) -> str:
    owner = graph_owner(user_id)
    url = f"https://graph.microsoft.com/v1.0/{owner}/onlineMeetings/{identifier(meeting_id)}/transcripts/{identifier(transcript_id)}/content"
    return get_with_retry(url, token, "text/vtt", transport, cancel).decode("utf-8-sig")


_FILE_ID = re.compile(r"F[A-Z0-9]{1,63}")


def slack_file_id(reference: str, workspace: str) -> str:
    """Read the ID locally. Never follow a permalink or forward its query."""
    value = reference.strip()
    if _FILE_ID.fullmatch(value):
        return value
    error = "Enter a Slack file or canvas link from this workspace, or its file ID"
    if len(value.encode()) > 4096 or any(
        c.isspace() or ord(c) < 32 or ord(c) == 127 or c == "\\" for c in value
    ):
        raise ProviderError(error)
    try:
        url = urlsplit(value)
    except ValueError:
        raise ProviderError(error) from None
    if url.scheme != "https" or not re.fullmatch(r"[a-z0-9-]+\.slack\.com", url.netloc.lower()):
        raise ProviderError(error)
    parts = url.path.split("/")
    if len(parts) not in (4, 5) or not _FILE_ID.fullmatch(parts[3]):
        raise ProviderError(error)
    kind, owner, file_id = parts[1:4]
    if kind == "docs" and owner == workspace and (len(parts) == 4 or not parts[4]):
        return file_id
    if kind == "files" and (owner == workspace or re.fullmatch(r"[UW][A-Z0-9]{1,63}", owner)):
        return file_id
    raise ProviderError(error)


def _slack_response(raw: bytes) -> dict[object, object]:
    try:
        return object_fields(json.loads(raw))
    except (ValueError, RecursionError):
        raise ProviderError("Slack returned an invalid response") from None


def _linked_transcript(file: dict[object, object]) -> str | None:
    linked = file.get("huddle_transcript_file_id")
    if linked is None:
        return None
    if not isinstance(linked, str) or not _FILE_ID.fullmatch(linked) or linked == file.get("id"):
        raise ProviderError("Invalid Slack transcript reference")
    return linked


def slack_transcript(
    token: str, file_id: str, transport: Transport = http_get, cancel: threading.Event | None = None
) -> str:
    if not _FILE_ID.fullmatch(file_id):
        raise ProviderError("Invalid Slack file ID")
    for _ in range(2):
        url = "https://slack.com/api/files.info?" + urlencode({"file": file_id})
        raw = get_with_retry(url, token, "application/json", transport, cancel)
        fields = _slack_response(raw)
        if fields.get("ok") is not True:
            raise ProviderError(
                "Slack denied file access. Check scopes, membership and transcript availability."
            )
        file = object_fields(fields.get("file"))
        if file.get("id") != file_id:
            raise ProviderError("Slack returned a different file than requested")
        if isinstance(file.get("huddle_transcription"), dict):
            return raw.decode("utf-8")
        linked = _linked_transcript(file)
        if linked is None:
            break
        file_id = linked
    raise ProviderError(
        "No accessible Huddle transcript. Notes-only canvases are not verbatim transcripts"
    )


def object_fields(value: object) -> dict[object, object]:
    if not isinstance(value, dict):
        raise ProviderError("Expected a provider JSON object")
    return cast(dict[object, object], value)


def slack_speaker_names(
    token: str, content: str, transport: Transport = http_get, cancel: threading.Event | None = None
) -> dict[str, str]:
    """Optional users:read lookup; retains only IDs and names, never profile payloads."""
    root = object_fields(json.loads(content))
    file = object_fields(root.get("file", root))
    transcript = object_fields(file.get("huddle_transcription", file))
    lines = transcript.get("lines")
    if not isinstance(lines, list):
        raise ProviderError("No transcript lines")
    user_ids: set[str] = set()
    for line in cast(list[object], lines):
        user_id = object_fields(line).get("user_id")
        if isinstance(user_id, str) and user_id:
            user_ids.add(user_id)
    if len(user_ids) > 500:
        raise ProviderError("Too many participant IDs for one meeting")
    names: dict[str, str] = {}
    for user_id in sorted(user_ids):
        url = "https://slack.com/api/users.info?" + urlencode({"user": user_id})
        response = object_fields(
            json.loads(get_with_retry(url, token, "application/json", transport, cancel))
        )
        if response.get("ok") is not True:
            raise ProviderError(
                "Cannot resolve Slack names; optional lookup requires users:read and user visibility"
            )
        user = object_fields(response.get("user"))
        profile = object_fields(user.get("profile", {}))
        name = profile.get("display_name") or user.get("real_name")
        if isinstance(name, str) and name.strip():
            names[user_id] = name.strip()
    return names


@dataclass(frozen=True)
class MeetingSource:
    id: str
    title: str


@dataclass(frozen=True)
class TranscriptSource:
    id: str
    title: str
    created_at: str = ""


def string_field(fields: dict[object, object], key: str, default: str = "") -> str:
    value = fields.get(key, default)
    if not isinstance(value, str) or len(value) > 4096:
        raise ProviderError(f"Provider returned an invalid {key}")
    return value


def object_list(value: object) -> list[dict[object, object]]:
    if not isinstance(value, list):
        raise ProviderError("Provider returned an invalid result list")
    return [object_fields(item) for item in cast(list[object], value)]


def graph_owner(user_id: str) -> str:
    return "me" if user_id == "me" else f"users/{identifier(user_id)}"


def _collection_path(address: str) -> tuple[bytes, ...]:
    """Compare path segments without re-encoding an opaque Graph cursor."""
    if (
        len(address.encode()) > 16384
        or not address.startswith("https://graph.microsoft.com/v1.0/")
        or "#" in address
        or any(c.isspace() or ord(c) < 32 for c in address)
    ):
        raise ProviderError("Provider pagination left the selected collection")
    path = tuple(unquote_to_bytes(part) for part in urlsplit(address).path.split("/"))
    if any(part in (b".", b"..") for part in path):
        raise ProviderError("Invalid provider pagination")
    return path


def graph_collection(
    url: str, token: str, transport: Transport = http_get, cancel: threading.Event | None = None
) -> list[dict[object, object]]:
    """Return all metadata or fail without offering a partial list."""
    initial = _collection_path(url)
    seen: set[str] = set()
    rows: list[dict[object, object]] = []
    remaining = MAX_BYTES
    for _ in range(20):
        if _collection_path(url) != initial:
            raise ProviderError("Provider pagination left the selected collection")
        if url in seen:
            raise ProviderError("Provider returned repeated pagination")
        seen.add(url)
        body = get_with_retry(url, token, "application/json", transport, cancel)
        remaining -= len(body)
        if remaining < 0:
            raise ProviderError("Combined Graph results exceed 8 MiB")
        try:
            page = object_fields(json.loads(body))
        except (ValueError, RecursionError):
            raise ProviderError("Invalid Graph response") from None
        rows.extend(object_list(page.get("value")))
        if len(rows) > 1000:
            raise ProviderError(
                "Too many results. Choose a more specific meeting or import a file."
            )
        link = page.get("@odata.nextLink")
        if link is None:
            return rows
        if not isinstance(link, str):
            raise ProviderError("Invalid provider pagination")
        url = link
    raise ProviderError(
        "Too many transcript pages. Choose a more specific meeting or import a file."
    )


def teams_meeting(
    token: str,
    reference: str,
    user_id: str = "me",
    allow_links: bool = False,
    transport: Transport = http_get,
    cancel: threading.Event | None = None,
) -> MeetingSource:
    reference = reference.strip()
    if "://" not in reference:
        identifier(reference)
        return MeetingSource(reference, "Teams meeting")
    if not allow_links:
        raise ProviderError(
            "Meeting links need the optional OnlineMeetings.Read permission; enable link lookup or use a Graph meeting ID"
        )
    try:
        parsed = urlsplit(reference)
        valid = (
            len(reference.encode()) <= 4096
            and not any(c.isspace() or ord(c) < 32 or c in "\\#" for c in reference)
            and parsed.scheme == "https"
            and parsed.hostname in ("teams.microsoft.com", "teams.cloud.microsoft")
            and parsed.port in (None, 443)
            and parsed.username is None
            and parsed.password is None
            and any(
                parsed.path.startswith(prefix) and len(parsed.path) > len(prefix)
                for prefix in ("/l/meetup-join/", "/meet/")
            )
        )
    except ValueError:
        valid = False
    if not valid:
        raise ProviderError("Enter a Teams work meeting link or Graph meeting ID")
    query = urlencode(
        {"$filter": "JoinWebUrl eq '" + reference.replace("'", "''") + "'"}, quote_via=quote
    )
    url = f"https://graph.microsoft.com/v1.0/{graph_owner(user_id)}/onlineMeetings?{query}"
    rows = graph_collection(url, token, transport, cancel)
    if len(rows) != 1:
        raise ProviderError(
            "No unique accessible meeting matched this link; check the meeting and signed-in account"
        )
    meeting_id = string_field(rows[0], "id")
    identifier(meeting_id)
    subject = rows[0].get("subject")
    title = string_field(rows[0], "subject").strip() if subject is not None else ""
    return MeetingSource(meeting_id, title or "Teams meeting")


def teams_transcripts(
    token: str,
    meeting_id: str,
    user_id: str = "me",
    transport: Transport = http_get,
    cancel: threading.Event | None = None,
) -> list[TranscriptSource]:
    url = f"https://graph.microsoft.com/v1.0/{graph_owner(user_id)}/onlineMeetings/{identifier(meeting_id)}/transcripts"
    seen: set[str] = set()
    sources: list[TranscriptSource] = []
    for row in graph_collection(url, token, transport, cancel):
        source_id = string_field(row, "id")
        identifier(source_id)
        if source_id in seen:
            raise ProviderError("Graph returned duplicate transcript IDs. Try again.")
        seen.add(source_id)
        created = (
            string_field(row, "createdDateTime") if row.get("createdDateTime") is not None else ""
        )
        sources.append(TranscriptSource(source_id, "Teams transcript", created))
    return sources


@dataclass(frozen=True)
class SlackIdentity:
    workspace_id: str
    workspace: str
    user: str


def slack_identity(
    token: str, transport: Transport = http_get, cancel: threading.Event | None = None
) -> SlackIdentity:
    response = _slack_response(
        get_with_retry(
            "https://slack.com/api/auth.test", token, "application/json", transport, cancel
        )
    )
    if response.get("ok") is not True:
        raise ProviderError("Slack rejected this token; check the app installation")
    return SlackIdentity(
        string_field(response, "team_id"),
        string_field(response, "team", "Slack"),
        string_field(response, "user", "Connected user"),
    )


def _listed_huddle(file: dict[object, object], ident: str) -> TranscriptSource | None:
    linked = _linked_transcript(file)
    transcript = file.get("huddle_transcription")
    if transcript is None and linked is None:
        return None
    if not _FILE_ID.fullmatch(ident) or (
        transcript is not None and not isinstance(transcript, dict)
    ):
        raise ProviderError("Invalid Slack transcript listing")
    for key in ("title", "name"):
        if file.get(key) is not None and (label := string_field(file, key).strip()):
            return TranscriptSource(ident, label)
    return TranscriptSource(ident, "Slack Huddle")


def slack_sources(
    token: str,
    channel: str = "",
    transport: Transport = http_get,
    cancel: threading.Event | None = None,
) -> list[TranscriptSource]:
    """List only advertised Huddles, discarding incomplete file listings."""
    channel = channel.strip()
    if channel and not re.fullmatch(r"[CGD][A-Z0-9]{1,63}", channel):
        raise ProviderError("Enter a Slack channel ID or leave the filter blank")
    sources: list[TranscriptSource] = []
    remaining = MAX_BYTES
    seen: set[str] = set()
    expected: tuple[int, int | None] | None = None
    error = "Cannot list all Slack files. Narrow by channel or use a file link or ID."
    for number in range(1, 21):
        query = {"count": "100", "page": str(number)}
        if channel:
            query["channel"] = channel
        url = "https://slack.com/api/files.list?" + urlencode(query)
        raw = get_with_retry(url, token, "application/json", transport, cancel)
        remaining -= len(raw)
        if remaining < 0:
            raise ProviderError(error)
        page = _slack_response(raw)
        if page.get("ok") is not True:
            raise ProviderError(
                "Slack denied file listing. Check files:read and workspace visibility."
            )
        files = object_list(page.get("files"))
        paging = object_fields(page.get("paging"))
        current, pages, total = paging.get("page"), paging.get("pages"), paging.get("total")
        if (
            type(current) is not int
            or current != number
            or type(pages) is not int
            or not 0 <= pages <= 20
            or (total is not None and type(total) is not int)
            or len(files) > 100
            or (not files and pages > 1)
            or (pages < number and not (number == 1 and not files and pages == 0))
            or (expected is not None and expected != (pages, total))
        ):
            raise ProviderError(error)
        expected = pages, total
        for file in files:
            ident = string_field(file, "id")
            if not ident or ident in seen:
                raise ProviderError(error)
            seen.add(ident)
            if source := _listed_huddle(file, ident):
                sources.append(source)
        if number >= pages:
            if total is not None and total != len(seen):
                raise ProviderError(error)
            return sources
    raise ProviderError(error)


def provider_destination(provider: str, url: str) -> str:
    """Show the actual provider host without embedded credentials or URL parameters."""
    if provider in ("chatgpt", "openai"):
        return "api.openai.com"
    if provider == "anthropic":
        return "api.anthropic.com"
    try:
        parts = urlsplit(url)
        if parts.hostname and parts.scheme in ("http", "https"):
            return parts.hostname
    except ValueError:
        pass
    return "the configured server (verify the URL)"
