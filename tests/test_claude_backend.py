"""Tests for the Claude API backend; the API client is always mocked."""

from datetime import datetime
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import pytest

from inbox_reaper import claude_backend
from inbox_reaper.agents import (
    AIClassificationResponse,
    KeepOrDeleteResponse,
    classify_batch_with_ai,
    classify_with_ai,
)
from inbox_reaper.state import Config, Decision, Email, FilterReason


def make_email(uid: str) -> Email:
    return Email(
        uid=uid,
        subject=f"Subject {uid}",
        sender="news@shop.example",
        body="Big sale this weekend.",
        date=datetime(2026, 1, 1),
        attachments=[],
    )


CONFIG = Config(email="user@example.com", ai_backend="claude")


def response(parsed: AIClassificationResponse | None, stop_reason: str = "end_turn"):
    return SimpleNamespace(
        stop_reason=stop_reason, parsed_output=parsed, _request_id="req_test"
    )


@pytest.fixture
def client():
    fake = MagicMock()
    with patch.object(claude_backend, "_client", return_value=fake):
        yield fake


def test_confident_marketing_is_deleted(client):
    client.messages.parse.return_value = response(
        AIClassificationResponse(is_marketing=True, confidence=0.95)
    )
    result = classify_with_ai(make_email("1"), CONFIG)
    assert result.decision == Decision.DELETE
    assert result.reason == FilterReason.AI_CLASSIFIED
    assert result.confidence == 0.95


def test_low_confidence_is_kept(client):
    client.messages.parse.return_value = response(
        AIClassificationResponse(is_marketing=True, confidence=0.5)
    )
    assert classify_with_ai(make_email("1"), CONFIG).decision == Decision.KEEP


def test_request_uses_configured_model_effort_and_schema(client):
    client.messages.parse.return_value = response(
        AIClassificationResponse(is_marketing=False, confidence=0.9)
    )
    config = CONFIG.model_copy(
        update={"claude_model": "claude-haiku-5-5", "claude_effort": "medium"}
    )
    classify_with_ai(make_email("1"), config, signals="has an unsubscribe header")

    kwargs = client.messages.parse.call_args.kwargs
    assert kwargs["model"] == "claude-haiku-5-5"
    assert kwargs["output_config"] == {"effort": "medium"}
    assert kwargs["output_format"] is KeepOrDeleteResponse  # the default question
    assert kwargs["system"]
    assert [m["role"] for m in kwargs["messages"]] == ["user"]
    assert "has an unsubscribe header" in kwargs["messages"][0]["content"]


def test_marketing_question_uses_its_own_schema(client):
    client.messages.parse.return_value = response(
        AIClassificationResponse(is_marketing=False, confidence=0.9)
    )
    config = CONFIG.model_copy(update={"ai_question": "marketing"})
    classify_with_ai(make_email("1"), config)
    assert client.messages.parse.call_args.kwargs["output_format"] is (
        AIClassificationResponse
    )


@pytest.mark.parametrize(
    ("delete", "confidence", "expected"),
    [
        (True, 0.95, Decision.DELETE),
        (True, 0.5, Decision.KEEP),
        (False, 0.99, Decision.KEEP),
    ],
)
def test_keep_or_delete_answer_decides(client, delete, confidence, expected):
    client.messages.parse.return_value = response(
        KeepOrDeleteResponse(
            category="notification",
            lifetime="days",
            is_marketing=False,  # not marketing, yet deletable: an old alert
            delete=delete,
            confidence=confidence,
        )
    )
    result = classify_with_ai(make_email("1"), CONFIG)
    assert result.decision == expected


def test_keep_or_delete_prompt_names_the_owner_and_the_age(client):
    client.messages.parse.return_value = response(
        KeepOrDeleteResponse(
            category="record",
            lifetime="forever",
            is_marketing=False,
            delete=False,
            confidence=0.9,
        )
    )
    classify_with_ai(make_email("1"), CONFIG)
    kwargs = client.messages.parse.call_args.kwargs
    assert CONFIG.email in kwargs["system"]
    assert "old)" in kwargs["messages"][0]["content"]  # "Email (... old):"


@pytest.mark.parametrize("stop_reason", ["refusal", "max_tokens"])
def test_refusal_or_cut_off_answer_keeps(client, stop_reason):
    client.messages.parse.return_value = response(
        AIClassificationResponse(is_marketing=True, confidence=0.99), stop_reason
    )
    result = classify_with_ai(make_email("1"), CONFIG)
    assert result.decision == Decision.KEEP
    assert result.confidence == 0.0


def test_api_error_keeps(client):
    client.messages.parse.side_effect = RuntimeError("connection reset")
    assert classify_with_ai(make_email("1"), CONFIG).decision == Decision.KEEP


def test_batch_keeps_order_and_isolates_failures(client):
    def parse(**kwargs):
        content = kwargs["messages"][0]["content"]
        if "Subject b" in content:
            raise RuntimeError("boom")
        return response(AIClassificationResponse(is_marketing=True, confidence=0.9))

    client.messages.parse.side_effect = parse
    emails = [make_email(uid) for uid in "abc"]
    results = classify_batch_with_ai(emails, CONFIG)

    assert [r.email.uid for r in results] == ["a", "b", "c"]
    assert [r.decision for r in results] == [
        Decision.DELETE,
        Decision.KEEP,
        Decision.DELETE,
    ]


def test_mlx_backend_never_calls_claude(client):
    with patch(
        "inbox_reaper.agents.generate_text",
        return_value='{"is_marketing": false, "confidence": 0.9}',
    ):
        classify_with_ai(make_email("1"), Config(email="user@example.com"))
    client.messages.parse.assert_not_called()


def test_api_key_prefers_environment(monkeypatch):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "from-env")
    with patch.object(claude_backend.keyring, "get_password") as get:
        assert claude_backend.get_api_key() == "from-env"
    get.assert_not_called()


def test_api_key_falls_back_to_keychain(monkeypatch):
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    with patch.object(
        claude_backend.keyring, "get_password", return_value="from-keychain"
    ) as get:
        assert claude_backend.get_api_key() == "from-keychain"
    get.assert_called_once_with(
        claude_backend.KEYRING_SERVICE, claude_backend.KEYRING_ACCOUNT
    )


def test_set_api_key_replaces_old_item():
    with (
        patch.object(claude_backend.keyring, "delete_password") as delete,
        patch.object(claude_backend.keyring, "set_password") as store,
    ):
        claude_backend.set_api_key("new-key")
    delete.assert_called_once()
    store.assert_called_once_with(
        claude_backend.KEYRING_SERVICE, claude_backend.KEYRING_ACCOUNT, "new-key"
    )
