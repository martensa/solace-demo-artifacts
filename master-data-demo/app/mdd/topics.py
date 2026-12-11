"""Solace topic matching, as the broker does it for the UI's views.

A subscription level `*` matches exactly one level, `abc*` one level that
starts with abc, and a last level `>` one or more remaining levels.
"""

from __future__ import annotations

from functools import lru_cache


@lru_cache(maxsize=4096)
def _levels(text: str) -> tuple[str, ...]:
    return tuple(text.split("/"))


def matches(subscription: str, topic: str) -> bool:
    s, t = _levels(subscription), _levels(topic)
    for i, part in enumerate(s):
        if part == ">" and i == len(s) - 1:
            return len(t) > i
        if i >= len(t):
            return False
        if part == "*":
            continue
        if part.endswith("*"):
            if not t[i].startswith(part[:-1]):
                return False
        elif part != t[i]:
            return False
    return len(s) == len(t)


def any_match(subscriptions, topic: str) -> bool:
    return any(matches(s, topic) for s in subscriptions)


def valid_subscription(text: str) -> bool:
    """A subscription the UI accepts: below mdm/ (the demo's ACL profile
    allows nothing else in the shared VPN), levels of [A-Za-z0-9_.-],
    optional `*` at the end of a level, optional `>` as the last level."""
    import re
    if not text or len(text) > 250 or text.startswith("#"):
        return False
    parts = text.split("/")
    if parts[0] != "mdm" or len(parts) < 2:
        return False
    for i, p in enumerate(parts):
        if p == ">" and i == len(parts) - 1:
            continue
        if not re.fullmatch(r"[A-Za-z0-9_.-]*\*?", p) or p == "":
            return False
    return True
