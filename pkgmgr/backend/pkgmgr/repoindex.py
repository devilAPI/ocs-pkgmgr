"""Searchable package indexes for operator-configured repositories.

``PkgRepository`` rows describe repositories that pkgmgr registers on clients
(apt sources.list.d, dnf .repo, pacman.conf Include, flatpak remote, winget
source).  Before this module existed, Search & deploy only knew the local
``PkgPackage`` catalog, the cached upstream APIs and the winget/brew index
files - so a package that only exists in *the operator's own* repository was
invisible and could not be deployed from the console.

This module builds one bounded, cached index per enabled repository:

    <MEDIA_ROOT>/pkgmgr/indices/<repo-id>.json       entries (search data)
    <MEDIA_ROOT>/pkgmgr/indices/<repo-id>.meta.json  metadata/status

Every read of a remote document is bounded *before* parsing, every refresh is
serialized with ``storage.index_lock`` so two workers cannot interleave, and a
failed refresh never destroys the previous index (it stays searchable and is
reported as stale, with the error, through :func:`repository_index_status`).

Readers implemented (see ``READERS``):

    apt      <url>/dists/<suite>/<component>/binary-<arch>/Packages.gz and the
             plain ``Packages`` file.  ``.xz``/``.zst`` are deliberately NOT
             read (no stdlib decoder that can be bounded without extra
             dependencies) - such a repository reports "not searchable".
    dnf      <url>/repodata/repomd.xml -> the ``primary`` data file, read only
             when it is ``primary.xml.gz`` or plain ``primary.xml``.
             ``.zst``/``.xz`` primary metadata is skipped with a reason.
    pacman   <url>/<repo>.db.tar.gz (or a plain .tar/.db) read with a streaming
             tar reader: compressed size, per-member read and the entry count
             are all capped, so a hostile or huge tarball cannot be unpacked.
    winget   a JSON index document exported by a custom REST source
             (``<url>/index.json``, ``<url>/api/packageManifests`` or a URL that
             already ends in ``.json``).

Everything else is "not searchable" with an explicit reason; the reason is
surfaced in the API and in the Repositories tab, never silently dropped:

    flatpak  the URL points at an OSTree summary/static-delta index, not a
             package list (Flathub hits come from the built-in upstream search)
    snap/pkg/brew  these providers have no PkgRepository registration at all
    any other manager  no reader exists yet (a future provider such as a NuGet
             feed simply reports that reason instead of breaking the search)

Refresh policy (deliberate, and why a search cannot block):

* A search request **only reads the cached index file**.  It never performs
  network I/O, so a slow or dead repository can never slow a search down; a
  repository that has never been indexed simply produces no hits plus a
  "not indexed yet" reason.
* An index younger than :data:`REPO_INDEX_TTL_HOURS` (one hour, optionally
  shortened by ``PkgSettings.index_refresh_interval_hours``) is reused.
* Refreshes happen on demand (``POST /pkgmgr/repositories/refresh/``) or from
  the ``pkgmgr_refresh_index`` management command, which an operator can run
  from cron.
"""

from datetime import datetime, timedelta, timezone as datetime_timezone
import gzip
import hashlib
import io
import json
import logging
import re
import time
from pathlib import Path

from django.conf import settings as django_settings
from django.utils import timezone

from .storage import (
    DownloadTooLarge,
    IndexLockUnavailable,
    atomic_write_json,
    index_lock,
    read_bounded,
)
from .validation import is_safe_token

logger = logging.getLogger("extensions.pkgmgr")

INDEX_VERSION = 1
INDICES_DIR_NAME = "indices"

# --------------------------------------------------------------- hard bounds
# Compressed bytes accepted from a single URL.
REPO_INDEX_MAX_DOWNLOAD_BYTES = 16 * 1024 * 1024
# Decompressed bytes produced from a single URL (work/memory ceiling).
REPO_INDEX_MAX_UNPACKED_BYTES = 128 * 1024 * 1024
# Small metadata documents (repomd.xml, a winget index document).
REPO_INDEX_MAX_META_BYTES = 8 * 1024 * 1024
# Packages per repository.  Search only ever shows the newest 50 hits, so this
# cap keeps refresh work and the index file size predictable.
REPO_INDEX_MAX_ENTRIES = 20000
# URLs tried for one repository before it is reported as not fetchable.
REPO_INDEX_MAX_URLS = 12
# Per-request timeout (seconds).
REPO_INDEX_HTTP_TIMEOUT = 10
# Reading a cached index back from disk.
REPO_INDEX_FILE_MAX_BYTES = 16 * 1024 * 1024
REPO_INDEX_META_FILE_MAX_BYTES = 64 * 1024
# One pacman desc file.
PACMAN_DESC_MAX_BYTES = 256 * 1024
# Wall-clock budget for one refresh API call (many repositories).
REPO_INDEX_REFRESH_BUDGET_SECONDS = 120
REPO_INDEX_MAX_REPOS_PER_RUN = 100
# Reuse window for a cached index.  The setting can only make it shorter.
REPO_INDEX_TTL_HOURS = 1
GZIP_CHUNK_BYTES = 64 * 1024
SEARCH_RESULT_LIMIT = 50
SUMMARY_MAX_CHARS = 200

