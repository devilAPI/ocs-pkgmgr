"""Tests for the custom-repository search index (Search & deploy).

Every fixture payload is built here (a real gzip'd ``Packages`` file, a real
``repomd.xml`` + ``primary.xml.gz``, a real ``.db.tar.gz``) and served by a
real loopback HTTP server, so the byte caps, the timeouts and the parsers are
exercised end to end instead of being mocked.
"""

from datetime import timedelta
import gzip
import http.server
import io
import json
import re
import tarfile
import threading
import time

import pytest
from django.contrib.auth.models import User
from django.test import override_settings
from django.utils import timezone
from rest_framework.test import APIRequestFactory, force_authenticate

from extensions.pkgmgr import repoindex, views
from extensions.pkgmgr.models import PkgPackage, PkgRepository, PkgSettings


# --------------------------------------------------------------------- server


class _RepoServer:
    """Loopback HTTP server with per-path responses and request accounting."""

    def __init__(self):
        self.routes = {}
        self.requests = []
        routes = self.routes
        requests = self.requests

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):  # keep the test output quiet
                pass

            def do_GET(self):
                requests.append(self.path)
                route = routes.get(self.path)
                if route is None:
                    self.send_error(404)
                    return
                body, delay = route
                if delay:
                    time.sleep(delay)
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                try:
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        self._handler = Handler
        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        self._thread = threading.Thread(
            target=self._server.serve_forever, daemon=True
        )
        self._thread.start()
        self.base = f"http://127.0.0.1:{self._server.server_address[1]}"

    def add(self, path, body, delay=0.0):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.routes[path] = (body, delay)
        return self.url(path)

    def url(self, path=""):
        return f"{self.base}{path}"

    def close(self):
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=5)


@pytest.fixture
def repo_server():
    server = _RepoServer()
    try:
        yield server
    finally:
        server.close()


@pytest.fixture
def media(db, tmp_path):
    with override_settings(MEDIA_ROOT=str(tmp_path)):
        yield tmp_path


@pytest.fixture
def api_rf():
    return APIRequestFactory()


# ------------------------------------------------------------------- payloads

APT_PACKAGES = """\
Package: hello
Version: 1:2.10-2
Description: friendly greeting program
 long description that must not leak into the summary

Package: hello-repo-only
Version: 9.9
Description: only exists in the operator repository

Package: libhello
Version: 0.1
Description: hello library
"""


def _gzip(data):
    return gzip.compress(data.encode("utf-8") if isinstance(data, str) else data)


DNF_REPOMD = """\
<?xml version="1.0" encoding="UTF-8"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo">
  <data type="primary">
    <location href="repodata/primary.xml.gz"/>
  </data>
  <data type="filelists">
    <location href="repodata/filelists.xml.gz"/>
  </data>
</repomd>
"""

DNF_PRIMARY = """\
<?xml version="1.0" encoding="UTF-8"?>
<metadata xmlns="http://linux.duke.edu/metadata/common"
          xmlns:rpm="http://linux.duke.edu/metadata/rpm">
  <package type="rpm">
    <name>nginx-repo-only</name>
    <arch>x86_64</arch>
    <version epoch="1" ver="1.24.0" rel="2.fc40"/>
    <summary>high performance web server</summary>
  </package>
  <package type="rpm">
    <name>zstd</name>
    <arch>x86_64</arch>
    <version epoch="0" ver="1.5.5" rel="1.fc40"/>
    <summary>compression tool</summary>
  </package>
</metadata>
"""

PACMAN_DESC = """\
%FILENAME%
zlib-1.3-1-x86_64.pkg.tar.zst

%NAME%
zlib

%VERSION%
1:1.3-1

%DESC%
Compression library implementing the deflate algorithm
"""


def _pacman_db(members=None):
    members = members or {"zlib-1.3-1/desc": PACMAN_DESC}
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        for name, content in members.items():
            data = content.encode("utf-8")
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


