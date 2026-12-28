"""Shared validation for values which eventually reach an agent command line.

Keep this module free of Django imports.  The collector, serializers and the
runner command builder all need exactly the same definition of a safe token;
having three slightly different regular expressions has historically allowed
one entry point to accept what another one rejects.
"""

import re

PACKAGE_ID_MAX_LENGTH = 255
PROCESS_NAME_MAX_LENGTH = 255

# Package IDs and process names intentionally have different contracts.  A
# leading dash can be parsed as an option and a leading tilde can be expanded
# by bash.  Ordinary package tokens contain no slash.  The only slash-bearing
# form is exactly @scope/package, with safe nonempty segments and no '.'/'..'
# segment.  Backslashes and every other absolute/relative path form fail.
_ORDINARY_TOKEN_PATTERN = r"(?![-~/@])(?!\.{1,2}$)[A-Za-z0-9._+:~@-]+"
_SCOPED_TOKEN_PATTERN = (
    r"@(?![-~@/])(?!\.{1,2}(?:/|$))[A-Za-z0-9._+:~@-]+/"
    r"(?![-~@/])(?!\.{1,2}$)[A-Za-z0-9._+:~@-]+"
)
ORDINARY_TOKEN_RE = re.compile(rf"^{_ORDINARY_TOKEN_PATTERN}$")
SCOPED_TOKEN_RE = re.compile(rf"^{_SCOPED_TOKEN_PATTERN}$")
# Authoritative combined package-id expression, including the scoped form.
# Both historical public names reference this exact object.  In particular,
# SAFE_TOKEN_RE must not silently remain an ordinary-only expression while
# is_safe_token() accepts the scoped form through a different regex.
SAFE_ID_RE = re.compile(rf"^(?:{_ORDINARY_TOKEN_PATTERN}|{_SCOPED_TOKEN_PATTERN})$")
SAFE_TOKEN_RE = SAFE_ID_RE

# Process/service names use the conservative common runner subset: no
# whitespace, slash, @, +, :, ~, wildcard, option-like leading dash, or
# leading dot (which also rejects '.' and '..').  This is deliberately
# narrower than package IDs.  Linux, macOS and Windows runners must all use
# this same [A-Za-z0-9_.-]+ contract rather than claiming a broader set.
SAFE_PROCESS_NAME_RE = re.compile(r"^(?![-~.])[A-Za-z0-9_.-]+$")


def is_safe_token(value, max_length=PACKAGE_ID_MAX_LENGTH):
    """Return whether *value* is a non-empty, bounded, single-shell token.

    In particular, do not coerce numbers, booleans, lists or objects to a
    string here.  Coercion makes malformed JSON look valid and can hide a
    client bug (or an agent bug) until a command is built.
    """

    return (
        isinstance(value, str)
        and 0 < len(value) <= max_length
        and SAFE_ID_RE.fullmatch(value) is not None
    )


def validate_package_id(value):
    """Return a valid package id or raise :class:`ValueError`.

    The empty string is deliberately invalid here.  Callers for jobs whose
    ``upgrade_all`` type has no package id handle that case explicitly.
    """

    if not is_safe_token(value, PACKAGE_ID_MAX_LENGTH):
        raise ValueError(
            "package id must be an ordinary safe token or exactly one "
            "@scope/package form (255 chars max); paths, backslashes, dot "
            "segments, and leading -, ~, / or @ are rejected for ordinary IDs"
        )
    return value


def is_safe_process_name(value):
    """Return whether a process/service name is in the runners' safe subset."""

    return (
        isinstance(value, str)
        and 0 < len(value) <= PROCESS_NAME_MAX_LENGTH
        and SAFE_PROCESS_NAME_RE.fullmatch(value) is not None
    )


def validate_process_name(value):
    """Return a valid process/service name or raise :class:`ValueError`."""

    if not is_safe_process_name(value):
        raise ValueError(
            "process/service name must be a string of at most 255 characters "
            "containing only letters, digits and . _ -, with no leading -, ~ or ."
        )
    return value

# ---------------------------------------------------------------- blacklist --
# The UpgradeAll blacklist holds package identifiers which the runners must
# exclude with each provider's native pin/hold/mask mechanism.  Entries go
# into a staged policy file, never onto a command line, so this limit bounds
# the number of provider calls per action rather than the command length.
UPGRADE_BLACKLIST_MAX_ENTRIES = 200


def normalize_upgrade_blacklist(value):
    """Return a de-duplicated, sorted blacklist or raise :class:`ValueError`.

    Entries must be ordinary package identifiers (the same contract as a job's
    package id) because they are handed to provider commands.  Order is not
    significant; the runner treats the list as a set.
    """

    if value is None:
        return []
    if not isinstance(value, (list, tuple)):
        raise ValueError("upgrade blacklist must be a list of package identifiers")
    seen = {}
    for entry in value:
        if not isinstance(entry, str):
            raise ValueError("every blacklist entry must be a string package identifier")
        token = entry.strip()
        if not token:
            raise ValueError("blacklist entries must not be empty")
        if token.casefold() in seen:
            continue
        if not is_safe_token(token, PACKAGE_ID_MAX_LENGTH):
            raise ValueError(
                f"blacklist entry {token[:60]!r} is not a safe package identifier "
                "(255 chars max; no spaces, paths, quotes or leading -, ~, / or @ "
                "unless the exact @scope/package form)"
            )
        seen[token.casefold()] = token
    if len(seen) > UPGRADE_BLACKLIST_MAX_ENTRIES:
        raise ValueError(
            f"upgrade blacklist holds at most {UPGRADE_BLACKLIST_MAX_ENTRIES} entries"
        )
    return sorted(seen.values(), key=str.casefold)