APT_ARCHES = ("amd64", "all")
APT_FILENAMES = ("Packages.gz", "Packages")
DNF_PRIMARY_SUFFIXES = (".gz",)
WINGET_INDEX_SUFFIXES = ("/index.json", "/api/packageManifests")
PACKAGE_NAME_RE = re.compile(r"^[A-Za-z0-9._+~:@-]+$")


class RepoIndexError(RuntimeError):
    """One repository could not be indexed; the message is user-visible."""


# ------------------------------------------------------------------- results


def indices_dir():
    return Path(django_settings.MEDIA_ROOT) / "pkgmgr" / INDICES_DIR_NAME


def index_path(repo_id):
    return indices_dir() / f"{int(repo_id)}.json"


def meta_path(repo_id):
    return indices_dir() / f"{int(repo_id)}.meta.json"


def definition_digest(repo):
    """Fingerprint of the fields an index depends on.

    Editing a repository's URL/suite/components invalidates the cached index
    instead of silently serving packages from the previous location.
    """

    payload = "\0".join(
        [
            str(getattr(repo, "manager", "") or ""),
            str(getattr(repo, "url", "") or ""),
            str(getattr(repo, "suite", "") or ""),
            str(getattr(repo, "components", "") or ""),
        ]
    )
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def index_ttl(settings_obj=None):
    """Reuse window for a cached repository index.

    Fixed at one hour.  ``PkgSettings.index_refresh_interval_hours`` is
    validated to be at least one hour and governs the large upstream winget /
    brew indexes; it cannot make this window longer (that would hide packages
    an operator has just published) and never makes it shorter.  The setting
    is accepted here for callers that want to apply it themselves.
    """

    hours = REPO_INDEX_TTL_HOURS
    if settings_obj is not None:
        try:
            configured = int(getattr(settings_obj, "index_refresh_interval_hours", 0) or 0)
        except (TypeError, ValueError):
            configured = 0
        if configured >= 1:
            hours = min(REPO_INDEX_TTL_HOURS, configured)
    return timedelta(hours=hours)


# ------------------------------------------------------- manager capability


SKIP_REASONS = {
    "flatpak": (
        "flatpak repositories expose an OSTree summary/static-delta index, "
        "not a package list; Flathub results come from the built-in upstream "
        "search"
    ),
    "snap": "snap has no repository registration; use the built-in upstream search",
    "pkg": "FreeBSD pkg has no repository registration; use the built-in upstream search",
    "brew": "Homebrew has no repository registration; formulae come from the built-in brew index",
}


def _reader_for(manager):
    return READERS.get((manager or "").strip().lower())


def is_searchable(repo):
    """Return ``(searchable, reason)`` for one repository row."""

    manager = (getattr(repo, "manager", "") or "").strip().lower()
    url = (getattr(repo, "url", "") or "").strip()
    if not manager:
        return False, "repository has no manager"
    if _reader_for(manager) is None:
        known = SKIP_REASONS.get(manager)
        if known:
            return False, known
        # Future providers (e.g. a NuGet feed) land here instead of breaking
        # the search: the reason names the manager, no reader is guessed.
        return False, (
            f"no repository index reader exists for manager '{manager}' yet; "
            "its packages are only findable through the built-in sources"
        )
    if not url:
        return False, "repository has no URL to read an index from"
    if not url.lower().startswith(("http://", "https://")):
        return False, "repository URL must be http(s) so a bounded fetch is possible"
    if manager == "apt" and not (getattr(repo, "suite", "") or "").strip():
        return False, "apt repository needs a suite to locate dists/<suite>/…/Packages"
    return True, ""


# --------------------------------------------------------------- cached files


def _read_json_file(path, max_bytes):
    try:
        raw = path.read_bytes() if path.stat().st_size <= max_bytes else None
    except OSError:
        return None
    if raw is None:
        logger.warning("pkgmgr: %s exceeds the %d-byte index limit", path, max_bytes)
        return None
    try:
        value = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        logger.warning("pkgmgr: %s is not valid JSON; ignoring it", path)
        return None
    return value if isinstance(value, dict) else None


