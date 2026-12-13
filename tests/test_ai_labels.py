"""AI verdicts recorded as training data for the combiner."""

import json
from datetime import datetime

from inbox_reaper import ai_labels
from inbox_reaper.state import Decision, Email, EmailDecision, FilterReason


def decision(
    uid: str, verdict: Decision, confidence: float, reason=FilterReason.AI_CLASSIFIED
):
    email = Email(
        uid=uid,
        subject="s",
        sender="a@b.c",
        body="secret body",
        date=datetime(2015, 1, 1),
    )
    return EmailDecision(
        email=email,
        decision=verdict,
        reason=reason,
        confidence=confidence,
        ai_model="claude-sonnet-5-5",
    )


def test_records_verdicts_with_features_and_no_text(tmp_path):
    path = str(tmp_path / "ai-labels.jsonl")
    ai_labels.record(
        path, decision("1", Decision.DELETE, 0.95), {"f": 1.0}, "keep_or_delete"
    )
    ai_labels.record(
        path, decision("2", Decision.KEEP, 0.0), {"f": 0.0}, "keep_or_delete"
    )  # failed
    ai_labels.record(
        path,
        decision("3", Decision.KEEP, 1.0, FilterReason.COMBINER),
        {},
        "keep_or_delete",
    )
    text = (tmp_path / "ai-labels.jsonl").read_text()
    rows = [json.loads(line) for line in text.splitlines()]
    assert [r["uid"] for r in rows] == ["1"]
    assert rows[0]["features"] == {"f": 1.0}
    assert "secret body" not in text


def test_loads_only_sure_answers_to_the_right_question(tmp_path):
    path = str(tmp_path / "ai-labels.jsonl")
    ai_labels.record(
        path, decision("1", Decision.DELETE, 0.95), {"f": 1.0}, "keep_or_delete"
    )
    ai_labels.record(
        path, decision("2", Decision.DELETE, 0.8), {"f": 1.0}, "keep_or_delete"
    )  # unsure
    ai_labels.record(
        path, decision("3", Decision.DELETE, 0.99), {"f": 1.0}, "marketing"
    )  # old question
    ai_labels.record(
        path, decision("4", Decision.KEEP, 0.97), {"f": 0.0}, "keep_or_delete"
    )
    ai_labels.record(
        path, decision("4", Decision.DELETE, 0.96), {"f": 1.0}, "keep_or_delete"
    )  # newer
    ai_labels.record(
        path, decision("5", Decision.KEEP, 0.99), {"f": 0.0}, "keep_or_delete"
    )
    with (tmp_path / "ai-labels.jsonl").open("a") as f:
        f.write('{"uid": "6", "lab')  # torn line
    examples = ai_labels.load(path, exclude={"5"})  # 5 has a hand label
    assert [(e.label, e.strict, e.weight) for e in examples] == [
        (Decision.DELETE, False, ai_labels.AI_WEIGHT),
        (Decision.DELETE, False, ai_labels.AI_WEIGHT),
    ]


def test_missing_file_is_no_examples(tmp_path):
    assert ai_labels.load(tmp_path / "none.jsonl") == []
    assert ai_labels.load(None) == []