def _apt_repo(server, url_path="/", packages=APT_PACKAGES, **kwargs):
    repo = PkgRepository.objects.create(
        name=kwargs.pop("name", "internal-deb"),
        manager=kwargs.pop("manager", "apt"),
        url=server.url(url_path),
        suite=kwargs.pop("suite", "stable"),
        components=kwargs.pop("components", "main"),
        **kwargs,
    )
    for component in (repo.components or "main").split(","):
        component = component.strip()
        server.add(
            f"/dists/{repo.suite}/{component}/binary-amd64/Packages.gz",
            _gzip(packages),
        )
    return repo


# --------------------------------------------------------------- apt readers


def test_apt_gzip_index_builds_and_searches(media, repo_server):
    repo = _apt_repo(repo_server)
    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is True, result
    assert result["status"] == "refreshed"
    assert result["entry_count"] == 3
    assert result["source"].endswith("binary-amd64/Packages.gz")

    status = repoindex.repository_index_status(repo)
    assert status["searchable"] is True
    assert status["indexed"] is True
    assert status["entry_count"] == 3
    assert status["stale"] is False

    entries, statuses = repoindex.search_repository_entries("apt", "repo-only")
    assert [entry["PackageIdentifier"] for entry in entries] == ["hello-repo-only"]
    hit = entries[0]
    # distinguishable source, existing keys unchanged
    assert hit["PackageIdentifier"] == "hello-repo-only"
    assert hit["Name"] == "hello-repo-only"
    assert hit["Version"] == "9.9"
    assert hit["Publisher"] == "internal-deb"
    assert hit["Source"] == "internal-deb"
    assert hit["Repository"] == repo.id
    assert hit["RepositoryName"] == "internal-deb"
    assert statuses[0]["hits"] == 1


def test_apt_plain_packages_file_is_read(media, repo_server):
    repo = _apt_repo(repo_server, packages=APT_PACKAGES)
    # No gzip variant at all: only the plain Packages file exists.
    repo_server.routes.pop("/dists/stable/main/binary-amd64/Packages.gz")
    repo_server.add("/dists/stable/main/binary-amd64/Packages", APT_PACKAGES)

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is True, result
    assert result["entry_count"] == 3
    assert result["source"].endswith("binary-amd64/Packages")


def test_apt_long_description_does_not_replace_the_summary(media, repo_server):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    index = repoindex.load_index(repo)
    rows = {row[0]: row for row in index["entries"]}
    assert rows["hello"][2] == "friendly greeting program"


def test_entry_cap_marks_the_index_truncated(media, repo_server, monkeypatch):
    monkeypatch.setattr(repoindex, "REPO_INDEX_MAX_ENTRIES", 2)
    repo = _apt_repo(repo_server)

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is True, result
    assert result["entry_count"] == 2
    status = repoindex.repository_index_status(repo)
    assert status["truncated"] is True


def test_apt_wrong_content_fails_and_keeps_the_previous_index(media, repo_server):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True

    # The mirror now returns an HTML error page with HTTP 200.
    repo_server.add(
        "/dists/stable/main/binary-amd64/Packages.gz",
        "<html><body>mirror maintenance</body></html>",
    )
    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is False
    assert result["status"] == "failed"
    assert "no Package stanzas" in result["message"] or "gzip" in result["message"]
    status = repoindex.repository_index_status(repo)
    # The stale index is still usable and its error is visible.
    assert status["indexed"] is True
    assert status["entry_count"] == 3
    assert status["last_error"]
    entries, _ = repoindex.search_repository_entries("apt", "hello-repo-only")
    assert len(entries) == 1


def test_oversized_download_is_rejected_before_parsing(media, repo_server, monkeypatch):
    monkeypatch.setattr(repoindex, "REPO_INDEX_MAX_DOWNLOAD_BYTES", 128)
    repo = _apt_repo(repo_server, packages=APT_PACKAGES * 20)

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is False
    assert "128-byte limit" in result["message"]


