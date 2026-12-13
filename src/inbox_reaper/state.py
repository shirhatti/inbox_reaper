"""State models for the email classification pipeline.

All state is encapsulated in immutable Pydantic models to enable
pure functional programming patterns.
"""

from datetime import datetime
from enum import StrEnum
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field

from .timeutil import utcnow
from .unsubscribe import Unsubscribe


class Decision(StrEnum):
    """Classification decision for an email."""

    KEEP = "keep"
    DELETE = "delete"
    UNCERTAIN = "uncertain"


class FilterReason(StrEnum):
    """Reason for filtering decision (before AI classification)."""

    ATTACHMENT = "attachment"
    KEYWORD = "keyword"
    WHITELIST = "whitelist"
    SENDER_PATTERN = "sender_pattern"
    RULE = "rule"  # learned/manual sender or domain rule
    EXPIRED = (
        "expired"  # time-sensitive mail (codes, sign-in links) past its useful life
    )
    TIME_SENSITIVE = (
        "time_sensitive"  # time-sensitive mail still within its useful life
    )
    COMBINER = "combiner"  # trained combiner over the feature vector
    AI_CLASSIFIED = "ai_classified"
    UNDECIDED = "undecided"  # no confident verdict and the AI is off: kept
    NONE = "none"


class Email(BaseModel):
    """Immutable email data."""

    model_config = ConfigDict(frozen=True)

    uid: str
    subject: str
    sender: str
    body: str
    date: datetime
    attachments: list[str] = Field(default_factory=list)
    # True when the message carries a List-Unsubscribe header (bulk mail)
    has_list_unsubscribe: bool = False
    # Its https/mailto links, listed in the review app for you to click.
    # Never sent to an AI model, and never fetched by inbox-reaper itself.
    unsubscribe: Unsubscribe | None = None
    # Selected headers (lowercased name -> value; repeats joined by newlines)
    headers: dict[str, str] = Field(default_factory=dict)
    # Link destinations from the HTML and text bodies (Safe Links unwrapped)
    links: list[str] = Field(default_factory=list)
    image_count: int = 0
    tracking_pixels: int = 0


class EmailDecision(BaseModel):
    """Decision for a single email with metadata."""

    model_config = ConfigDict(frozen=True)

    email: Email
    decision: Decision
    reason: FilterReason
    confidence: float = 1.0
    # Which AI model decided ("local" or a Claude model ID), for AI decisions
    ai_model: str | None = None
    processed_at: datetime = Field(default_factory=utcnow)


class Config(BaseModel):
    """Configuration for the email classification pipeline."""

    model_config = ConfigDict(frozen=True)

    # AI settings (MLX)
    # Emails per batched MLX call; past ~16 a batch gets slower per email
    concurrent_ai_limit: int = 8
    model_name: str = "mlx-community/Llama-3.2-3B-Instruct-4bit"
    # "mlx" runs model_name locally; "claude" sends undecided emails (subject,
    # sender, body preview) to the Anthropic API instead; "cascade" asks
    # cascade_models in turn, passing on what each is unsure of
    ai_backend: Literal["mlx", "claude", "cascade"] = "mlx"
    claude_model: str = "claude-opus-5-5"
    claude_effort: Literal["low", "medium", "high", "xhigh", "max"] = "low"
    # "local" is the MLX model; the others are Claude model IDs
    cascade_models: list[str] = Field(
        default_factory=lambda: ["local", "claude-sonnet-5-5", "claude-opus-5-5"]
    )
    # A cascade model settles an email only at or above this confidence
    escalate_below: float = Field(default=0.9, ge=0.0, le=1.0)
    # What the AI is asked: "marketing" (is it marketing?) or "keep_or_delete"
    # (is it worth keeping as a record or a personal message, given its age?)
    ai_question: Literal["marketing", "keep_or_delete"] = "keep_or_delete"
    # AI verdicts cached here (JSONL of hashes and verdicts), so an email is
    # never paid for twice by the same model; None: no cache
    ai_cache_path: str | None = None
    # AI verdicts recorded here with each email's features (no text), as
    # training data for the combiner; None: not recorded
    ai_labels_path: str | None = None

    # Email settings
    email: str = ""

    # IMAP settings
    fetch_size: int = 100
    batch_size: int = 50
    max_emails: int | None = None

    # AI deletes only at or above this stated confidence
    ai_confidence_threshold: float = 0.7

    # Keywords & whitelist
    keywords: list[str] = Field(default_factory=list)
    whitelist_domains: list[str] = Field(default_factory=list)
    important_extensions: list[str] = Field(
        default_factory=lambda: [".pdf", ".doc", ".docx"]
    )

    # Learned rules file (from `inbox-reaper learn`), applied before AI
    rules_path: str | None = None
    # Trained combiner (from `inbox-reaper train`): decides from the feature vector
    combiner_path: str | None = None
    # Mailbox history file, updated incrementally when the combiner needs one
    history_path: str | None = None
    # False: emails nothing confidently decides are kept, the AI never runs
    use_ai: bool = True
    # Process only these UIDs (a file of UIDs, or a report's delete rows)
    only_uids_path: str | None = None
    # Write every decision (uid, date, sender, subject, outcome) as JSONL
    report_path: str | None = None

    # Safety
    dry_run: bool = True
