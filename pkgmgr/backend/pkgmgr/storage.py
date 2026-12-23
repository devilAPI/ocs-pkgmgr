"""File, download and index-storage primitives for the pkgmgr extension.

This module deliberately has no imports from :mod:`views` or
:mod:`services`.  Both of those layers may use these primitives without
creating a service -> view -> service import cycle.
"""

from contextlib import contextmanager
from datetime import timedelta
import json
import logging
import mimetypes
import os
from pathlib import Path
import tempfile

from django.utils import timezone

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


def package_dir():
    return Path(__file__).resolve().parent


def _collect_orphans(file_name):
    # Imported lazily so index-only users do not need deployment models.
    from deployment.action.models import DeploymentAction
    from filemanager.models import FileManager

    cutoff = timezone.now() - timedelta(hours=1)
    # Deliberately do not include legacy/generic linked_model values: a name
    # match alone is not proof of pkgmgr ownership.
    orphans = FileManager.objects.filter(
        name=file_name,
        linked_model=PKGMGR_FILE_LINKED_MODEL,
        created_at__lt=cutoff,
    ).exclude(id__in=DeploymentAction.objects.values_list("file_id", flat=True))
    deleted, _ = orphans.delete()
    if deleted:
        logger.info("pkgmgr: collected %d orphaned %s file entries", deleted, file_name)


def store_script(file_name, linked_model=PKGMGR_FILE_LINKED_MODEL):
    """Store one private, pkgmgr-owned copy of a shipped script.

    ``linked_model`` remains as a compatibility keyword for older callers;
    all values map to the pkgmgr marker rather than reopening generic GC.
    """

    from django.core.files.base import ContentFile
    from filemanager.models import FileManager

    _collect_orphans(file_name)
    content = (package_dir() / "scripts" / file_name).read_bytes()
    fm = FileManager.objects.create(
        name=file_name,
        filesize=len(content),
        mimetype=mimetypes.guess_type(file_name)[0] or "application/octet-stream",
        linked_model=PKGMGR_FILE_LINKED_MODEL,
    )
    fm.file.save(file_name, ContentFile(content), save=True)
    return fm


def store_content(file_name, content, linked_model=PKGMGR_FILE_LINKED_MODEL):
    """Store generated UTF-8 content in the pkgmgr-owned namespace."""

    from django.core.files.base import ContentFile
    from filemanager.models import FileManager

    raw = content.encode("utf-8") if isinstance(content, str) else bytes(content)
    _collect_orphans(file_name)
    fm = FileManager.objects.create(
        name=file_name,
        filesize=len(raw),
        mimetype="application/json",
        linked_model=PKGMGR_FILE_LINKED_MODEL,
    )
    fm.file.save(file_name, ContentFile(raw), save=True)
    return fm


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
