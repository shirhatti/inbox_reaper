"""AI verdicts kept as training data for the combiner.

Every email the AI decides is appended to ``ai-labels.jsonl`` with its
feature vector (numbers only, no email text) and the verdict, so the
combiner can learn from thousands of paid-for answers instead of only the
hand labels. A later verdict for the same UID replaces an earlier one.
"""

import json
import logging
from pathlib import Path
from typing import Any

from .combiner import TrainingExample
from .features import FeatureVector
from .state import Decision, EmailDecision, FilterReason
from .timeutil import utcnow

logger = logging.getLogger(__name__)

# Only answers to this question match what the hand labels mean
LABEL_QUESTION = "keep_or_delete"
# Only answers the AI was this sure of become training examples
MIN_CONFIDENCE = 0.9
# An AI example counts this much against a hand label (weight 1, or more for
# a keep whose loss was marked annoying or bad)
AI_WEIGHT = 0.25


def record(
    path: str, decision: EmailDecision, features: FeatureVector, question: str
) -> None:
    """Append one AI verdict; failures (confidence 0) are not verdicts."""
    if decision.reason != FilterReason.AI_CLASSIFIED or decision.confidence <= 0:
        return
    row: dict[str, Any] = {
        "uid": decision.email.uid,
        "label": decision.decision.value,
        "confidence": decision.confidence,
        "model": decision.ai_model,
        "question": question,
        "recorded_at": utcnow().isoformat(),
        "features": features,
    }
    try:
        target = Path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("a") as f:
            f.write(json.dumps(row) + "\n")
    except OSError:  # training data is a by-product: never stop the run
        logger.exception("Could not record AI label for email %s", decision.email.uid)


def load(
    path: str | Path | None,
    exclude: set[str] | None = None,
    min_confidence: float = MIN_CONFIDENCE,
) -> list[TrainingExample]:
    """Confident answers to the keep-or-delete question, as training examples.

    ``exclude``: UIDs that have a hand label (the hand label wins).
    """
    if not path or not Path(path).exists():
        return []
    latest: dict[str, dict[str, Any]] = {}
    for line in Path(path).read_text().splitlines():
        try:
            row = json.loads(line)
            latest[str(row["uid"])] = row
        except (ValueError, KeyError, TypeError):
            continue  # e.g. a line cut short by a crash
    return [
        TrainingExample(
            features=row["features"],
            label=Decision(row["label"]),
            weight=AI_WEIGHT,
            strict=False,
        )
        for uid, row in latest.items()
        if row.get("question") == LABEL_QUESTION
        and float(row.get("confidence", 0)) >= min_confidence
        and uid not in (exclude or set())
    ]
