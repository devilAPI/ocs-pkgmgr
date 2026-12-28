"""File, download and index-storage primitives for the pkgmgr extension.

This module deliberately has no imports from :mod:`views` or
:mod:`services`.  Both of those layers may use these primitives without
creating a service -> view -> service import cycle.
"""

from contextlib import contextmanager
import json
import logging
import mimetypes
import os
from pathlib import Path
import tempfile

logger = logging.getLogger("extensions.pkgmgr")

DEFAULT_MAX_DOWNLOAD_BYTES = 64 * 1024 * 1024
DEFAULT_MAX_HTTP_BYTES = 8 * 1024 * 1024

# FileManager.linked_model is also part of the upload path.  Use a pkgmgr-
# specific value for every new row; generic "DeploymentAction" rows may belong
# to another extension and must never be garbage-collected by our filename
# cleanup.  The DeploymentAction FK and original_file_name are unchanged, so
# the core agent download/STORE contract remains intact.
PKGMGR_FILE_LINKED_MODEL = "PkgMgrDeploymentAction"
FILE_LINKED_MODEL = PKGMGR_FILE_LINKED_MODEL  # concise public alias


class DownloadTooLarge(ValueError):
    """Raised before an unbounded response body can exhaust server memory."""


class IndexLockUnavailable(RuntimeError):
    """Another worker holds the index refresh lock."""


class StorageWriteError(RuntimeError):
    """The core file store rejected a write (usually MEDIA_ROOT permissions).

    Package creation stores the runner script through the core FileManager, so
    an unwritable MEDIA_ROOT aborts the whole job build. The message names the
    directory and the reason instead of leaving an opaque failure behind.
    """


def _save_stored_file(handle, file_name, content):
    """Save *content* into the core file store, naming the cause on failure."""

    try:
        handle.file.save(file_name, content, save=True)
    except OSError as exc:
        from django.conf import settings

        media_root = getattr(settings, "MEDIA_ROOT", "<unset>")
        raise StorageWriteError(
            f"cannot store '{file_name}' in the core file store: {exc}; "
            f"MEDIA_ROOT={media_root} must be writable by the API service user"
        ) from exc
    return handle


def package_dir():
    return Path(__file__).resolve().parent


def store_script(file_name, linked_model=PKGMGR_FILE_LINKED_MODEL):
    """Store one private, pkgmgr-owned copy of a shipped script.

    ``linked_model`` remains as a compatibility keyword for older callers;
    all values map to the pkgmgr marker rather than reopening generic GC.

    Orphan collection deliberately does NOT run here anymore: it belongs to
    the retention cleanup task (see cleanup.cleanup_packages), which uses
    the same one-hour cutoff and ownership marker, so storing a script no
    longer pays a delete query on every job build.
    """

    from django.core.files.base import ContentFile
    from filemanager.models import FileManager

    content = (package_dir() / "scripts" / file_name).read_bytes()
    fm = FileManager.objects.create(
        name=file_name,
        filesize=len(content),
        mimetype=mimetypes.guess_type(file_name)[0] or "application/octet-stream",
        linked_model=PKGMGR_FILE_LINKED_MODEL,
    )
    return _save_stored_file(fm, file_name, ContentFile(content))


def store_content(file_name, content, linked_model=PKGMGR_FILE_LINKED_MODEL):
    """Store generated UTF-8 content in the pkgmgr-owned namespace."""

    from django.core.files.base import ContentFile
    from filemanager.models import FileManager

    raw = content.encode("utf-8") if isinstance(content, str) else bytes(content)
    fm = FileManager.objects.create(
        name=file_name,
        filesize=len(raw),
        mimetype="application/json",
        linked_model=PKGMGR_FILE_LINKED_MODEL,
    )
    return _save_stored_file(fm, file_name, ContentFile(raw))


def read_bounded(response, max_bytes=DEFAULT_MAX_HTTP_BYTES):
    """Read at most *max_bytes* and reject a body one byte larger.

    Reading ``max_bytes + 1`` is intentional: it distinguishes an exactly
    sized valid body from an oversized one without first loading the whole
    response into memory.
    """

    if not isinstance(max_bytes, int) or isinstance(max_bytes, bool) or max_bytes < 1:
        raise ValueError("max_bytes must be a positive integer")
    data = response.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise DownloadTooLarge(f"response exceeds the {max_bytes}-byte limit")
    return data


def download_file(url, dest, timeout, max_bytes=DEFAULT_MAX_DOWNLOAD_BYTES):
    """Download to a temporary sibling and atomically replace ``dest``."""

    import urllib.request

    dest = Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    req = urllib.request.Request(url)  # nosec B310 - fixed/admin-configured URL
    temporary = None
    try:
        with urllib.request.urlopen(req, timeout=timeout) as response:  # nosec B310
            data = read_bounded(response, max_bytes)
        with tempfile.NamedTemporaryFile(
            mode="wb", dir=dest.parent, prefix=dest.name + ".", delete=False
        ) as handle:
            temporary = Path(handle.name)
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, dest)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def atomic_write_bytes(path, data):
    """Atomically replace *path* with *data*, preserving old files on error."""

    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb", dir=path.parent, prefix=path.name + ".", delete=False
        ) as handle:
            temporary = Path(handle.name)
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def atomic_write_text(path, content, encoding="utf-8"):
    atomic_write_bytes(path, content.encode(encoding))


def atomic_write_json(path, value):
    """Serialize before touching the destination, then atomically replace it."""

    payload = json.dumps(value, separators=(",", ":")).encode("utf-8")
    atomic_write_bytes(path, payload)


@contextmanager
def index_lock(path):
    """Serialize refreshes of one index across processes on the same host.

    The lock file is separate from the index, so replacing the index never
    replaces the locked inode.  Locking is non-blocking: a second web worker
    gets an honest "already running" result instead of accumulating workers
    waiting on network I/O.
    """

    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_name(path.name + ".lock")
    with lock_path.open("a+b") as handle:
        try:
            if os.name == "nt":  # pragma: no cover - OCS server is POSIX
                import msvcrt

                handle.seek(0)
                if not handle.read(1):
                    handle.write(b"\0")
                    handle.flush()
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl

                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (BlockingIOError, OSError) as exc:
            raise IndexLockUnavailable(str(exc)) from exc
        try:
            yield
        finally:
            if os.name == "nt":  # pragma: no cover
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


# Private aliases kept while call sites are migrated; new code should use the
# public names above.
_package_dir = package_dir
_store_script = store_script
_store_content = store_content
