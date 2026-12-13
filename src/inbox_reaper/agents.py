"""Agent functions for email classification.

Each check is a pure function (email, config) -> EmailDecision | None; the AI
classifier is the one function with a side effect (MLX inference and/or
Claude API requests, by ``Config.ai_backend``).
"""

import json
import logging
import re
from datetime import timedelta
from email.utils import parseaddr
from typing import Literal

from pydantic import BaseModel, Field

from . import claude_backend
from .ai_cache import cache_for, verdict_key
from .mlx_backend import generate_text, generate_text_batch
from .state import (
    Config,
    Decision,
    Email,
    EmailDecision,
    FilterReason,
)
from .text_utils import (  # noqa: F401 - re-exported for callers/tests
    HTMLTextExtractor,
    remove_base64_images,
    strip_html,
    truncate_symmetric,
)


class AIClassificationResponse(BaseModel):
    """Schema for AI classification response with confidence score.

    ``delete``, ``lifetime`` and ``category`` are answered only to the
    keep-or-delete question; when ``delete`` is set it decides, otherwise
    ``is_marketing`` does.
    """

    is_marketing: bool = Field(
        description="Whether the email is marketing/promotional content"
    )
    confidence: float = Field(
        ge=0.0,
        le=1.0,
        description="Confidence score between 0.0 and 1.0 for the classification",
    )
    delete: bool | None = None
    lifetime: Literal["minutes", "days", "forever"] | None = None
    category: str | None = None


EMAIL_KINDS = (
    "record",  # receipt, order/payment confirmation, statement, tax, contract
    "personal",  # written by a person to the owner
    "work",
    "account_security",  # breach notice, password or security change
    "notification",  # alert, reminder, social/course/app notification
    "logistics",  # delivery, pickup, check-in, reservation, appointment
    "marketing",  # promotion, sale, newsletter, offer
    "survey",
    "other",
)


class KeepOrDeleteResponse(BaseModel):
    """What Claude fills in for the keep-or-delete question."""

    category: Literal[EMAIL_KINDS]  # type: ignore[valid-type]
    lifetime: Literal["minutes", "days", "forever"] = Field(
        description="How long this kind of email stays useful after it arrives"
    )
    is_marketing: bool
    delete: bool = Field(description="Whether the owner would delete it today")
    confidence: float = Field(ge=0.0, le=1.0, description="Confidence in delete")

    def as_classification(self) -> AIClassificationResponse:
        return AIClassificationResponse(**self.model_dump())


# Cache the JSON schema at module level (generated once, reused for all classifications)
_AI_CLASSIFICATION_SCHEMA = AIClassificationResponse.model_json_schema()

logger = logging.getLogger(__name__)

# Generous buffer for models that add explanatory text around the JSON
AI_MAX_TOKENS = 200

# Deterministic filter patterns, compiled once rather than on every email
_ORDER_NUMBER_RE = re.compile(r"(receipt|invoice|order|confirmation)\s*#?\s*\d+")
_SENDER_DOMAIN_RE = re.compile(r"@([^\s>]+)")

_AMAZON_TRANSACTIONAL_SENDERS = (
    "ship-confirm@amazon.com",
    "auto-confirm@amazon.com",
    "digital-noreply@amazon.com",
    "order-update@amazon.com",
)
_PAYMENT_KEYWORDS = (
    "thank you for your payment",
    "payment received",
    "payment confirmation",
    "your package is arriving",
    "has shipped",
    "order confirmed",
    "out for delivery",
    "delivered to",
)
_PERSONAL_DOMAINS = ("@gmail.com", "@outlook.com", "@hotmail.com", "@yahoo.com")
_MARKETING_SUBDOMAIN_PREFIXES = (
    "e.",
    "email.",
    "click.",
    "view.",
    "news.",
    "marketing.",
)
_EMAIL_SERVICE_PLATFORMS = (
    "sendgrid",
    "mailgun",
    "mailchimp",
    "constantcontact",
    "exacttarget",
)


def sender_domain(sender: str) -> str:
    """Return the lowercased domain of a From header like 'Name <a@b.com>'."""
    address = parseaddr(sender)[1] or sender
    return address.rpartition("@")[2].strip(" <>").lower()


def check_attachments(email: Email, config: Config) -> EmailDecision | None:
    """Check if email has important attachments.

    Pure function that returns a KEEP decision if important attachments found.
    """
    for attachment in email.attachments:
        for ext in config.important_extensions:
            if attachment.lower().endswith(ext.lower()):
                return EmailDecision(
                    email=email,
                    decision=Decision.KEEP,
                    reason=FilterReason.ATTACHMENT,
                    confidence=1.0,
                )
    return None