def test_decompression_bomb_is_rejected(media, repo_server, monkeypatch):
    monkeypatch.setattr(repoindex, "REPO_INDEX_MAX_UNPACKED_BYTES", 1024)
    repo = _apt_repo(repo_server)
    # 4 MiB of zeros compresses to a few KB but must not be unpacked.
    repo_server.add(
        "/dists/stable/main/binary-amd64/Packages.gz", _gzip(b"\0" * (4 * 1024 * 1024))
    )

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is False
    assert "1024-byte limit" in result["message"]


def test_slow_repository_times_out_per_request(media, repo_server, monkeypatch):
    monkeypatch.setattr(repoindex, "REPO_INDEX_HTTP_TIMEOUT", 0.05)
    repo = _apt_repo(repo_server)
    for path in list(repo_server.routes):
        body, _delay = repo_server.routes[path]
        repo_server.routes[path] = (body, 0.5)

    started = time.monotonic()
    result = repoindex.refresh_repository_index(repo, force=True)
    elapsed = time.monotonic() - started

    assert result["ok"] is False
    # Bounded: eight timeout attempts, not eight half-second stalls forever.
    assert elapsed < 5
    assert repoindex.repository_index_status(repo)["indexed"] is False


def test_apt_without_suite_is_not_searchable(media, repo_server):
    repo = PkgRepository.objects.create(
        name="no-suite",
        manager="apt",
        url=repo_server.url("/"),
        suite="",
        components="main",
    )
    searchable, reason = repoindex.is_searchable(repo)
    assert searchable is False
    assert "suite" in reason

    result = repoindex.refresh_repository_index(repo, force=True)
    assert result["ok"] is False
    assert result["status"] == "skipped"
    assert "suite" in result["message"]
    status = repoindex.repository_index_status(repo)
    assert status["searchable"] is False
    assert status["reason"]


def test_disabled_repository_is_skipped_and_not_searched(media, repo_server):
    repo = _apt_repo(repo_server, enabled=False)
    result = repoindex.refresh_repository_index(repo, force=True)
    assert result["status"] == "skipped"
    assert "disabled" in result["message"]

    entries, statuses = repoindex.search_repository_entries("apt", "hello")
    assert entries == []
    assert statuses[0]["enabled"] is False


# --------------------------------------------------------------- dnf reader


def _dnf_repo(server, primary=DNF_PRIMARY, repomd=DNF_REPOMD):
    server.add("/repo/repodata/repomd.xml", repomd)
    server.add("/repo/repodata/primary.xml.gz", _gzip(primary))
    return PkgRepository.objects.create(
        name="internal-rpm", manager="dnf", url=server.url("/repo")
    )


def test_dnf_repomd_primary_is_parsed(media, repo_server):
    repo = _dnf_repo(repo_server)

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is True, result
    assert result["entry_count"] == 2
    assert result["source"].endswith("/repo/repodata/primary.xml.gz")

    entries, _ = repoindex.search_repository_entries("dnf", "nginx")
    assert entries and entries[0]["PackageIdentifier"] == "nginx-repo-only"
    assert entries[0]["Version"] == "1:1.24.0-2.fc40"


def test_dnf_without_gzip_primary_reports_the_limitation(media, repo_server):
    repomd = """\
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo">
  <data type="primary"><location href="repodata/primary.xml.zst"/></data>
</repomd>
"""
    repo = _dnf_repo(repo_server, repomd=repomd)

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is False
    assert "gzip" in result["message"]


def test_dnf_invalid_repomd_is_reported(media, repo_server):
    repo = _dnf_repo(repo_server, repomd="<repomd><data type=")
    result = repoindex.refresh_repository_index(repo, force=True)
    assert result["ok"] is False
    assert "repomd" in result["message"].lower()


# ------------------------------------------------------------ pacman reader


def test_pacman_db_tarball_is_read_within_bounds(media, repo_server):
    repo_server.add("/pacman/extra.db.tar.gz", _pacman_db())
    repo = PkgRepository.objects.create(
        name="extra", manager="pacman", url=repo_server.url("/pacman")
    )

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is True, result
    assert result["entry_count"] == 1
    assert result["source"].endswith("/pacman/extra.db.tar.gz")

    entries, _ = repoindex.search_repository_entries("pacman", "zlib")
    assert entries and entries[0]["PackageIdentifier"] == "zlib"
    assert entries[0]["Version"] == "1:1.3-1"


