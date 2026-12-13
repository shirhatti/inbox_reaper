"""The AI cascade and the verdict cache; every model call is faked."""

import json
from datetime import datetime
from unittest.mock import patch

import pytest

from inbox_reaper import agents, ai_cache
from inbox_reaper.agents import AIClassificationResponse, classify_batch_with_ai
from inbox_reaper.state import Config, Decision, Email

MODELS = ["local", "claude-sonnet-5-5", "claude-opus-5-5"]


def make_email(uid: str) -> Email:
    return Email(
        uid=uid,
        subject=f"Subject {uid}",
        sender="news@shop.example",
        body=f"Body {uid}",
        date=datetime(2026, 1, 1),
    )


def verdict(marketing: bool, confidence: float) -> AIClassificationResponse:
    return AIClassificationResponse(is_marketing=marketing, confidence=confidence)


class FakeModels:
    """Answers per (model, uid); records which emails each model was asked."""

    def __init__(self, answers):
        self.answers = answers  # {model: {uid: verdict | Exception | None}}
        self.asked: dict[str, list[str]] = {}

    def __call__(self, model, emails, config, signals):
        self.asked.setdefault(model, []).extend(e.uid for e in emails)
        return [self.answers[model].get(e.uid) for e in emails]


@pytest.fixture
def config(tmp_path):
    return Config(
        email="me@example.com",
        ai_backend="cascade",
        cascade_models=MODELS,
        escalate_below=0.9,
        ai_cache_path=str(tmp_path / "cache.jsonl"),
    )


def run(config, answers, uids="abc"):
    fake = FakeModels(answers)
    with patch.object(agents, "_uncached_verdicts", fake):
        results = classify_batch_with_ai([make_email(u) for u in uids], config)
    return results, fake.asked


class TestCascade:
    def test_each_model_sees_only_what_the_previous_was_unsure_of(self, config):
        results, asked = run(
            config,
            {
                "local": {
                    "a": verdict(True, 0.95),  # sure: delete
                    "b": verdict(False, 0.6),  # unsure
                    "c": verdict(True, 0.8),  # unsure
                },
                "claude-sonnet-5-5": {
                    "b": verdict(False, 0.97),  # sure: keep
                    "c": verdict(True, 0.85),  # still unsure
                },
                "claude-opus-5-5": {"c": verdict(True, 0.75)},  # last decides
            },
        )
        assert asked == {
            "local": ["a", "b", "c"],
            "claude-sonnet-5-5": ["b", "c"],
            "claude-opus-5-5": ["c"],
        }
        assert [r.decision for r in results] == [
            Decision.DELETE,
            Decision.KEEP,
            Decision.DELETE,  # 0.75 >= ai_confidence_threshold (0.7)
        ]
        assert [r.ai_model for r in results] == MODELS

    def test_a_failed_model_escalates_and_a_failed_last_model_keeps(self, config):
        results, asked = run(
            config,
            {
                "local": {"a": RuntimeError("mlx"), "b": None},
                "claude-sonnet-5-5": {"a": verdict(True, 0.99), "b": None},
                "claude-opus-5-5": {"b": RuntimeError("api")},
            },
            uids="ab",
        )
        assert asked["claude-opus-5-5"] == ["b"]
        assert results[0].decision == Decision.DELETE
        assert results[0].ai_model == "claude-sonnet-5-5"
        assert results[1].decision == Decision.KEEP
        assert results[1].confidence == 0.0

    def test_last_model_low_confidence_marketing_is_kept(self, config):
        results, _ = run(
            config,
            {
                "local": {"a": verdict(True, 0.5)},
                "claude-sonnet-5-5": {"a": verdict(True, 0.5)},
                "claude-opus-5-5": {"a": verdict(True, 0.6)},
            },
            uids="a",
        )
        assert results[0].decision == Decision.KEEP

    def test_single_backends_are_one_step(self, tmp_path):
        claude = Config(
            email="me@example.com",
            ai_backend="claude",
            claude_model="claude-haiku-5-5",
            ai_cache_path=str(tmp_path / "c.jsonl"),
        )
        results, asked = run(
            claude, {"claude-haiku-5-5": {"a": verdict(True, 0.5)}}, uids="a"
        )
        # One model: it decides even when unsure (0.5 < 0.7 keeps)
        assert asked == {"claude-haiku-5-5": ["a"]}
        assert results[0].decision == Decision.KEEP


class TestCache:
    def test_paid_verdicts_are_reused_after_a_restart(self, config):
        answers = {
            "local": {"a": verdict(False, 0.5), "b": verdict(False, 0.95)},
            "claude-sonnet-5-5": {"a": verdict(True, 0.92)},
            "claude-opus-5-5": {},
        }
        first, asked = run(config, answers, uids="ab")
        assert asked == {"local": ["a", "b"], "claude-sonnet-5-5": ["a"]}

        ai_cache._caches.clear()  # as if the server restarted
        again, asked = run(config, answers, uids="ab")
        assert asked == {}  # nothing paid twice
        assert [r.decision for r in again] == [r.decision for r in first]
        assert [r.ai_model for r in again] == [r.ai_model for r in first]

    def test_only_new_emails_are_asked(self, config):
        answers = {
            "local": {u: verdict(False, 0.99) for u in "abcd"},
            "claude-sonnet-5-5": {},
            "claude-opus-5-5": {},
        }
        run(config, answers, uids="ab")
        _, asked = run(config, answers, uids="abcd")
        assert asked == {"local": ["c", "d"]}

    def test_failures_are_not_cached(self, config):
        answers = {
            "local": {"a": RuntimeError("down")},
            "claude-sonnet-5-5": {"a": RuntimeError("down")},
            "claude-opus-5-5": {"a": RuntimeError("down")},
        }
        run(config, answers, uids="a")
        _, asked = run(config, answers, uids="a")
        assert asked == {m: ["a"] for m in MODELS}

    def test_key_depends_on_model_effort_and_prompt(self, config):
        messages = agents.ai_messages(make_email("a"))
        base = ai_cache.verdict_key("claude-opus-5-5", "low", messages)
        assert base == ai_cache.verdict_key("claude-opus-5-5", "low", messages)
        assert base != ai_cache.verdict_key("claude-sonnet-5-5", "low", messages)
        assert base != ai_cache.verdict_key("claude-opus-5-5", "high", messages)
        other = agents.ai_messages(make_email("a"), signals="has unsubscribe")
        assert base != ai_cache.verdict_key("claude-opus-5-5", "low", other)

    def test_file_holds_no_email_text_and_survives_a_torn_line(self, tmp_path):
        path = tmp_path / "cache.jsonl"
        cache = ai_cache.VerdictCache(path)
        cache.put("k1", {"is_marketing": True, "confidence": 0.9})
        with path.open("a") as f:
            f.write('{"key": "k2", "is_mark')  # crash mid-write
        reloaded = ai_cache.VerdictCache(path)
        assert reloaded.get("k1") == {"is_marketing": True, "confidence": 0.9}
        assert reloaded.get("k2") is None
        assert set(json.loads(path.read_text().splitlines()[0])) == {
            "key",
            "is_marketing",
            "confidence",
        }

    def test_no_cache_path_means_no_cache(self, config):
        config = config.model_copy(update={"ai_cache_path": None})
        answers = {"local": {"a": verdict(False, 0.99)}}
        run(config, answers, uids="a")
        _, asked = run(config, answers, uids="a")
        assert asked == {"local": ["a"]}
