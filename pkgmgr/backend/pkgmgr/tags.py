"""Administrative-data tags.

A **tag** in OCS is not an asset group: it is the value of the special
administrative-data field ``TAG`` that the v2 server used to keep per machine
and that the v3 legacy import brings over as an ordinary
``accountinfo.AccountinfoConfig`` named ``TAG``.  An **asset group** is a
separate object (``asset.AssetGroup``, static or dynamic) with its own members.

PkgMgr used to call asset groups "tags", which is wrong for both: an operator
who selects a tag means "every machine carrying this tag value", and an
operator who selects an asset group means "the members of this group".  This
module is the single place that knows how to read tag values, so the deploy
dialog, the automation scope and the repository rollout all resolve a tag the
same way.

The stored shape is ``AccountinfoData.accountdata = {str(config_id): value}``
for objects whose ``object_slug`` is ``inventory_base.inventorybase``.  A value
may carry several tags (comma / semicolon separated, or ``&&&``-joined for
checkbox fields), so matching splits the stored value the same way.
"""

import re

# same slug the core accountinfo services use for assets
ASSET_SLUG = "inventory_base.inventorybase"

# the administrative-data field the v2 server called TAG
TAG_CONFIG_NAME = "TAG"

# a tag value is a short label; anything longer is not a tag and is not
# accepted from the API either
MAX_TAG_LENGTH = 100
# depth guard for the per-asset scan: a fleet-wide tag list is bounded anyway,
# but the scan must never be unbounded work
MAX_TAG_SCAN_ROWS = 50000

_SEPARATORS = re.compile(r"\s*(?:&&&|[,;])\s*")


def split_tags(raw):
    """Return the individual tag values carried by one stored value."""

    if raw is None:
        return []
    if isinstance(raw, (list, tuple)):
        parts = [str(item) for item in raw]
    else:
        parts = _SEPARATORS.split(str(raw))
    tags = []
    for part in parts:
        value = part.strip()
        if value and value.casefold() not in {tag.casefold() for tag in tags}:
            tags.append(value)
    return tags


def tag_config_ids():
    """Ids of every administrative-data field that represents a tag.

    Normally exactly one (``TAG``).  The lookup is by name and case-insensitive
    because the legacy import and hand-made configurations both exist in the
    field, and an empty tuple means "this installation has no tags at all" -
    which is a normal state, not an error.
    """

    from accountinfo.models import AccountinfoConfig

    return tuple(
        AccountinfoConfig.objects.filter(name__iexact=TAG_CONFIG_NAME).values_list(
            "id", flat=True
        )
    )


def asset_tags(asset_ids=None):
    """``{asset_id: [tag, ...]}`` for the requested assets (or the whole fleet).

    Assets without administrative data simply do not appear in the mapping.
    """

    from accountinfo.models import AccountinfoData

    config_ids = tag_config_ids()
    if not config_ids:
        return {}
    keys = {str(config_id) for config_id in config_ids}
    rows = AccountinfoData.objects.filter(object_slug=ASSET_SLUG)
    if asset_ids is not None:
        rows = rows.filter(object_id__in=list(asset_ids))
    result = {}
    scanned = 0
    for object_id, data in rows.values_list("object_id", "accountdata").iterator(
        chunk_size=2000
    ):
        scanned += 1
        if scanned > MAX_TAG_SCAN_ROWS:
            break
        if not isinstance(data, dict):
            continue
        tags = []
        for key, value in data.items():
            if str(key) not in keys:
                continue
            for tag in split_tags(value):
                if tag.casefold() not in {existing.casefold() for existing in tags}:
                    tags.append(tag)
        if tags:
            result[object_id] = tags
    return result


def tag_values():
    """Every distinct tag value in the installation, sorted for the picker."""

    seen = {}
    for tags in asset_tags().values():
        for tag in tags:
            seen.setdefault(tag.casefold(), tag)
    return sorted(seen.values(), key=str.casefold)


def assets_for_tags(values):
    """Asset ids carrying any of ``values``, plus the values nobody carries.

    Returns ``(asset_ids, unknown_values)``; the caller decides whether an
    unknown tag is an error (interactive use: yes) or a skip.
    """

    wanted = {str(value).strip().casefold() for value in values if str(value).strip()}
    if not wanted:
        return [], set()
    tags_by_asset = asset_tags()
    matched = []
    found = set()
    for asset_id, tags in tags_by_asset.items():
        folded = {tag.casefold() for tag in tags}
        hits = folded & wanted
        if hits:
            found |= hits
            matched.append(asset_id)
    return sorted(matched), wanted - found


def normalise_tag_values(values):
    """Validate and de-duplicate tag values coming from the API."""

    tags = []
    for value in values or []:
        if not isinstance(value, str):
            raise ValueError("tag targets must be strings")
        clean = value.strip()
        if not clean:
            raise ValueError("tag targets must not be empty")
        if len(clean) > MAX_TAG_LENGTH:
            raise ValueError(f"tag targets are limited to {MAX_TAG_LENGTH} characters")
        if clean.casefold() not in {tag.casefold() for tag in tags}:
            tags.append(clean)
    return tags