def check_keywords(email: Email, config: Config) -> EmailDecision | None:
    """Check if email contains critical keywords.

    Pure function that returns a KEEP decision if keywords found.
    """
    text = f"{email.subject} {email.body}".lower()
    for keyword in config.keywords:
        if keyword.lower() in text:
            return EmailDecision(
                email=email,
                decision=Decision.KEEP,
                reason=FilterReason.KEYWORD,
                confidence=1.0,
            )
    return None


def check_whitelist(email: Email, config: Config) -> EmailDecision | None:
    """Check if email is from whitelisted domain.

    Pure function that returns a KEEP decision if sender is whitelisted.
    """
    # Matches the domain itself and any subdomain (alerts.bank.com for bank.com)
    if "@" in email.sender:
        domain = sender_domain(email.sender)
        for entry in config.whitelist_domains:
            whitelisted = entry.lower()
            if domain == whitelisted or domain.endswith("." + whitelisted):
                return EmailDecision(
                    email=email,
                    decision=Decision.KEEP,
                    reason=FilterReason.WHITELIST,
                    confidence=1.0,
                )
    return None


def check_transactional_patterns(email: Email, config: Config) -> EmailDecision | None:
    """Check if email matches transactional patterns.

    Pure function that returns a KEEP decision if transactional indicators found.
    Catches receipts, order confirmations, shipping, and personal emails.
    """
    text = f"{email.subject} {email.body}".lower()
    subject_lower = email.subject.lower()
    sender_lower = email.sender.lower()

    # Pattern 1: Receipt/Invoice/Order numbers in subject
    if _ORDER_NUMBER_RE.search(subject_lower):
        return EmailDecision(
            email=email,
            decision=Decision.KEEP,
            reason=FilterReason.KEYWORD,
            confidence=0.98,
        )

    # Pattern 2: Transactional Amazon senders
    if any(sender in sender_lower for sender in _AMAZON_TRANSACTIONAL_SENDERS):
        return EmailDecision(
            email=email,
            decision=Decision.KEEP,
            reason=FilterReason.WHITELIST,
            confidence=0.95,
        )

    # Pattern 3: Payment keywords
    for keyword in _PAYMENT_KEYWORDS:
        if keyword in text:
            return EmailDecision(
                email=email,
                decision=Decision.KEEP,
                reason=FilterReason.KEYWORD,
                confidence=0.90,
            )

    # Pattern 4: Personal emails (gmail, outlook from individuals)
    # ...unless automated ("noreply", "no-reply")
    if (
        any(domain in sender_lower for domain in _PERSONAL_DOMAINS)
        and "noreply" not in sender_lower
        and "no-reply" not in sender_lower
    ):
        return EmailDecision(
            email=email,
            decision=Decision.KEEP,
            reason=FilterReason.WHITELIST,
            confidence=0.85,
        )

    return None


def check_marketing_indicators(email: Email, config: Config) -> EmailDecision | None:
    """Check if email has marketing indicators in metadata.

    Pure function that returns a DELETE decision if marketing signals found:
    unsubscribe links, "view in browser", and tracking subdomains.
    """
    body_lower = email.body.lower()
    sender_lower = email.sender.lower()

    # Strong marketing signals
    marketing_score = 0

    # Signal 1: Unsubscribe link (very strong)
    if "unsubscribe" in body_lower:
        marketing_score += 3

    # Signal 2: "View in browser" link
    if ("view" in body_lower and "browser" in body_lower) or (
        "click here" in body_lower and "web browser" in body_lower
    ):
        marketing_score += 2

    # Signal 3: Marketing platform subdomain
    sender_match = _SENDER_DOMAIN_RE.search(sender_lower)
    if sender_match:
        domain = sender_match.group(1)

        # e.domain.com or email.domain.com patterns
        if domain.startswith(_MARKETING_SUBDOMAIN_PREFIXES):
            marketing_score += 2

        # Generic email service platforms
        if any(service in domain for service in _EMAIL_SERVICE_PLATFORMS):
            marketing_score += 2

    # Signal 4: List-Unsubscribe header (bulk-mail marker set by mailing platforms)
    if (
        email.has_list_unsubscribe
        or "list-unsubscribe" in body_lower
        or "list-id" in body_lower
    ):
        marketing_score += 2

    # If score >= 3, it's definitely marketing
    if marketing_score >= 3:
        return EmailDecision(
            email=email,
            decision=Decision.DELETE,
            reason=FilterReason.SENDER_PATTERN,
            confidence=min(0.95, 0.70 + (marketing_score * 0.05)),
        )

    return None