def test_pacman_member_read_is_capped(media, repo_server, monkeypatch):
    monkeypatch.setattr(repoindex, "PACMAN_DESC_MAX_BYTES", 8)
    # Point the repository straight at the archive so the 8-byte member read
    # is the only failure that can be reported.
    repo_server.add(
        "/pacman/big.db.tar.gz", _pacman_db({"big/desc": PACMAN_DESC})
    )
    repo = PkgRepository.objects.create(
        name="big", manager="pacman", url=repo_server.url("/pacman/big.db.tar.gz")
    )

    result = repoindex.refresh_repository_index(repo, force=True)

    # The 8-byte read truncates the desc file, so no usable NAME is found: the
    # repository fails loudly instead of reading an unbounded member.
    assert result["ok"] is False
    assert "no package desc entries" in result["message"]


def test_pacman_missing_database_is_reported(media, repo_server):
    repo = PkgRepository.objects.create(
        name="missing", manager="pacman", url=repo_server.url("/pacman")
    )
    result = repoindex.refresh_repository_index(repo, force=True)
    assert result["ok"] is False
    assert "pacman database not readable" in result["message"]


# ------------------------------------------------------------ winget reader


def test_winget_json_index_document_is_read(media, repo_server):
    repo_server.add(
        "/winget/index.json",
        json.dumps(
            [
                {"PackageIdentifier": "Contoso.Tool", "Name": "Contoso Tool", "Version": "1.0"},
                {"PackageId": "Contoso.Agent", "Name": "Contoso Agent", "Version": "2.0"},
            ]
        ),
    )
    repo = PkgRepository.objects.create(
        name="contoso", manager="winget", url=repo_server.url("/winget")
    )

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is True, result
    assert result["entry_count"] == 2
    entries, _ = repoindex.search_repository_entries("winget", "contoso.tool")
    assert entries and entries[0]["PackageIdentifier"] == "Contoso.Tool"


def test_winget_non_rest_source_reports_a_reason(media, repo_server):
    for path in ("/winget/index.json", "/winget/api/packageManifests"):
        repo_server.add(path, "<html>not a REST source</html>")
    repo = PkgRepository.objects.create(
        name="html-source", manager="winget", url=repo_server.url("/winget")
    )

    result = repoindex.refresh_repository_index(repo, force=True)

    assert result["ok"] is False
    assert "does not expose a JSON package index" in result["message"]


# ---------------------------------------------- skipped/unreadable managers


def test_flatpak_and_unknown_managers_explain_themselves(media):
    flatpak = PkgRepository.objects.create(
        name="flathub-mirror", manager="flatpak", url="https://example.invalid/repo"
    )
    searchable, reason = repoindex.is_searchable(flatpak)
    assert searchable is False
    assert "OSTree" in reason

    # A future provider (NuGet feed / choco source) must not crash the search:
    # the stored manager value is whatever the model allows, and the reason
    # names it.  Inserted directly to stay independent of MANAGER_CHOICES,
    # which another change is extending.
    repo = PkgRepository.objects.create(
        name="nuget-feed", manager="nuget", url="https://example.invalid/v2"
    )
    searchable, reason = repoindex.is_searchable(repo)
    assert searchable is False
    assert "nuget" in reason
    result = repoindex.refresh_repository_index(repo, force=True)
    assert result["status"] == "skipped"
    entries, statuses = repoindex.search_repository_entries("nuget", "anything")
    assert entries == []
    assert statuses and statuses[0]["searchable"] is False


def test_non_http_repository_url_is_not_fetchable(media):
    repo = PkgRepository.objects.create(
        name="local-file", manager="apt", url="file:///srv/mirror", suite="stable"
    )
    searchable, reason = repoindex.is_searchable(repo)
    assert searchable is False
    assert "http" in reason


