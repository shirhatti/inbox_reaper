"""List-Unsubscribe links, kept so the review app can show them to you.

The links come from a message's ``List-Unsubscribe`` header (RFC 2369) and
whether it supports one-click unsubscribe from ``List-Unsubscribe-Post``
(RFC 8058). Only ``https:`` and ``mailto:`` links are kept.

inbox-reaper never fetches, POSTs to or mails these addresses itself: the
review app lists them, and unsubscribing stays a click you make. They are
also never part of what is sent to an AI model.
"""

import re
from collections.abc import Iterable
from email.utils import parseaddr
from typing import Any
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, Field

MAX_URL_CHARS = 2048
MAX_LINKS = 4  # per header, and per sender in the list

_BRACKETED = re.compile(r"<([^<>]*)>")


class Unsubscribe(BaseModel):
    """Unsubscribe links from one message's headers."""

    model_config = ConfigDict(frozen=True)

    https: list[str] = Field(default_factory=list)
    mailto: list[str] = Field(default_factory=list)
    # List-Unsubscribe-Post: List-Unsubscribe=One-Click with an https link
    one_click: bool = False


def link_kind(url: str) -> str | None:
    """``"https"`` or ``"mailto"`` for a link worth showing, else None."""
    if not url or len(url) > MAX_URL_CHARS or any(c in url for c in "<>\"'"):
        return None
    try:
        parts = urlsplit(url)
    except ValueError:
        return None
    scheme = parts.scheme.lower()
    if scheme == "https" and parts.hostname:
        return "https"
    if scheme == "mailto" and "@" in parts.path:
        return "mailto"
    return None


def parse_list_unsubscribe(
    value: str | None, post: str | None = None
) -> Unsubscribe | None:
    """Links from a ``List-Unsubscribe`` value, or None if it has none usable.

    Links are ``<...>``-bracketed and comma separated; some senders omit the
    brackets, so a value without any falls back to splitting on commas.
    Whitespace inside a link (left by header folding) is removed.
    """
    if not value:
        return None
    found = _BRACKETED.findall(value) or value.split(",")
    https: list[str] = []
    mailto: list[str] = []
    for raw in found:
        url = "".join(raw.split())
        kind = link_kind(url)
        target = https if kind == "https" else mailto if kind == "mailto" else None
        if target is not None and url not in target and len(target) < MAX_LINKS:
            target.append(url)
    if not https and not mailto:
        return None
    one_click = (
        bool(https)
        and "list-unsubscribe=one-click" in "".join((post or "").split()).lower()
    )
    return Unsubscribe(https=https, mailto=mailto, one_click=one_click)


def report_field(unsub: Unsubscribe | None) -> dict[str, Any] | None:
    """The value stored in a report row's ``unsubscribe`` key."""
    return unsub.model_dump() if unsub else None


def _address(sender: str) -> str:
    name, addr = parseaddr(sender)
    return (addr or name or sender).strip().lower()


def _links(value: Any, kind: str) -> list[str]:
    """Links of ``kind`` from a stored row, re-checked: rows are files on disk."""
    if not isinstance(value, list):
        return []
    return [u for u in value if isinstance(u, str) and link_kind(u) == kind]


def sender_list(rows: Iterable[dict[str, Any]]) -> dict[str, Any]:
    """Per-sender unsubscribe list from report rows (the emails to count).

    Senders are deduplicated by address and sorted by how many of the rows
    came from them. Senders with no usable link are only counted.
    """
    senders: dict[str, dict[str, Any]] = {}
    for row in rows:
        sender = str(row.get("sender") or "")
        entry = senders.setdefault(
            _address(sender),
            {
                "sender": sender,
                "address": _address(sender),
                "count": 0,
                "https": [],
                "mailto": [],
                "one_click": False,
            },
        )
        entry["count"] += 1
        unsub = row.get("unsubscribe")
        if not isinstance(unsub, dict):
            continue
        for kind in ("https", "mailto"):
            for url in _links(unsub.get(kind), kind):
                if url not in entry[kind] and len(entry[kind]) < MAX_LINKS:
                    entry[kind].append(url)
        if unsub.get("one_click") is True and entry["https"]:
            entry["one_click"] = True
    ordered = sorted(senders.values(), key=lambda e: (-e["count"], e["address"]))
    with_links = [e for e in ordered if e["https"] or e["mailto"]]
    return {
        "senders": with_links,
        "without_links": len(ordered) - len(with_links),
        "without_links_emails": sum(
            e["count"] for e in ordered if not (e["https"] or e["mailto"])
        ),
    }