def load_meta(repo):
    """Return the cached metadata for one repository (``{}`` when unindexed)."""

    meta = _read_json_file(meta_path(repo.id), REPO_INDEX_META_FILE_MAX_BYTES) or {}
    if meta.get("repo_id") not in (None, repo.id):
        return {}
    return meta


def load_index(repo):
    """Return ``{"entries": [[identifier, version, summary], ...], ...}``.

    ``None`` when there is no usable cached index (missing, oversized,
    unreadable, from a previous definition of the repository, or rejected by
    its own version check).
    """

    meta = load_meta(repo)
    if not meta or meta.get("digest") != definition_digest(repo):
        return None
    value = _read_json_file(index_path(repo.id), REPO_INDEX_FILE_MAX_BYTES)
    if not value or value.get("version") != INDEX_VERSION:
        return None
    if value.get("digest") != definition_digest(repo):
        return None
    entries = value.get("entries")
    if not isinstance(entries, list):
        return None
    return value


def _age(meta, now=None):
    generated = meta.get("generated_at") or ""
    try:
        stamp = datetime.fromisoformat(generated)
    except (TypeError, ValueError):
        return None
    if stamp.tzinfo is None:
        stamp = stamp.replace(tzinfo=datetime_timezone.utc)
    return (now or timezone.now()) - stamp


def is_fresh(meta, now=None, settings_obj=None):
    """Whether a cached index may be reused instead of fetched again."""

    if not meta or not meta.get("ok"):
        return False
    age = _age(meta, now=now)
    if age is None:
        return False
    return age <= index_ttl(settings_obj)


def repository_index_status(repo, settings_obj=None, now=None):
    """Per-repository status for the API and the Repositories tab."""

    searchable, reason = is_searchable(repo)
    meta = load_meta(repo)
    digest_matches = bool(meta) and meta.get("digest") == definition_digest(repo)
    indexed = bool(
        searchable
        and digest_matches
        and meta.get("ok")
        and index_path(repo.id).exists()
    )
    stale = indexed and not is_fresh(meta, now=now, settings_obj=settings_obj)
    if not searchable:
        pass  # keep the reader/skip reason
    elif not indexed:
        reason = reason or (
            "no index built yet; refresh the repository index to make its "
            "packages searchable"
        )
    elif stale:
        reason = "the cached index is stale; refresh the repository index"
    generated_at = meta.get("generated_at") if digest_matches else None
    return {
        "id": getattr(repo, "id", None),
        "name": getattr(repo, "name", ""),
        "manager": getattr(repo, "manager", ""),
        "enabled": bool(getattr(repo, "enabled", False)),
        "searchable": bool(searchable),
        "reason": reason,
        "indexed": bool(indexed),
        "entry_count": int(meta.get("entry_count") or 0) if digest_matches else 0,
        "generated_at": generated_at,
        "stale": bool(stale),
        "truncated": bool(meta.get("truncated")) if digest_matches else False,
        "source": meta.get("source") if digest_matches else None,
        "last_error": (meta.get("last_error") or "") if digest_matches else "",
        "last_attempt": meta.get("last_attempt") if digest_matches else None,
    }


# ------------------------------------------------------------ fetch helpers


