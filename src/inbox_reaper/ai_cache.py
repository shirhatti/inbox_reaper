"""On-disk cache of AI verdicts, so no model is paid twice for one email.

A verdict is keyed by the model (and, for Claude, the effort) together with
the exact messages it was shown: the same email with the same automated
signals gets the same answer back, whether from an interrupted dry run, the
next batch, or the re-check before a delete. A change to the prompt, the
signals (say, a retrained combiner) or the model is simply a cache miss.

The file is append-only JSONL (one ``{"key", "is_marketing", "confidence", ...}``
per line), written as each verdict arrives, so stopping at any point keeps
everything already paid for. It holds no email text, only hashes.
"""

import hashlib
import json
import logging
import threading
from pathlib import Path
from typing import Any

logger = logging.getLogger(__name__)


def verdict_key(model: str, effort: str | None, messages: list[dict[str, str]]) -> str:
    payload = json.dumps(
        {"model": model, "effort": effort, "messages": messages},
        sort_keys=True,
        ensure_ascii=False,
    )
    return hashlib.sha256(payload.encode()).hexdigest()


class VerdictCache:
    """Thread-safe verdict cache backed by an append-only JSONL file."""

    def __init__(self, path: Path):
        self.path = path
        self._lock = threading.Lock()
        self._entries: dict[str, dict[str, Any]] = {}
        if path.exists():
            for line in path.read_text().splitlines():
                try:
                    row = json.loads(line)
                    key = row.pop("key")
                    if not isinstance(row.get("is_marketing"), bool):
                        continue
                    float(row["confidence"])
                    self._entries[key] = row
                except (ValueError, KeyError, TypeError):
                    continue  # e.g. a line cut short by a crash
        self.hits = 0
        self.misses = 0

    def __len__(self) -> int:
        return len(self._entries)

    def get(self, key: str) -> dict[str, Any] | None:
        with self._lock:
            found = self._entries.get(key)
            if found is None:
                self.misses += 1
            else:
                self.hits += 1
            return found

    def put(self, key: str, entry: dict[str, Any]) -> None:
        """Store a verdict (``is_marketing``, ``confidence`` and, for the
        keep-or-delete question, ``delete``, ``lifetime``, ``category``)."""
        entry = dict(entry)
        with self._lock:
            if key in self._entries:
                return
            self._entries[key] = entry
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with self.path.open("a") as f:
                f.write(json.dumps({"key": key, **entry}) + "\n")


_caches: dict[Path, VerdictCache] = {}
_caches_lock = threading.Lock()


def cache_for(path: str | Path | None) -> VerdictCache | None:
    """The process-wide cache for ``path`` (``None``: no caching)."""
    if not path:
        return None
    resolved = Path(path).expanduser().resolve()
    with _caches_lock:
        if resolved not in _caches:
            _caches[resolved] = VerdictCache(resolved)
            logger.info(
                "AI verdict cache: %s entries in %s", len(_caches[resolved]), resolved
            )
        return _caches[resolved]