def parse_ai_response(response: str) -> AIClassificationResponse:
    """Extract the classification JSON from a model response.

    Tolerates markdown code fences and text around the JSON object.

    Raises:
        ValueError: If no valid classification JSON is present
    """
    response_text = response.strip()

    # Remove markdown code fences if present (```json ... ``` or ``` ... ```)
    if response_text.startswith("```"):
        # Drop the opening fence line (if any), then the closing fence
        _, newline, rest = response_text.partition("\n")
        if newline:
            response_text = rest
        response_text = response_text.removesuffix("```").strip()

    # Find JSON object in response (handles cases where model adds text)
    json_start = response_text.find("{")
    json_end = response_text.rfind("}") + 1
    if json_start == -1 or json_end <= json_start:
        msg = (
            f"No valid JSON in response. "
            f"Response length: {len(response_text)}, "
            f"First 200 chars: '{response_text[:200]}'"
        )
        raise ValueError(msg)

    return AIClassificationResponse(**json.loads(response_text[json_start:json_end]))


_AGE_BANDS = (
    (timedelta(hours=1), "less than an hour old"),
    (timedelta(days=1), "less than a day old"),
    (timedelta(days=30), "less than a month old"),
    (timedelta(days=365), "less than a year old"),
    (timedelta(days=5 * 365), "1-5 years old"),
)


def age_band(email: Email) -> str:
    """Coarse age, stable from day to day (so cached verdicts stay valid)."""
    from .features import email_age  # noqa: PLC0415 - features imports agents
    from .state import utcnow  # noqa: PLC0415

    age = email_age(email, utcnow())
    return next((text for limit, text in _AGE_BANDS if age < limit), "over 5 years old")


_KEEP_OR_DELETE_RULES = (
    "KEEP, whatever its age:\n"
    "- Records: receipts, order and payment confirmations, invoices, bank "
    'and card statements (including "your statement is ready"), tax forms '
    "and tax consents, contracts, leases, fee or charge changes, insurance,"
    " medical results and notices\n"
    "- Account notices with lasting consequences: data breach, account "
    'closed or expiring, "action required" or verification for an account '
    "the owner runs (a seller account, a phone number)\n"
    "- Mail written by a person to the owner, mail the owner sent "
    "(including from a work address), and work mail\n"
    "\n"
    "DELETE:\n"
    "- Marketing, promotions, sales, offers, newsletters, digests\n"
    "- Notifications and alerts whose moment has passed: balance and "
    'transaction alerts, "payment due" reminders, course and app '
    "notifications, social updates\n"
    "- Logistics once their date is past: check-in, pickup ready, out for "
    "delivery, appointment reminders, one-time codes, sign-in links\n"
    '- Surveys, feedback requests, "verify your account" or "log in to keep'
    ' your account" nags\n'
    "\n"
    "When unsure whether something is a record worth keeping, keep it and "
    "give a low confidence.\n"
)


_KEEP_OR_DELETE_ASK = (
    "Answer with the category, how long this kind of email stays useful "
    "(minutes, days or forever), whether it is marketing, whether to delete "
    "it today, and your confidence in that delete/keep decision."
)


def keep_or_delete_messages(
    email: Email, signals: str = "", owner: str = ""
) -> list[dict[str, str]]:
    """Ask whether the owner would keep ``email`` today, judging by its kind and age.

    ``owner`` is the mailbox's address, so mail the owner sent from another
    address (work, say) is recognised as theirs.
    """
    signal_line = f"Automated checks: {signals}\n" if signals else ""
    return [
        {
            "role": "system",
            "content": (
                "You help someone clear out an old mailbox"
                + (f" ({owner})" if owner else "")
                + ". For each email, decide whether they would want to keep it "
                "today or delete it."
            ),
        },
        {
            "role": "user",
            "content": _KEEP_OR_DELETE_RULES
            + f"""
Email ({age_band(email)}):
From: {email.sender}
Subject: {email.subject}
Body: {truncate_symmetric(email.body)}

{signal_line}"""
            + _KEEP_OR_DELETE_ASK,
        },
    ]


def question_messages(
    email: Email, signals: str, question: str, owner: str = ""
) -> list[dict[str, str]]:
    """The prompt for ``config.ai_question``."""
    if question == "keep_or_delete":
        return keep_or_delete_messages(email, signals, owner)
    return ai_messages(email, signals)