def _fetch(url, max_bytes, timeout=None):
    """Bounded GET: hard byte cap plus a per-request timeout."""

    import urllib.request

    if timeout is None:
        timeout = REPO_INDEX_HTTP_TIMEOUT

    lowered = url.lower()
    if not lowered.startswith(("http://", "https://")):
        raise RepoIndexError(f"unsupported URL scheme in '{url}'")
    request = urllib.request.Request(  # nosec B310 - admin-configured http(s)
        url,
        headers={
            "User-Agent": "pkgmgr-repo-index/1.0",
            "Accept-Encoding": "identity",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:  # nosec B310
            return read_bounded(response, max_bytes)
    except DownloadTooLarge as exc:
        raise RepoIndexError(f"{url}: {exc}") from exc
    except RepoIndexError:
        raise
    except Exception as exc:  # URLError, HTTPError, socket.timeout, ssl
        raise RepoIndexError(f"{url}: {exc}") from exc


def _gzip_chunks(data, max_unpacked=None):
    """Yield decompressed chunks, refusing to exceed ``max_unpacked`` bytes."""

    if max_unpacked is None:
        max_unpacked = REPO_INDEX_MAX_UNPACKED_BYTES
    total = 0
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as handle:
            while True:
                chunk = handle.read(GZIP_CHUNK_BYTES)
                if not chunk:
                    return
                total += len(chunk)
                if total > max_unpacked:
                    raise RepoIndexError(
                        f"decompressed payload exceeds the {max_unpacked}-byte limit"
                    )
                yield chunk
    except RepoIndexError:
        raise
    except (OSError, EOFError) as exc:
        raise RepoIndexError(f"corrupt gzip payload: {exc}") from exc


def _gunzip_bounded(data, max_unpacked=None):
    return b"".join(_gzip_chunks(data, max_unpacked=max_unpacked))


def _maybe_gunzip(data, max_unpacked=None):
    if data[:2] != b"\x1f\x8b":
        return data
    return _gunzip_bounded(data, max_unpacked=max_unpacked)


def _text_lines(chunks):
    """Yield decoded lines from a chunk iterator without buffering everything."""

    pending = b""
    for chunk in chunks:
        pending += chunk
        while True:
            index = pending.find(b"\n")
            if index < 0:
                break
            yield pending[:index].decode("utf-8", errors="replace").rstrip("\r")
            pending = pending[index + 1 :]
    if pending:
        yield pending.decode("utf-8", errors="replace").rstrip("\r")


def _summary(text):
    return (text or "").strip()[:SUMMARY_MAX_CHARS]


def _clean_identifier(value):
    value = (value or "").strip()
    if not value or len(value) > 200:
        return ""
    if not PACKAGE_NAME_RE.match(value) or not is_safe_token(value):
        return ""
    return value


class _ChunkReader(io.RawIOBase):
    """Minimal ``read``-only stream over a chunk iterator for ``iterparse``."""

    def __init__(self, chunks):
        self._chunks = iter(chunks)
        self._buffer = b""
        self._done = False

    def readable(self):  # pragma: no cover - trivial
        return True

    def read(self, size=-1):
        if size is None or size < 1:
            size = 65536
        while len(self._buffer) < size and not self._done:
            try:
                self._buffer += next(self._chunks)
            except StopIteration:
                self._done = True
        data, self._buffer = self._buffer[:size], self._buffer[size:]
        return data


# -------------------------------------------------------------- the readers
# Each reader returns ``(entries, source_url, truncated)`` where entries is a
# list of ``[identifier, version, summary]``.


def _read_apt(repo):
    base = repo.url.rstrip("/")
    suite = (repo.suite or "").strip().strip("/")
    components = [
        part for part in re.split(r"[\s,]+", (repo.components or "").strip()) if part
    ] or ["main"]
    urls = []
    for component in components:
        for arch in APT_ARCHES:
            for filename in APT_FILENAMES:
                urls.append(
                    f"{base}/dists/{suite}/{component}/binary-{arch}/{filename}"
                )
    entries = []
    seen = set()
    sources = []
    failures = []
    truncated = False
    for url in urls[:REPO_INDEX_MAX_URLS]:
        if len(entries) >= REPO_INDEX_MAX_ENTRIES:
            truncated = True
            break
        try:
            payload = _fetch(url, REPO_INDEX_MAX_DOWNLOAD_BYTES)
            parsed, hit_limit = _parse_apt_packages(payload)
        except RepoIndexError as exc:
            failures.append(str(exc)[:300])
            continue
        if not parsed:
            failures.append(f"{url}: no Package stanzas found")
            continue
        sources.append(url)
        truncated = truncated or hit_limit
        for entry in parsed:
            if entry[0] in seen:
                continue
            seen.add(entry[0])
            entries.append(entry)
            if len(entries) >= REPO_INDEX_MAX_ENTRIES:
                truncated = True
                break
    if not entries:
        detail = failures[0] if failures else "no Packages file could be read"
        raise RepoIndexError(
            f"apt index not readable for {base}/dists/{suite} "
            f"({len(urls[:REPO_INDEX_MAX_URLS])} URL(s) tried): {detail}"
        )
    return entries, ", ".join(sources), truncated


def _parse_apt_packages(payload):
    if payload[:2] == b"\x1f\x8b":
        chunks = _gzip_chunks(payload)
    else:
        chunks = (payload[index : index + GZIP_CHUNK_BYTES]
                  for index in range(0, len(payload), GZIP_CHUNK_BYTES))
    entries = []
    current = {}
    truncated = False
    for line in _text_lines(chunks):
        if not line.strip():
            _flush_apt_stanza(current, entries)
            current = {}
            if len(entries) >= REPO_INDEX_MAX_ENTRIES:
                truncated = True
                break
            continue
        if line.startswith((" ", "\t")):
            # Continuation line (e.g. the long Description body).
            continue
        key, separator, value = line.partition(":")
        if not separator:
            continue
        key = key.strip().lower()
        if key not in ("package", "version", "description"):
            continue
        if current.get(key):
            continue
        current[key] = value.strip()
    else:
        _flush_apt_stanza(current, entries)
    return entries, truncated


def _flush_apt_stanza(current, entries):
    identifier = _clean_identifier(current.get("package"))
    if not identifier:
        return
    entries.append(
        [identifier, _summary(current.get("version")), _summary(current.get("description"))]
    )


def _read_dnf(repo):
    base = repo.url.rstrip("/")
    repomd_url = f"{base}/repodata/repomd.xml"
    repomd = _fetch(repomd_url, REPO_INDEX_MAX_META_BYTES)
    hrefs = _dnf_primary_hrefs(repomd)
    if not hrefs:
        raise RepoIndexError(
            f"{repomd_url}: no gzip/plain 'primary' data file listed "
            "(only gzip and uncompressed primary metadata is read)"
        )
    failures = []
    for href in hrefs[:REPO_INDEX_MAX_URLS]:
        url = href if href.lower().startswith(("http://", "https://")) else f"{base}/{href.lstrip('/')}"
        try:
            payload = _fetch(url, REPO_INDEX_MAX_DOWNLOAD_BYTES)
            entries, truncated = _parse_dnf_primary(payload)
        except RepoIndexError as exc:
            failures.append(str(exc))
            continue
        if not entries:
            failures.append(f"{url}: no package entries found")
            continue
        return entries, url, truncated
    raise RepoIndexError(
        f"dnf primary metadata not readable for {base}: "
        + (failures[0] if failures else "no usable primary data file")
    )


def _dnf_primary_hrefs(repomd):
    from xml.etree import ElementTree

    try:
        root = ElementTree.fromstring(repomd)
    except ElementTree.ParseError as exc:
        raise RepoIndexError(f"repomd.xml is not valid XML: {exc}") from exc
    hrefs = []
    for element in root.iter():
        tag = element.tag.rsplit("}", 1)[-1]
        if tag != "data":
            continue
        if (element.get("type") or "").lower() != "primary":
            continue
        for child in element.iter():
            if child.tag.rsplit("}", 1)[-1] != "location":
                continue
            href = child.get("href") or ""
            lowered = href.lower()
            if lowered.endswith(DNF_PRIMARY_SUFFIXES) or lowered.endswith(".xml"):
                hrefs.append(href)
    return hrefs


def _parse_dnf_primary(payload):
    from xml.etree import ElementTree

    data = _maybe_gunzip(payload)
    entries = []
    seen = set()
    truncated = False
    element_tree = ElementTree.iterparse(
        io.BytesIO(data), events=("end",)
    )
    try:
        for _event, element in element_tree:
            if element.tag.rsplit("}", 1)[-1] != "package":
                continue
            name = ""
            version = ""
            summary = ""
            for child in element:
                tag = child.tag.rsplit("}", 1)[-1]
                if tag == "name":
                    name = (child.text or "").strip()
                elif tag == "version":
                    epoch = (child.get("epoch") or "0").strip()
                    pieces = [
                        (child.get("ver") or "").strip(),
                        (child.get("rel") or "").strip(),
                    ]
                    version = "-".join(part for part in pieces if part)
                    if epoch not in ("", "0") and version:
                        version = f"{epoch}:{version}"
                elif tag == "summary":
                    summary = _summary(child.text)
            element.clear()
            identifier = _clean_identifier(name)
            if identifier and identifier not in seen:
                seen.add(identifier)
                entries.append([identifier, version, summary])
            if len(entries) >= REPO_INDEX_MAX_ENTRIES:
                truncated = True
                break
    except ElementTree.ParseError as exc:
        raise RepoIndexError(f"primary metadata is not valid XML: {exc}") from exc
    return entries, truncated


def _read_pacman(repo):
    base = repo.url.rstrip("/")
    candidates = []
    if base.lower().endswith((".db", ".db.tar.gz", ".tar.gz", ".tar")):
        candidates.append(base)
    for stem in {_path_stem(base), (repo.name or "").strip()}:
        if not stem:
            continue
        candidates.append(f"{base}/{stem}.db.tar.gz")
        candidates.append(f"{base}/{stem}.db")
    failures = []
    for url in candidates[:REPO_INDEX_MAX_URLS]:
        try:
            payload = _fetch(url, REPO_INDEX_MAX_DOWNLOAD_BYTES)
            entries, truncated = _parse_pacman_db(payload)
        except RepoIndexError as exc:
            failures.append(str(exc))
            continue
        if not entries:
            failures.append(f"{url}: no package desc entries found")
            continue
        return entries, url, truncated
    raise RepoIndexError(
        "pacman database not readable for "
        f"{base} ({len(candidates[:REPO_INDEX_MAX_URLS])} URL(s) tried): "
        + (failures[0] if failures else "no candidate .db.tar.gz")
    )


def _path_stem(url):
    tail = url.rstrip("/").rsplit("/", 1)[-1]
    for suffix in (".db.tar.gz", ".db", ".tar.gz", ".tar"):
        if tail.lower().endswith(suffix):
            tail = tail[: -len(suffix)]
            break
    return tail if tail and PACKAGE_NAME_RE.match(tail) else ""


def _parse_pacman_db(payload):
    import tarfile

    mode = "r:gz" if payload[:2] == b"\x1f\x8b" else "r:"
    entries = []
    seen = set()
    truncated = False
    try:
        with tarfile.open(fileobj=io.BytesIO(payload), mode=mode) as archive:
            for member in archive:
                if len(entries) >= REPO_INDEX_MAX_ENTRIES:
                    truncated = True
                    break
                if not member.isfile() or not member.name.endswith("/desc"):
                    continue
                handle = archive.extractfile(member)
                if handle is None:
                    continue
                # Bounded read per member: a hostile archive cannot make us
                # allocate a whole (possibly huge) member.
                text = handle.read(PACMAN_DESC_MAX_BYTES).decode(
                    "utf-8", errors="replace"
                )
                parsed = _parse_pacman_desc(text)
                if not parsed or parsed[0] in seen:
                    continue
                seen.add(parsed[0])
                entries.append(parsed)
    except (tarfile.TarError, OSError, EOFError) as exc:
        raise RepoIndexError(f"pacman database is not a readable tar archive: {exc}") from exc
    return entries, truncated


def _parse_pacman_desc(text):
    fields = {}
    key = None
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("%") and stripped.endswith("%"):
            key = stripped.strip("%").lower()
            fields.setdefault(key, [])
            continue
        if key and stripped:
            fields[key].append(stripped)
    identifier = _clean_identifier((fields.get("name") or [""])[0])
    if not identifier:
        return None
    return [
        identifier,
        _summary((fields.get("version") or [""])[0]),
        _summary(" ".join(fields.get("desc") or [])),
    ]


def _read_winget(repo):
    base = repo.url.rstrip("/")
    candidates = [base] if base.lower().endswith(".json") else []
    candidates += [f"{base}{suffix}" for suffix in WINGET_INDEX_SUFFIXES]
    failures = []
    for url in candidates[:REPO_INDEX_MAX_URLS]:
        try:
            payload = _fetch(url, REPO_INDEX_MAX_META_BYTES)
            entries = _parse_winget_index(payload)
        except RepoIndexError as exc:
            failures.append(str(exc))
            continue
        if not entries:
            failures.append(f"{url}: no package identifiers in the JSON document")
            continue
        return entries, url, len(entries) >= REPO_INDEX_MAX_ENTRIES
    raise RepoIndexError(
        f"winget repository '{base}' does not expose a JSON package index "
        f"(tried {len(candidates[:REPO_INDEX_MAX_URLS])} URL(s)); only custom "
        "REST sources with an index document are searchable"
        + (f": {failures[0]}" if failures else "")
    )


def _parse_winget_index(payload):
    try:
        document = json.loads(payload.decode("utf-8", errors="replace"))
    except ValueError as exc:
        raise RepoIndexError(f"winget index is not valid JSON: {exc}") from exc
    rows = document.get("data") if isinstance(document, dict) else document
    if isinstance(rows, dict):
        rows = rows.get("results")
    if not isinstance(rows, list):
        raise RepoIndexError("winget index JSON is not a list of packages")
    entries = []
    seen = set()
    for row in rows:
        if not isinstance(row, dict):
            continue
        identifier = _clean_identifier(
            row.get("PackageIdentifier")
            or row.get("PackageId")
            or row.get("Id")
            or row.get("id")
            or ""
        )
        if not identifier or identifier in seen:
            continue
        seen.add(identifier)
        entries.append(
            [
                identifier,
                _summary(row.get("Version") or row.get("version") or ""),
                _summary(row.get("Name") or row.get("name") or ""),
            ]
        )
        if len(entries) >= REPO_INDEX_MAX_ENTRIES:
            break
    return entries


READERS = {
    "apt": _read_apt,
    "dnf": _read_dnf,
    "pacman": _read_pacman,
    "winget": _read_winget,
}


# ------------------------------------------------------------------ refresh


def _now_iso(now=None):
    return (now or timezone.now()).isoformat()


def _write_failure_meta(repo, error, now=None):
    """Record a failed attempt without touching a still-usable index.

    A previously good index keeps its ``generated_at``/``entry_count`` (so the
    search keeps serving it, visibly stale) and the error is recorded next to
    it.  A failure for a *changed* repository definition drops the old numbers
    instead of pretending the previous index describes the new URL.
    """

    previous = load_meta(repo)
    digest = definition_digest(repo)
    usable = bool(previous) and previous.get("digest") == digest
    payload = {
        "version": INDEX_VERSION,
        "repo_id": repo.id,
        "name": repo.name,
        "manager": repo.manager,
        "digest": digest,
        "source": previous.get("source") if usable else None,
        "generated_at": previous.get("generated_at") if usable else None,
        "entry_count": (previous.get("entry_count") or 0) if usable else 0,
        "truncated": bool(previous.get("truncated")) if usable else False,
        "ok": bool(previous.get("ok")) if usable else False,
        "last_attempt": _now_iso(now),
        "last_error": (error or "")[:500],
    }
    try:
        atomic_write_json(meta_path(repo.id), payload)
    except OSError:
        logger.exception("pkgmgr: cannot record repository index failure")


def _write_success(repo, entries, source, truncated, now=None):
    digest = definition_digest(repo)
    generated_at = _now_iso(now)
    atomic_write_json(
        index_path(repo.id),
        {
            "version": INDEX_VERSION,
            "repo_id": repo.id,
            "digest": digest,
            "source": source,
            "generated_at": generated_at,
            "truncated": bool(truncated),
            "entries": entries,
        },
    )
    atomic_write_json(
        meta_path(repo.id),
        {
            "version": INDEX_VERSION,
            "repo_id": repo.id,
            "name": repo.name,
            "manager": repo.manager,
            "digest": digest,
            "source": source,
            "generated_at": generated_at,
            "entry_count": len(entries),
            "truncated": bool(truncated),
            "ok": True,
            "last_attempt": generated_at,
            "last_error": "",
        },
    )


def refresh_repository_index(repo, force=False, now=None):
    """Rebuild one repository index, never raising for that repository."""

    result = {
        "repo_id": getattr(repo, "id", None),
        "name": getattr(repo, "name", ""),
        "manager": getattr(repo, "manager", ""),
        "ok": False,
        "status": "failed",
        "entry_count": 0,
        "message": "",
    }
    if not getattr(repo, "enabled", True):
        result.update(status="skipped", message="repository is disabled")
        return result
    searchable, reason = is_searchable(repo)
    if not searchable:
        result.update(
            status="skipped",
            searchable=False,
            message=reason or "repository is not searchable",
        )
        return result
    result["searchable"] = True
    if not force:
        meta = load_meta(repo)
        if meta.get("digest") == definition_digest(repo) and is_fresh(meta, now=now):
            result.update(
                ok=True,
                status="recent",
                entry_count=int(meta.get("entry_count") or 0),
                message="index is recent",
            )
            return result
    path = index_path(repo.id)
    try:
        with index_lock(path):
            if not force:
                meta = load_meta(repo)
                if meta.get("digest") == definition_digest(repo) and is_fresh(
                    meta, now=now
                ):
                    result.update(
                        ok=True,
                        status="recent",
                        entry_count=int(meta.get("entry_count") or 0),
                        message="index is recent",
                    )
                    return result
            reader = _reader_for(repo.manager)
            entries, source, truncated = reader(repo)
            if not entries:
                raise RepoIndexError("the repository returned no package entries")
            _write_success(repo, entries, source, truncated, now=now)
    except IndexLockUnavailable:
        result.update(
            status="busy",
            message="a refresh of this repository is already running",
        )
        return result
    except Exception as exc:
        logger.warning(
            "pkgmgr: repository index refresh failed for %s: %s", repo.name, exc
        )
        _write_failure_meta(repo, str(exc), now=now)
        previous = load_meta(repo)
        result.update(
            status="failed",
            entry_count=int(previous.get("entry_count") or 0),
            message=str(exc) or exc.__class__.__name__,
        )
        return result
    suffix = " (capped)" if truncated else ""
    result.update(
        ok=True,
        status="refreshed",
        entry_count=len(entries),
        source=source,
        message=f"index refreshed: {len(entries)} package(s){suffix}",
    )
    return result


def refresh_repository_indices(repos=None, repo_ids=None, force=False, now=None):
    """Refresh several repositories, isolating every failure.

    Wall-clock and per-run repository counts are bounded so one slow mirror
    cannot keep an API worker busy indefinitely; repositories that were not
    reached report ``status="deferred"``.
    """

    from .models import PkgRepository

    if repos is None:
        queryset = PkgRepository.objects.all()
        if repo_ids is not None:
            queryset = queryset.filter(id__in=repo_ids)
        repos = list(queryset.order_by("name"))
    else:
        repos = list(repos)
    deadline = time.monotonic() + REPO_INDEX_REFRESH_BUDGET_SECONDS
    results = []
    started = 0
    for repo in repos:
        if started >= REPO_INDEX_MAX_REPOS_PER_RUN:
            results.append(
                {
                    "repo_id": repo.id,
                    "name": repo.name,
                    "manager": repo.manager,
                    "ok": False,
                    "status": "deferred",
                    "entry_count": 0,
                    "message": (
                        "not attempted: this run already refreshed "
                        f"{REPO_INDEX_MAX_REPOS_PER_RUN} repositories"
                    ),
                }
            )
            continue
        if started and time.monotonic() > deadline:
            results.append(
                {
                    "repo_id": repo.id,
                    "name": repo.name,
                    "manager": repo.manager,
                    "ok": False,
                    "status": "deferred",
                    "entry_count": 0,
                    "message": (
                        "not attempted: the refresh run reached its "
                        f"{REPO_INDEX_REFRESH_BUDGET_SECONDS}s budget"
                    ),
                }
            )
            continue
        started += 1
        results.append(refresh_repository_index(repo, force=force, now=now))
    return results


def refresh_summary(results):
    """Aggregate per-repository results for the API response."""

    refreshed = [row for row in results if row.get("status") == "refreshed"]
    recent = [row for row in results if row.get("status") == "recent"]
    skipped = [row for row in results if row.get("status") == "skipped"]
    failed = [
        row for row in results if row.get("status") in ("failed", "busy", "deferred")
    ]
    return {
        "results": results,
        "refreshed": len(refreshed),
        "recent": len(recent),
        "skipped": len(skipped),
        "failed": len(failed),
        "ok": not failed,
    }


# ------------------------------------------------------------------- search


def search_repository_entries(manager, query, limit=SEARCH_RESULT_LIMIT):
    """Return ``(entries, statuses)`` for the repositories of *manager*.

    Only cached index files are read: a search never performs network I/O.
    Each entry carries the repository it came from so the console can label
    the hit and warn that the client must know the repository too.
    """

    from .models import PkgRepository

    manager = (manager or "").strip().lower()
    needle = (query or "").strip().lower()
    entries = []
    statuses = []
    if not manager or not needle:
        return entries, statuses
    try:
        repos = list(PkgRepository.objects.filter(manager=manager).order_by("name"))
    except Exception:  # pragma: no cover - database not available
        logger.exception("pkgmgr: cannot list repositories for search")
        return entries, statuses
    for repo in repos:
        status = repository_index_status(repo)
        status["hits"] = 0
        statuses.append(status)
        if not repo.enabled or not status["searchable"] or not status["indexed"]:
            continue
        try:
            index = load_index(repo)
        except Exception:  # pragma: no cover - defensive
            logger.exception("pkgmgr: cannot read repository index for %s", repo.name)
            index = None
        if not index:
            status["indexed"] = False
            status["reason"] = (
                "the cached index is unreadable; refresh the repository index"
            )
            continue
        for row in index.get("entries") or []:
            if len(entries) >= limit:
                return entries, statuses
            if not isinstance(row, list) or not row:
                continue
            identifier = str(row[0])
            name = identifier
            summary = str(row[2]) if len(row) > 2 and row[2] else ""
            if needle not in identifier.lower() and needle not in summary.lower():
                continue
            status["hits"] += 1
            entries.append(
                {
                    "PackageIdentifier": identifier,
                    "Name": name,
                    "Version": str(row[1]) if len(row) > 1 and row[1] else "",
                    "Publisher": repo.name,
                    # Distinguishable source, plus the repo identity the UI
                    # needs for its "the client must know this repository"
                    # hint.  Existing keys above are unchanged.
                    "Source": repo.name,
                    "Repository": repo.id,
                    "RepositoryName": repo.name,
                    "RepositoryManager": repo.manager,
                    "Comment": summary,
                }
            )
    return entries, statuses


def repository_statuses_for(manager):
    """Status of every repository of *manager* (for the search response)."""

    from .models import PkgRepository

    manager = (manager or "").strip().lower()
    try:
        repos = list(PkgRepository.objects.filter(manager=manager).order_by("name"))
    except Exception:  # pragma: no cover
        logger.exception("pkgmgr: cannot list repositories for status")
        return []
    return [repository_index_status(repo) for repo in repos]