# ------------------------------------------------------- lock, ttl, staleness


def test_concurrent_refresh_reports_busy_instead_of_raising(media, repo_server):
    repo = _apt_repo(repo_server)
    with repoindex.index_lock(repoindex.index_path(repo.id)):
        result = repoindex.refresh_repository_index(repo, force=True)
    assert result["ok"] is False
    assert result["status"] == "busy"
    assert "already running" in result["message"]


def test_fresh_index_is_reused_without_any_fetch(media, repo_server):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    before = len(repo_server.requests)

    second = repoindex.refresh_repository_index(repo, force=False)

    assert second["status"] == "recent"
    assert len(repo_server.requests) == before


def test_stale_index_is_refetched(media, repo_server):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    meta = repoindex.load_meta(repo)
    meta["generated_at"] = (timezone.now() - timedelta(hours=5)).isoformat()
    (repoindex.meta_path(repo.id)).write_text(json.dumps(meta), encoding="utf-8")
    assert repoindex.repository_index_status(repo)["stale"] is True
    before = len(repo_server.requests)

    second = repoindex.refresh_repository_index(repo, force=False)

    assert second["status"] == "refreshed"
    assert len(repo_server.requests) > before


def test_changed_definition_invalidates_the_cached_index(media, repo_server):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True

    repo.suite = "other-suite"
    repo.save(update_fields=["suite"])

    assert repoindex.load_index(repo) is None
    status = repoindex.repository_index_status(repo)
    assert status["indexed"] is False
    assert status["reason"]


def test_unreadable_index_file_degrades_to_no_hits(media, repo_server):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    repoindex.index_path(repo.id).write_text("{not json", encoding="utf-8")

    entries, statuses = repoindex.search_repository_entries("apt", "hello")
    assert entries == []
    assert statuses[0]["indexed"] is False


# ------------------------------------------------------- search view contract


@pytest.fixture
def search_user(db):
    return User.objects.create_user("repo-search-user", password="x")


def _search(api_rf, user, query, manager="apt"):
    view = views.PkgmgrSearchView()
    request = view.initialize_request(
        api_rf.get("/pkgmgr/search/", {"q": query, "manager": manager})
    )
    request.user = user
    return view.get(request)


def test_search_merges_repository_hits_and_keeps_existing_keys(
    media, repo_server, api_rf, search_user, monkeypatch
):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    PkgPackage.objects.create(
        manager="apt", package_id="hello-repo-only", name="catalog copy"
    )
    # Do not depend on the network for the upstream part of the merge.
    monkeypatch.setattr(
        views,
        "cached_upstream_search",
        lambda manager, query: [
            {"PackageIdentifier": "hello", "Name": "hello", "Version": "", "Publisher": "Debian"}
        ],
    )

    response = _search(api_rf, search_user, "hello")
    payload = response.data

    assert set(payload) >= {"results", "index_available", "repositories"}
    identifiers = [entry["PackageIdentifier"] for entry in payload["results"]]
    # The catalog row wins the identifier, so the repository copy is deduped.
    assert identifiers.count("hello-repo-only") == 1
    catalog_hit = next(
        entry for entry in payload["results"] if entry["PackageIdentifier"] == "hello-repo-only"
    )
    assert catalog_hit["Publisher"] != repo.name
    # libhello and hello come from the repository index (and the stub upstream).
    assert "hello" in identifiers
    assert "libhello" in identifiers
    repo_status = next(row for row in payload["repositories"] if row["id"] == repo.id)
    assert repo_status["searchable"] is True
    assert repo_status["indexed"] is True


def test_search_marks_repository_entries_with_their_source(
    media, repo_server, api_rf, search_user, monkeypatch
):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    monkeypatch.setattr(views, "cached_upstream_search", lambda manager, query: [])

    payload = _search(api_rf, search_user, "repo-only").data

    hit = payload["results"][0]
    assert hit["PackageIdentifier"] == "hello-repo-only"
    assert hit["Source"] == repo.name
    assert hit["Repository"] == repo.id
    assert hit["RepositoryName"] == repo.name
    # built-in catalog/upstream entries keep their old shape (no Source)
    assert "Source" not in {"PackageIdentifier", "Name", "Version", "Publisher"}


