"""Database-backed search caching and fixed-window per-user throttling.

The rig's default Django cache is process-local LocMemCache.  These extension
models deliberately use the shared OCS database instead, so completed search
results and throttle counters have the same visibility in every worker.
"""

from datetime import datetime, timedelta, timezone as datetime_timezone
import hashlib
import math

from django.db import transaction
from django.utils import timezone
from rest_framework.throttling import BaseThrottle

from .models import PkgSearchCacheEntry, PkgSearchThrottleEntry

SEARCH_CACHE_TTL_SECONDS = 60
SEARCH_THROTTLE_LIMIT = 10
SEARCH_THROTTLE_WINDOW_SECONDS = 60
SEARCH_CLEANUP_BATCH_SIZE = 100
SEARCH_CLEANUP_MAX_BATCH_SIZE = 1000


def _window_start(now, window_seconds=SEARCH_THROTTLE_WINDOW_SECONDS):
    timestamp = int(now.timestamp())
    start = timestamp - (timestamp % window_seconds)
    return datetime.fromtimestamp(start, tz=datetime_timezone.utc)


def _delete_bounded_batch(queryset, batch_size):
    ids = list(
        queryset.order_by("id").values_list("id", flat=True)[:batch_size]
    )
    if not ids:
        return 0
    deleted, _ = queryset.model.objects.filter(id__in=ids).delete()
    return deleted


def cleanup_expired_search_state(now=None, batch_size=SEARCH_CLEANUP_BATCH_SIZE):
    """Delete at most ``batch_size`` expired rows per model per invocation."""

    if (
        not isinstance(batch_size, int)
        or isinstance(batch_size, bool)
        or not 1 <= batch_size <= SEARCH_CLEANUP_MAX_BATCH_SIZE
    ):
        raise ValueError(
            f"batch_size must be between 1 and {SEARCH_CLEANUP_MAX_BATCH_SIZE}"
        )
    now = now or timezone.now()
    current_window = _window_start(now)
    cache_deleted = _delete_bounded_batch(
        PkgSearchCacheEntry.objects.filter(expires_at__lte=now), batch_size
    )
    throttle_deleted = _delete_bounded_batch(
        PkgSearchThrottleEntry.objects.filter(window_start__lt=current_window),
        batch_size,
    )
    return {"cache": cache_deleted, "throttle": throttle_deleted}


def cached_upstream_search(
    manager,
    query,
    search_fn=None,
    ttl_seconds=SEARCH_CACHE_TTL_SECONDS,
    now=None,
):
    """Return a shared short-TTL result, fetching and storing it on a miss.

    Concurrent misses can still duplicate upstream I/O; this cache shares
    completed results between workers but does not claim request coalescing.
    """

    manager = (manager or "").strip().lower()
    normalized = (query or "").strip().lower()
    if len(normalized) > 200:
        raise ValueError("search query exceeds 200 characters")
    if search_fn is None:
        # Local import avoids a module cycle: services keeps its backwards-
        # compatible wrapper and supplies its upstream_search function.
        from .services import upstream_search as search_fn

    digest = hashlib.sha256(
        f"{manager}\0{normalized}".encode("utf-8")
    ).hexdigest()
    current_time = now or timezone.now()
    entry = PkgSearchCacheEntry.objects.filter(
        key=digest, expires_at__gt=current_time
    ).only("payload").first()
    if entry is not None:
        return entry.payload

    cleanup_expired_search_state(now=current_time)
    value = search_fn(manager, normalized)
    expires_at = (now or timezone.now()) + timedelta(seconds=ttl_seconds)
    PkgSearchCacheEntry.objects.update_or_create(
        key=digest,
        defaults={
            "manager": manager,
            "query": normalized,
            "payload": value,
            "expires_at": expires_at,
        },
    )
    return value


def consume_search_throttle(
    user,
    limit=SEARCH_THROTTLE_LIMIT,
    window_seconds=SEARCH_THROTTLE_WINDOW_SECONDS,
    now=None,
):
    """Atomically consume one request from a user's fixed-window allowance."""

    if not user or not user.is_authenticated:
        return {
            "allowed": False,
            "retry_after": window_seconds,
            "count": 0,
            "window_start": None,
        }
    if limit < 1 or window_seconds < 1:
        raise ValueError("throttle limit and window must be positive")
    now = now or timezone.now()
    window_start = _window_start(now, window_seconds)
    created = False
    with transaction.atomic():
        # PostgreSQL row locks make check+increment one shared operation across
        # workers.  get_or_create also handles two workers creating a new
        # window concurrently through the unique(user, window_start) constraint.
        entry, created = PkgSearchThrottleEntry.objects.select_for_update().get_or_create(
            user=user,
            window_start=window_start,
            defaults={"request_count": 0},
        )
        if entry.request_count >= limit:
            window_end = window_start + timedelta(seconds=window_seconds)
            retry_after = max(1, math.ceil((window_end - now).total_seconds()))
            decision = {
                "allowed": False,
                "retry_after": retry_after,
                "count": entry.request_count,
                "window_start": window_start,
            }
        else:
            entry.request_count += 1
            entry.save(update_fields=["request_count", "updated_at"])
            decision = {
                "allowed": True,
                "retry_after": 0,
                "count": entry.request_count,
                "window_start": window_start,
            }
    if created:
        cleanup_expired_search_state(now=now)
    return decision


class PkgmgrSearchThrottle(BaseThrottle):
    """DRF throttle backed by the shared DB, not Django's LocMem cache."""

    scope = "pkgmgr_search"
    rate = "10/min"
    num_requests = SEARCH_THROTTLE_LIMIT
    duration = SEARCH_THROTTLE_WINDOW_SECONDS

    def get_rate(self):
        return self.rate

    def allow_request(self, request, view):
        decision = consume_search_throttle(
            getattr(request, "user", None),
            limit=self.num_requests,
            window_seconds=self.duration,
        )
        self._retry_after = decision["retry_after"]
        return decision["allowed"]

    def wait(self):
        return getattr(self, "_retry_after", None)