def ai_messages(email: Email, signals: str = "") -> list[dict[str, str]]:
    """Chat messages asking the model to classify ``email``.

    ``signals`` is a short summary of what the automated checks found (see
    :func:`inbox_reaper.features.describe_features`); it is shown as context.
    """
    signal_line = f"Automated checks: {signals}\n\n" if signals else ""
    # Strip HTML and truncate symmetrically to preserve footer (unsubscribe links, etc.)
    body_preview = truncate_symmetric(email.body)

    # Use chat template for better JSON compliance with instruct models
    return [
        {
            "role": "system",
            "content": (
                "You are a JSON-only API. You MUST respond with ONLY valid JSON. "
                "No explanations, no reasoning, no markdown - just the JSON object."
            ),
        },
        {
            "role": "user",
            "content": f"""Classify this email as marketing/promotional or important.

KEEP if:
- Receipt: "Thank you for your payment (Receipt# 123)", "Invoice #456"
- Shipping: "Your package is arriving", "Order shipped", "Tracking number"
- Financial: "We mailed your card", "Statement available", "Account alert"
- Personal: Email from a person (not a company)

DELETE if:
- Marketing: Sales, discounts, coupons, "Save 20%", "Limited time"
- Newsletters: Updates, blog posts, curated content
- Notifications: GitHub, Slack, automated alerts
- Surveys: "Tell us what you think"

Email:
Subject: {email.subject}
From: {email.sender}
Body: {body_preview}

{signal_line}Analyze whether this is marketing/promotional that can be safely deleted.
Output format: {{"is_marketing": true, "confidence": 0.95}}""",
        },
    ]


def _ai_keep(email: Email, model: str | None = None) -> EmailDecision:
    """Safe default when the model fails or its output can't be parsed."""
    return EmailDecision(
        email=email,
        decision=Decision.KEEP,
        reason=FilterReason.AI_CLASSIFIED,
        confidence=0.0,
        ai_model=model,
    )


# Label of the local MLX model in cascades and reports
LOCAL_MODEL = "local"

# One model's verdicts for a list of emails, in order: a classification, or
# None / an exception when it gave no usable answer
Verdicts = list["AIClassificationResponse | Exception | None"]


def decision_from_classification(
    email: Email,
    classification: AIClassificationResponse | None,
    config: Config,
    model: str | None = None,
) -> EmailDecision:
    """Delete only when marked marketing at or above the confidence threshold."""
    if classification is None:
        return _ai_keep(email, model)
    wants_delete = (
        classification.delete
        if classification.delete is not None
        else classification.is_marketing
    )
    if wants_delete and classification.confidence >= config.ai_confidence_threshold:
        decision = Decision.DELETE
    else:
        decision = Decision.KEEP

    return EmailDecision(
        email=email,
        decision=decision,
        reason=FilterReason.AI_CLASSIFIED,
        confidence=classification.confidence,
        ai_model=model,
    )


def ai_decision(email: Email, response: str, config: Config) -> EmailDecision:
    """Turn a model's text response into a decision; unparseable output keeps."""
    try:
        classification = parse_ai_response(response)
    except Exception as e:
        # Malformed model output is expected occasionally; log without traceback
        logger.error(  # noqa: TRY400
            "AI classification failed for email %s: %s", email.uid, e
        )
        return _ai_keep(email)
    return decision_from_classification(email, classification, config)


def _local_verdicts(
    emails: list[Email], config: Config, signals: list[str]
) -> Verdicts:
    """The MLX model's verdicts; a failed call fails every email."""
    messages = [
        question_messages(e, sig, config.ai_question, config.email)
        for e, sig in zip(emails, signals, strict=True)
    ]
    try:
        if len(messages) == 1:  # plain generation is ~10% faster than a batch
            responses = [generate_text(config.model_name, messages[0], AI_MAX_TOKENS)]
        else:
            responses = generate_text_batch(
                model_name=config.model_name,
                messages_list=messages,
                max_tokens=AI_MAX_TOKENS,
            )
    except Exception as e:
        logger.error(  # noqa: TRY400
            "MLX classification failed for %s emails: %s", len(emails), e
        )
        return [e] * len(emails)
    verdicts: Verdicts = []
    for email, response in zip(emails, responses, strict=True):
        try:
            verdicts.append(parse_ai_response(response))
        except Exception as e:
            logger.error(  # noqa: TRY400
                "MLX classification failed for email %s: %s", email.uid, e
            )
            verdicts.append(e)
    return verdicts