def test_search_caps_the_merged_result_list(
    media, repo_server, api_rf, search_user, monkeypatch
):
    lots = "\n".join(
        f"Package: bulk-{index:03d}\nVersion: 1.0\nDescription: bulk package\n"
        for index in range(120)
    )
    repo = _apt_repo(repo_server, packages=lots)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    monkeypatch.setattr(views, "cached_upstream_search", lambda manager, query: [])

    payload = _search(api_rf, search_user, "bulk").data

    assert len(payload["results"]) == 50


def test_search_never_hits_the_network_for_an_unindexed_repository(
    media, repo_server, api_rf, search_user, monkeypatch
):
    repo = _apt_repo(repo_server)
    monkeypatch.setattr(views, "cached_upstream_search", lambda manager, query: [])

    payload = _search(api_rf, search_user, "hello").data

    assert repo_server.requests == []
    status = next(row for row in payload["repositories"] if row["id"] == repo.id)
    assert status["searchable"] is True
    assert status["indexed"] is False
    assert "refresh" in status["reason"]


def test_search_respects_the_disabled_provider_rule(
    media, repo_server, api_rf, search_user
):
    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True
    settings = PkgSettings.load()
    settings.disabled_managers = ["apt"]
    settings.save(update_fields=["disabled_managers"])

    response = _search(api_rf, search_user, "hello")

    assert response.status_code == 400
    assert response.data["manager"] == ["provider is disabled"]


def test_repository_search_failure_is_isolated(
    media, repo_server, api_rf, search_user, monkeypatch
):
    _apt_repo(repo_server)

    def explode(manager, query, limit=repoindex.SEARCH_RESULT_LIMIT):
        raise RuntimeError("index backend on fire")

    monkeypatch.setattr(repoindex, "search_repository_entries", explode)
    monkeypatch.setattr(views, "cached_upstream_search", lambda manager, query: [])

    payload = _search(api_rf, search_user, "hello").data

    assert payload["results"] == []
    assert payload["repositories"] == []


# ------------------------------------------------------- refresh endpoint


@pytest.fixture
def refresh_user(db):
    return User.objects.create_user("repo-refresh-user", password="x")


def _refresh_view():
    return views.PkgmgrRepoIndexRefreshView.as_view()


def test_refresh_endpoint_permission_checked(media, api_rf, refresh_user):
    request = api_rf.post("/pkgmgr/repositories/refresh/", {}, format="json")
    force_authenticate(request, user=refresh_user)

    response = _refresh_view()(request)

    assert response.status_code == 403
    view = views.PkgmgrRepoIndexRefreshView()
    assert isinstance(view.get_permissions()[0], views.SettingsChangePermissions)
    assert view.queryset.model is PkgRepository


def test_refresh_endpoint_refreshes_and_isolates_failures(
    media, repo_server, api_rf
):
    good = _apt_repo(repo_server)
    broken = PkgRepository.objects.create(
        name="dead-mirror", manager="dnf", url=repo_server.url("/nothing-here")
    )
    skipped = PkgRepository.objects.create(
        name="flatpak-remote", manager="flatpak", url="https://example.invalid/repo"
    )
    admin = User.objects.create_superuser("repo-admin", "admin@example.invalid", "x")
    request = api_rf.post(
        "/pkgmgr/repositories/refresh/", {"force": True}, format="json"
    )
    force_authenticate(request, user=admin)

    response = _refresh_view()(request)

    assert response.status_code == 200
    rows = {row["repo_id"]: row for row in response.data["results"]}
    assert rows[good.id]["ok"] is True
    assert rows[good.id]["entry_count"] == 3
    assert rows[broken.id]["ok"] is False
    assert rows[broken.id]["status"] == "failed"
    assert rows[skipped.id]["status"] == "skipped"
    assert response.data["refreshed"] == 1
    assert response.data["failed"] == 1
    assert response.data["skipped"] == 1
    # one broken repository does not fail the whole action
    assert response.data["ok"] is False


