"""Claude API backend for the AI step.

Unlike the MLX backend, this sends each undecided email's subject, sender and
a body preview to the Anthropic API. It is used only with
``Config.ai_backend == "claude"``.

The API key comes from ``ANTHROPIC_API_KEY`` if set, else from the system
keychain (``inbox-reaper set-claude-key``).
"""

import contextlib
import logging
import os
from concurrent.futures import ThreadPoolExecutor
from functools import cache
from typing import TYPE_CHECKING, cast

import keyring

if TYPE_CHECKING:
    import anthropic
    from anthropic.types import MessageParam, OutputConfigParam

    from .agents import AIClassificationResponse

logger = logging.getLogger(__name__)

KEYRING_SERVICE = "inbox-reaper-anthropic"
KEYRING_ACCOUNT = "api-key"

# Thinking counts toward max_tokens; at low effort a classification needs far
# less, but a cut-off answer would only keep the email, never delete it.
MAX_TOKENS = 4000


def get_api_key() -> str | None:
    """The Anthropic API key: ``ANTHROPIC_API_KEY``, else the keychain."""
    return os.environ.get("ANTHROPIC_API_KEY") or keyring.get_password(
        KEYRING_SERVICE, KEYRING_ACCOUNT
    )


def set_api_key(key: str) -> None:
    """Store the API key in the system keychain, replacing any old one.

    The old item is removed first: macOS refuses to overwrite a keychain item
    created by a different Python binary (error -25244).
    """
    delete_api_key()
    keyring.set_password(KEYRING_SERVICE, KEYRING_ACCOUNT, key)


def delete_api_key() -> None:
    with contextlib.suppress(keyring.errors.PasswordDeleteError):
        keyring.delete_password(KEYRING_SERVICE, KEYRING_ACCOUNT)


@cache
def _client() -> "anthropic.Anthropic":
    import anthropic  # noqa: PLC0415 - only needed when the backend is used

    return anthropic.Anthropic(api_key=get_api_key())


def classify(
    messages: list[dict[str, str]],
    model: str,
    effort: str,
    question: str = "marketing",
) -> "AIClassificationResponse | None":
    """Classify one email; ``None`` when Claude refuses or gives no answer.

    ``messages`` is :func:`inbox_reaper.agents.ai_messages`: a system message
    followed by the user message. API errors propagate to the caller.
    """
    from .agents import (  # noqa: PLC0415 - import cycle
        AIClassificationResponse,
        KeepOrDeleteResponse,
    )

    schema: type[AIClassificationResponse | KeepOrDeleteResponse] = (
        KeepOrDeleteResponse
        if question == "keep_or_delete"
        else AIClassificationResponse
    )

    system = "\n\n".join(m["content"] for m in messages if m["role"] == "system")
    response = _client().messages.parse(
        model=model,
        max_tokens=MAX_TOKENS,
        system=system,
        messages=cast(
            "list[MessageParam]",
            [
                {"role": m["role"], "content": m["content"]}
                for m in messages
                if m["role"] != "system"
            ],
        ),
        output_config=cast("OutputConfigParam", {"effort": effort}),
        output_format=schema,
    )
    if response.stop_reason != "end_turn":
        logger.warning(
            "Claude stopped with %s (request %s); keeping the email",
            response.stop_reason,
            response._request_id,
        )
        return None
    parsed = response.parsed_output
    if isinstance(parsed, KeepOrDeleteResponse):
        return parsed.as_classification()
    return parsed if isinstance(parsed, AIClassificationResponse) else None


def classify_many(
    messages_list: list[list[dict[str, str]]],
    model: str,
    effort: str,
    question: str = "marketing",
) -> list["AIClassificationResponse | Exception | None"]:
    """Classify several emails concurrently, in input order.

    A failed request yields its exception in place of a result, so one bad
    email doesn't decide the others.
    """

    def one(
        messages: list[dict[str, str]],
    ) -> "AIClassificationResponse | Exception | None":
        try:
            return classify(messages, model, effort, question)
        except Exception as e:
            return e

    if not messages_list:
        return []
    with ThreadPoolExecutor(max_workers=len(messages_list)) as pool:
        return list(pool.map(one, messages_list))