def _uncached_verdicts(
    model: str, emails: list[Email], config: Config, signals: list[str]
) -> Verdicts:
    """Ask ``model``: LOCAL_MODEL (MLX) or a Claude model ID."""
    if model == LOCAL_MODEL:
        return _local_verdicts(emails, config, signals)
    verdicts = claude_backend.classify_many(
        [
            question_messages(e, sig, config.ai_question, config.email)
            for e, sig in zip(emails, signals, strict=True)
        ],
        model=model,
        effort=config.claude_effort,
        question=config.ai_question,
    )
    for email, verdict in zip(emails, verdicts, strict=True):
        if isinstance(verdict, Exception):
            logger.error(
                "Claude (%s) classification failed for email %s: %s",
                model,
                email.uid,
                verdict,
            )
    return verdicts


def _verdicts(
    model: str, emails: list[Email], config: Config, signals: list[str]
) -> Verdicts:
    """Verdicts from ``model``, reusing cached ones (``config.ai_cache_path``)
    and caching each new answer as soon as it arrives."""
    cache = cache_for(config.ai_cache_path)
    if cache is None:
        return _uncached_verdicts(model, emails, config, signals)
    if model == LOCAL_MODEL:
        model_id, effort = f"mlx:{config.model_name}", None
    else:
        model_id, effort = model, config.claude_effort
    keys = [
        verdict_key(
            model_id,
            effort,
            question_messages(e, sig, config.ai_question, config.email),
        )
        for e, sig in zip(emails, signals, strict=True)
    ]
    verdicts: Verdicts = [None] * len(emails)
    missing = []
    for i, key in enumerate(keys):
        if (hit := cache.get(key)) is not None:
            try:
                verdicts[i] = AIClassificationResponse(**hit)
            except ValueError:  # unreadable entry: ask again
                missing.append(i)
            continue
        missing.append(i)
    if missing:
        fresh = _uncached_verdicts(
            model, [emails[i] for i in missing], config, [signals[i] for i in missing]
        )
        for i, verdict in zip(missing, fresh, strict=True):
            verdicts[i] = verdict
            if isinstance(verdict, AIClassificationResponse):
                cache.put(keys[i], verdict.model_dump(exclude_none=True))
    if len(missing) < len(emails):
        logger.info(
            "%s: %s of %s verdicts from the cache",
            model,
            len(emails) - len(missing),
            len(emails),
        )
    return verdicts


def ai_models(config: Config) -> list[str]:
    """The models asked in turn: one, or the cascade's models."""
    if config.ai_backend == "cascade":
        return list(config.cascade_models)
    if config.ai_backend == "claude":
        return [config.claude_model]
    return [LOCAL_MODEL]


def classify_batch_with_ai(
    emails: list[Email], config: Config, signals: list[str] | None = None
) -> list[EmailDecision]:
    """Classify several emails, in input order.

    With one model (``mlx`` or ``claude``) its answer decides; a failed or
    unusable answer keeps the email. A ``cascade`` asks its models in turn:
    an email is settled by the first model that answers with confidence at
    or above ``escalate_below`` (either way), and passed to the next model
    otherwise, including when a model fails. The last model always decides,
    by the usual rule; if it fails too, the email is kept.
    """
    if not emails:
        return []
    signals = signals or [""] * len(emails)
    models = ai_models(config)
    decided: dict[int, EmailDecision] = {}
    pending = list(range(len(emails)))
    for step, model in enumerate(models):
        last = step == len(models) - 1
        verdicts = _verdicts(
            model, [emails[i] for i in pending], config, [signals[i] for i in pending]
        )
        still: list[int] = []
        for i, verdict in zip(pending, verdicts, strict=True):
            usable = verdict if isinstance(verdict, AIClassificationResponse) else None
            if last or (usable and usable.confidence >= config.escalate_below):
                decided[i] = decision_from_classification(
                    emails[i], usable, config, model
                )
            else:
                still.append(i)
        if still and not last:
            logger.info(
                "%s unsure of %s of %s emails; asking %s",
                model,
                len(still),
                len(pending),
                models[step + 1],
            )
        pending = still
        if not pending:
            break
    return [decided[i] for i in range(len(emails))]


def classify_with_ai(email: Email, config: Config, signals: str = "") -> EmailDecision:
    """Classify one email with the configured AI; KEEP on any failure."""
    return classify_batch_with_ai([email], config, [signals])[0]