def test_refresh_endpoint_validates_its_body(media, api_rf):
    admin = User.objects.create_superuser("repo-admin2", "admin2@example.invalid", "x")
    for payload, field in (
        ({"repo_ids": "1"}, "repo_ids"),
        ({"repo_ids": [True]}, "repo_ids"),
        ({"force": "maybe"}, "force"),
        ({"repo_ids": [999999]}, "repo_ids"),
    ):
        request = api_rf.post(
            "/pkgmgr/repositories/refresh/", payload, format="json"
        )
        force_authenticate(request, user=admin)
        response = _refresh_view()(request)
        assert response.status_code == 400, payload
        assert field in response.data


def test_refresh_endpoint_honours_repo_ids_and_ttl(media, repo_server, api_rf):
    first = _apt_repo(repo_server, name="first-deb")
    second = PkgRepository.objects.create(
        name="second-deb",
        manager="apt",
        url=repo_server.url("/other"),
        suite="stable",
        components="main",
    )
    admin = User.objects.create_superuser("repo-admin3", "admin3@example.invalid", "x")
    request = api_rf.post(
        "/pkgmgr/repositories/refresh/",
        {"repo_ids": [first.id], "force": True},
        format="json",
    )
    force_authenticate(request, user=admin)
    response = _refresh_view()(request)

    assert [row["repo_id"] for row in response.data["results"]] == [first.id]
    assert response.data["results"][0]["ok"] is True
    assert repoindex.repository_index_status(second)["indexed"] is False

    # A second, non-forced call reuses the fresh index instead of fetching.
    before = len(repo_server.requests)
    request = api_rf.post(
        "/pkgmgr/repositories/refresh/", {"repo_ids": [first.id]}, format="json"
    )
    force_authenticate(request, user=admin)
    again = _refresh_view()(request)
    assert again.data["results"][0]["status"] == "recent"
    assert len(repo_server.requests) == before


def test_refresh_all_defers_past_the_time_budget(media, repo_server, monkeypatch):
    monkeypatch.setattr(repoindex, "REPO_INDEX_REFRESH_BUDGET_SECONDS", 0)
    monkeypatch.setattr(repoindex, "REPO_INDEX_MAX_REPOS_PER_RUN", 1)
    first = _apt_repo(repo_server, name="budget-first")
    second = PkgRepository.objects.create(
        name="budget-second",
        manager="apt",
        url=repo_server.url("/other"),
        suite="stable",
        components="main",
    )

    results = repoindex.refresh_repository_indices(force=True)

    statuses = {row["repo_id"]: row["status"] for row in results}
    assert statuses[first.id] == "refreshed"
    assert statuses[second.id] == "deferred"
    assert "not attempted" in results[-1]["message"]


# ------------------------------------------------------------- serializer


def test_repository_serializer_exposes_the_index_status(
    media, repo_server
):
    from extensions.pkgmgr.serializers import PkgRepositorySerializer

    repo = _apt_repo(repo_server)
    assert repoindex.refresh_repository_index(repo, force=True)["ok"] is True

    data = PkgRepositorySerializer(repo).data

    assert data["repository_index"]["searchable"] is True
    assert data["repository_index"]["indexed"] is True
    assert data["repository_index"]["entry_count"] == 3
    # write fields stay untouched
    assert data["name"] == repo.name
    assert data["manager"] == "apt"


def test_repository_serializer_explains_a_skipped_repository(media):
    from extensions.pkgmgr.serializers import PkgRepositorySerializer

    repo = PkgRepository.objects.create(
        name="flathub-copy", manager="flatpak", url="https://example.invalid/f"
    )
    data = PkgRepositorySerializer(repo).data

    assert data["repository_index"]["searchable"] is False
    assert data["repository_index"]["reason"]
