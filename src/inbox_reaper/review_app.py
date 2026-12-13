"""Review-then-delete in batches, driven from a local web page.

``inbox-reaper serve`` runs the loop that was otherwise a series of commands:

1. **Start a batch**: take the next ``size`` INBOX UIDs after the last batch
   and dry-run them (``process --dry-run --only-uids --report``). Nothing in
   the mailbox changes.
2. **Review** the proposed deletes on the page (sankey, risk tiers) and mark
   each one Delete or Don't delete. Anything undecided is kept.
3. **Delete** exactly the marked UIDs: they are checked against the batch's
   proposed deletes, the folder's UIDVALIDITY is checked against the one the
   dry run saw (so a UID still names the same email), the pipeline re-checks
   every email before it goes, and afterwards the INBOX is searched to verify
   that the deleted UIDs are gone.

After a delete, the batch's **unsubscribe list** groups the deleted emails
by sender with each sender's ``List-Unsubscribe`` links. The app only shows
them: it never fetches or POSTs an unsubscribe URL; clicking one is yours.

A **Train** tab builds the combiner for a new mailbox without the command
line: sample emails (read-only), label them one at a time, and train. The
trained combiner is saved in the account directory and used from the next
batch on.

Batch files (reports, delete lists), samples and labels hold email contents,
so they live in a per-account directory under ``~/.inbox-reaper`` rather than
in a repository.

The HTTP server binds to 127.0.0.1 only. Every API call needs the per-run
token embedded in the page and a 127.0.0.1/localhost Host header, so other
websites (cross-site requests, DNS rebinding) cannot read mail data or
trigger deletes.
"""

import asyncio
import json
import logging
import secrets
import threading
import webbrowser
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import datetime
from enum import StrEnum
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib import resources
from pathlib import Path
from typing import Any, Protocol

from pydantic import BaseModel, Field

from .state import Config, Decision, Email
from .timeutil import utcnow
from .unsubscribe import sender_list

logger = logging.getLogger(__name__)

DEFAULT_BATCH_SIZE = 2000
MAX_BATCH_SIZE = 50000
STATE_VERSION = 1


# ---------------------------------------------------------------------------
# Persistent batch state
# ---------------------------------------------------------------------------


class BatchStatus(StrEnum):
    DRY_RUN = "dry_run"  # dry run in progress
    READY = "ready"  # report ready for review
    DELETING = "deleting"  # real run in progress
    DONE = "done"  # deleted what was marked (possibly nothing)
    DISCARDED = "discarded"  # dropped before deleting; its UIDs are offered again
    FAILED = "failed"  # dry run failed; nothing deleted


class Batch(BaseModel):
    id: int
    first_uid: int
    last_uid: int
    size: int
    uidvalidity: str | None = None
    status: BatchStatus = BatchStatus.DRY_RUN
    created_at: datetime = Field(default_factory=utcnow)
    finished_at: datetime | None = None
    proposed: int = 0  # proposed deletes in the dry run
    marked: int = 0  # UIDs you marked Delete
    deleted: int = 0  # emails the real run deleted
    remaining: int | None = None  # marked UIDs still in the INBOX afterwards
    inbox_after: int | None = None
    # Unreviewed UIDs after this batch when its dry run surveyed the INBOX
    remaining_after: int | None = None
    # Dry-run in the background while the batch before it was being reviewed
    prefetched: bool = False
    error: str | None = None


OPEN_STATUSES = {BatchStatus.DRY_RUN, BatchStatus.READY, BatchStatus.DELETING}


class ReviewState(BaseModel):
    version: int = STATE_VERSION
    email: str = ""
    batches: list[Batch] = Field(default_factory=list)

    @property
    def cursor(self) -> int:
        """Highest UID already covered by a batch that was not discarded."""
        live = [
            b.last_uid
            for b in self.batches
            if b.status not in {BatchStatus.DISCARDED, BatchStatus.FAILED}
        ]
        return max(live, default=0)

    @property
    def open_batches(self) -> list[Batch]:
        """Batches still awaiting a decision, oldest first: the one under
        review and, at most, the next one prepared in the background."""
        return [b for b in self.batches if b.status in OPEN_STATUSES]

    @property
    def open_batch(self) -> Batch | None:
        """The batch to review (or being dry-run, or deleting) now."""
        return next(iter(self.open_batches), None)

    @property
    def next_batch(self) -> Batch | None:
        """The batch prepared in the background after ``open_batch``."""
        batches = self.open_batches
        return batches[1] if len(batches) > 1 else None

    def batch(self, batch_id: int) -> Batch:
        for b in self.batches:
            if b.id == batch_id:
                return b
        raise KeyError(batch_id)


class ReviewStore:
    """Batch state and files for one account, in ``root``."""

    def __init__(self, root: Path, email: str):
        self.root = root
        self.root.mkdir(parents=True, exist_ok=True)
        self.path = root / "state.json"
        self.lock = threading.Lock()
        if self.path.exists():
            self.state = ReviewState.model_validate_json(self.path.read_text())
        else:
            self.state = ReviewState(email=email)
        if self.state.email and email and self.state.email != email:
            raise ValueError(f"{root} belongs to {self.state.email}, not {email}")
        self._recover()

    def _recover(self) -> None:
        """A server stopped mid-job: an unfinished dry run is discarded; an
        unfinished delete goes back to review (re-running it is safe: deleted
        UIDs are simply gone)."""
        for b in self.state.batches:
            if b.status == BatchStatus.DRY_RUN:
                b.status, b.error = BatchStatus.DISCARDED, "interrupted"
            elif b.status == BatchStatus.DELETING:
                b.status, b.error = BatchStatus.READY, "delete was interrupted"
        self.save()

    def save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(self.state.model_dump_json(indent=1))
        tmp.replace(self.path)

    def dir(self, batch_id: int) -> Path:
        path = self.root / f"batch-{batch_id:04d}"
        path.mkdir(exist_ok=True)
        return path

    def report_rows(self, batch_id: int) -> list[dict[str, Any]]:
        return self.rows(batch_id, "report.jsonl")

    def rows(self, batch_id: int, name: str) -> list[dict[str, Any]]:
        path = self.dir(batch_id) / name
        if not path.exists():
            return []
        out = []
        for line in path.read_text().splitlines():
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:  # a running dry run's half-written line
                continue
        return out

    def save_unsubscribe(self, batch_id: int) -> dict[str, Any]:
        """Unsubscribe list of the emails the batch deleted, saved beside it."""
        deleted = [
            r
            for r in self.rows(batch_id, "deleted.jsonl")
            if r.get("operation") == "delete"
        ]
        data = {"batch_id": batch_id, "source": "deleted", **sender_list(deleted)}
        path = self.dir(batch_id) / "unsubscribe.json"
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, indent=1))
        tmp.replace(path)
        return data

    def unsubscribe(self, batch: "Batch") -> dict[str, Any]:
        """The saved list after a delete; before it, the proposed deletes'."""
        path = self.dir(batch.id) / "unsubscribe.json"
        if path.exists():
            return dict(json.loads(path.read_text()))
        if batch.status == BatchStatus.DONE:
            return self.save_unsubscribe(batch.id)
        proposed = [
            r for r in self.report_rows(batch.id) if r.get("operation") == "delete"
        ]
        source = "proposed" if batch.status == BatchStatus.READY else None
        return {"batch_id": batch.id, "source": source, **sender_list(proposed)}

    def totals(self) -> dict[str, int]:
        done = [b for b in self.state.batches if b.status == BatchStatus.DONE]
        return {
            "batches": len(done),
            "reviewed": sum(b.size for b in done),
            "deleted": sum(b.deleted for b in done),
        }


class TrainingStore:
    """Samples and your labels for one account, and where its combiner lives."""

    LABELER = "human"
    MIN_EACH = 10  # labelled keeps and deletes needed before training

    def __init__(self, root: Path, combiner_path: Path):
        self.root = root
        self.root.mkdir(parents=True, exist_ok=True)
        self.samples_path = root / "samples.jsonl"
        self.labels_path = root / "labels.jsonl"
        self.combiner_path = combiner_path

    def samples(self) -> list[Any]:
        from .labeling import load_samples  # noqa: PLC0415

        return load_samples(self.samples_path)

    def labels(self) -> dict[str, Any]:
        from .labeling import load_labels  # noqa: PLC0415

        return load_labels(self.labels_path)

    def summary(self) -> dict[str, Any]:
        from .combiner import Combiner  # noqa: PLC0415

        samples = {s.uid for s in self.samples()}
        labels = {u: lab for u, lab in self.labels().items() if u in samples}
        keeps = sum(lab.action == Decision.KEEP for lab in labels.values())
        info: dict[str, Any] | None = None
        if self.combiner_path.exists():
            try:
                combiner = Combiner.load(self.combiner_path)
                info = {
                    "trained_on": combiner.trained_on,
                    "generated_at": combiner.generated_at,
                    "metrics": combiner.metrics,
                }
            except (ValueError, OSError) as e:
                info = {"error": str(e)}
        return {
            "samples": len(samples),
            "labelled": len(labels),
            "keep": keeps,
            "delete": len(labels) - keeps,
            "min_each": self.MIN_EACH,
            "can_train": min(keeps, len(labels) - keeps) >= self.MIN_EACH,
            "combiner": info,
        }


# ---------------------------------------------------------------------------
# Mailbox operations (real ones use IMAP; tests inject fakes)
# ---------------------------------------------------------------------------


@dataclass
class Survey:
    uidvalidity: str | None
    uids: list[int]  # the next batch
    inbox_total: int
    remaining_after: int  # unreviewed UIDs after this batch


# Called with running counts while a dry run goes (see run_streaming_pipeline)
Progress = Callable[[dict[str, Any]], None]


class MailOps(Protocol):
    async def survey(self, after_uid: int, size: int) -> Survey: ...
    async def inbox(self) -> tuple[str | None, set[str]]: ...
    async def dry_run(
        self, uids_path: Path, report_path: Path, progress: Progress | None = None
    ) -> None: ...
    async def delete(self, uids_path: Path, report_path: Path) -> None: ...
    async def sample(self, count: int, seed: int, exclude: set[str]) -> list[Email]: ...
    def set_combiner(self, path: Path) -> None: ...


class IMAPOps:
    """MailOps over the real pipeline; the AI stays off unless ``use_ai``."""

    def __init__(self, config: Config):
        self.config = config

    async def _uids(self) -> tuple[str | None, list[int]]:
        from .langgraph_streaming import IMAPSession  # noqa: PLC0415

        async with IMAPSession(self.config.email) as session:

            async def survey(client: Any) -> tuple[str | None, list[str]]:
                validity = await client.examine_mailbox("INBOX")
                return validity, await client.search_uids("ALL")

            validity, uids = await session.run(survey)
        return validity, sorted(int(u) for u in uids)

    async def survey(self, after_uid: int, size: int) -> Survey:
        validity, uids = await self._uids()
        later = [u for u in uids if u > after_uid]
        return Survey(validity, later[:size], len(uids), max(0, len(later) - size))

    async def inbox(self) -> tuple[str | None, set[str]]:
        validity, uids = await self._uids()
        return validity, {str(u) for u in uids}

    async def _run(
        self,
        uids_path: Path,
        report_path: Path,
        *,
        dry_run: bool,
        progress: Progress | None = None,
    ) -> None:
        from .langgraph_streaming import run_streaming_pipeline  # noqa: PLC0415

        await run_streaming_pipeline(
            self.config.model_copy(
                update={
                    "dry_run": dry_run,
                    "only_uids_path": str(uids_path),
                    "report_path": str(report_path),
                    "max_emails": None,
                }
            ),
            progress,
        )

    async def dry_run(
        self, uids_path: Path, report_path: Path, progress: Progress | None = None
    ) -> None:
        await self._run(uids_path, report_path, dry_run=True, progress=progress)

    async def delete(self, uids_path: Path, report_path: Path) -> None:
        await self._run(uids_path, report_path, dry_run=False)

    async def sample(self, count: int, seed: int, exclude: set[str]) -> list[Email]:
        from .langgraph_streaming import sample_inbox  # noqa: PLC0415

        return await sample_inbox(self.config, count, seed=seed, exclude=exclude)

    def set_combiner(self, path: Path) -> None:
        self.config = self.config.model_copy(update={"combiner_path": str(path)})


# ---------------------------------------------------------------------------
# Jobs: one background job at a time
# ---------------------------------------------------------------------------


class BusyError(Exception):
    """Another job is running, or a batch is still awaiting a decision."""


class RejectedError(Exception):
    """The request would be unsafe or makes no sense in the current state."""


@dataclass
class Job:
    kind: str  # "dry_run" | "delete"
    batch_id: int
    running: bool = True
    message: str = ""
    error: str | None = None
    started_at: datetime = field(default_factory=utcnow)
    # Dry runs: running counts (processed, total, deleted, rate, deletes)
    progress: dict[str, Any] | None = None

    def as_dict(self) -> dict[str, Any]:
        return {
            "kind": self.kind,
            "batch_id": self.batch_id,
            "running": self.running,
            "message": self.message,
            "error": self.error,
            "progress": self.progress,
        }


class ReviewService:
    """Batch workflow on top of a store and mailbox operations."""

    def __init__(
        self,
        store: ReviewStore,
        ops: MailOps,
        training: TrainingStore | None = None,
        config: Config | None = None,
        *,
        prefetch: bool = False,
    ):
        self.store = store
        self.ops = ops
        self.training = training or TrainingStore(
            store.root.parent / "training", store.root.parent / "combiner.json"
        )
        # Filter settings (keywords, whitelist) used when computing features
        self.config = config or Config(email=store.state.email)
        self.combiner_path = self.config.combiner_path
        self.job: Job | None = None
        self._thread: threading.Thread | None = None
        # Background dry run of the next batch while the open one is reviewed
        self.prefetch = prefetch
        self.prefetch_job: Job | None = None
        self._prefetch_thread: threading.Thread | None = None
        self._batch_size = DEFAULT_BATCH_SIZE

    # -- helpers -----------------------------------------------------------

    def _start(
        self, job: Job, work: Callable[[], Any], *, background: bool = False
    ) -> None:
        """Run ``work`` in a thread: the page's job, or (``background``) the
        next batch's prefetch, which never blocks the page's actions."""

        def run() -> None:
            try:
                asyncio.run(work())
                job.message = job.message or "done"
            except Exception as e:  # reported to the page, never swallowed
                logger.exception("%s job for batch %s failed", job.kind, job.batch_id)
                job.error = str(e) or type(e).__name__
            finally:
                job.running = False
            if job.kind in {"dry_run", "delete"}:
                self._maybe_prefetch()

        thread = threading.Thread(target=run, daemon=True)
        if background:
            self.prefetch_job, self._prefetch_thread = job, thread
        else:
            self.job, self._thread = job, thread
        thread.start()

    def wait(self, timeout: float = 30) -> None:
        """Block until running jobs finish, prefetches included (tests and
        shutdown)."""
        for thread in (self._thread, self._prefetch_thread):
            if thread:
                thread.join(timeout)
        # A finished job may have started the next prefetch
        if self._prefetch_thread and self._prefetch_thread.is_alive():
            self._prefetch_thread.join(timeout)

    def _check_idle(self) -> None:
        if self.job and self.job.running:
            raise BusyError(f"a {self.job.kind} job is still running")

    # -- actions -----------------------------------------------------------

    def start_batch(self, size: int) -> Batch:
        if not 1 <= size <= MAX_BATCH_SIZE:
            raise RejectedError(f"batch size must be between 1 and {MAX_BATCH_SIZE}")
        with self.store.lock:
            self._check_idle()
            if open_batch := self.store.state.open_batch:
                raise BusyError(f"batch {open_batch.id} is still awaiting a decision")
            self._batch_size = size
            batch, job = self._new_batch(prefetched=False)
        self._start(job, self._dry_run_work(batch, size, job))
        return batch

    def _new_batch(self, *, prefetched: bool) -> tuple[Batch, Job]:
        """Append a batch after the cursor (call with the store lock held)."""
        state = self.store.state
        batch = Batch(
            id=max((b.id for b in state.batches), default=0) + 1,
            first_uid=state.cursor + 1,
            last_uid=state.cursor,
            size=0,
            prefetched=prefetched,
        )
        state.batches.append(batch)
        self.store.save()
        return batch, Job("dry_run", batch.id, message="finding the next emails")

    def _dry_run_work(self, batch: Batch, size: int, job: Job) -> Callable[[], Any]:
        async def work() -> None:
            try:
                await self._dry_run(batch, size, job)
            except Exception as e:
                with self.store.lock:
                    if batch.status == BatchStatus.DRY_RUN:
                        batch.status, batch.error = BatchStatus.FAILED, str(e)
                        batch.finished_at = utcnow()
                        self.store.save()
                raise

        return work

    def resume(self) -> None:
        """On startup: prepare the next batch if one is under review (a
        restart interrupts any background dry run)."""
        self._maybe_prefetch()

    def _maybe_prefetch(self) -> None:
        """Dry-run the next batch in the background while the open one is
        being reviewed: only when exactly one batch is open and ready, no
        prefetch is running, and unreviewed emails are left."""
        if not self.prefetch:
            return
        with self.store.lock:
            open_batches = self.store.state.open_batches
            if (
                len(open_batches) != 1
                or open_batches[0].status != BatchStatus.READY
                or not open_batches[0].remaining_after
                or (self.prefetch_job and self.prefetch_job.running)
            ):
                return
            size = self._batch_size
            batch, job = self._new_batch(prefetched=True)
            job.message = f"preparing batch {batch.id} in the background"
        logger.info("Prefetching batch %s (%s emails)", batch.id, size)
        self._start(job, self._dry_run_work(batch, size, job), background=True)

    async def _dry_run(self, batch: Batch, size: int, job: Job) -> None:
        state = self.store.state
        known = {b.uidvalidity for b in state.batches if b.uidvalidity} - {None}
        survey = await self.ops.survey(state.cursor, size)
        if known and survey.uidvalidity not in known:
            raise RejectedError(
                "the INBOX was renumbered (UIDVALIDITY changed) since earlier "
                "batches; start over with a new state directory"
            )
        if not survey.uids:
            raise RejectedError("no unreviewed emails left")
        directory = self.store.dir(batch.id)
        uids_path = directory / "uids.txt"
        uids_path.write_text("".join(f"{u}\n" for u in survey.uids))
        with self.store.lock:
            if batch.status != BatchStatus.DRY_RUN:  # discarded meanwhile
                job.message = f"batch {batch.id} was discarded"
                return
            batch.first_uid, batch.last_uid = survey.uids[0], survey.uids[-1]
            batch.size, batch.uidvalidity = len(survey.uids), survey.uidvalidity
            batch.remaining_after = survey.remaining_after
            self.store.save()
        job.message = f"dry run of {len(survey.uids)} emails"
        total = len(survey.uids)

        def progress(counts: dict[str, Any]) -> None:
            job.progress = {**counts, "total": total}

        await self.ops.dry_run(uids_path, directory / "report.jsonl", progress)
        rows = self.store.report_rows(batch.id)
        with self.store.lock:
            if batch.status != BatchStatus.DRY_RUN:
                job.message = f"batch {batch.id} was discarded"
                return
            batch.proposed = sum(r.get("operation") == "delete" for r in rows)
            batch.status = BatchStatus.READY
            self.store.save()
        job.message = (
            f"{batch.proposed} proposed deletes in {batch.size} emails; "
            f"{survey.remaining_after} unreviewed after this batch"
        )

    def delete(self, batch_id: int, uids: list[str]) -> Batch:
        with self.store.lock:
            self._check_idle()
            batch = self._reviewable(batch_id)
            proposed = {
                str(r["uid"])
                for r in self.store.report_rows(batch_id)
                if r.get("operation") == "delete"
            }
            marked = sorted({str(u) for u in uids}, key=int)
            if outside := [u for u in marked if u not in proposed]:
                raise RejectedError(
                    f"{len(outside)} UIDs are not proposed deletes of batch "
                    f"{batch_id} (e.g. {outside[0]})"
                )
            path = self.store.dir(batch_id) / "delete.txt"
            path.write_text("".join(f"{u}\n" for u in marked))
            batch.marked = len(marked)
            if marked:
                batch.status = BatchStatus.DELETING
                job = Job("delete", batch_id, message=f"deleting {len(marked)} emails")
            else:  # nothing to delete: the batch is simply finished
                batch.status, batch.finished_at = BatchStatus.DONE, utcnow()
                self.job = Job("delete", batch_id, running=False, message="kept all")
            self.store.save()
        if not marked:
            self._maybe_prefetch()
            return batch

        async def work() -> None:
            try:
                await self._delete(batch, set(marked), path, job)
            except Exception as e:
                with self.store.lock:
                    batch.status, batch.error = BatchStatus.READY, str(e)
                    self.store.save()
                raise

        self._start(job, work)
        return batch

    async def _delete(
        self, batch: Batch, marked: set[str], path: Path, job: Job
    ) -> None:
        validity, _ = await self.ops.inbox()
        if batch.uidvalidity and validity != batch.uidvalidity:
            raise RejectedError(
                "the INBOX was renumbered since this batch's dry run "
                "(UIDVALIDITY changed): nothing was deleted"
            )
        report = self.store.dir(batch.id) / "deleted.jsonl"
        await self.ops.delete(path, report)
        deleted = {
            str(json.loads(line)["uid"])
            for line in (report.read_text().splitlines() if report.exists() else [])
            if line and json.loads(line).get("operation") == "delete"
        }
        if not deleted <= marked:  # cannot happen with --only-uids; never hide it
            raise RejectedError(
                f"deleted UIDs outside the marked set: {deleted - marked}"
            )
        _, inbox = await self.ops.inbox()
        with self.store.lock:
            self.store.save_unsubscribe(batch.id)
            batch.deleted = len(deleted)
            batch.remaining = len(marked & inbox)
            batch.inbox_after = len(inbox)
            batch.status, batch.finished_at = BatchStatus.DONE, utcnow()
            batch.error = None
            self.store.save()
        job.message = (
            f"deleted {batch.deleted} of {len(marked)} marked; "
            f"{batch.remaining} still in the INBOX; INBOX now {len(inbox)}"
        )

    # -- training ----------------------------------------------------------

    def start_sampling(self, count: int) -> None:
        if not 1 <= count <= 1000:
            raise RejectedError("sample between 1 and 1000 emails at a time")
        with self.store.lock:
            self._check_idle()
            job = Job("sample", 0, message=f"sampling {count} emails (read-only)")

        async def work() -> None:
            from .labeling import Sample, append_jsonl  # noqa: PLC0415

            existing = {s.uid for s in self.training.samples()}
            emails = await self.ops.sample(count, len(existing) + 1, existing)
            sampled_at = utcnow()
            for e in emails:
                append_jsonl(
                    self.training.samples_path,
                    Sample(uid=e.uid, sampled_at=sampled_at, email=e),
                )
            job.message = f"added {len(emails)} emails to label"

        self._start(job, work)

    def save_label(self, body: dict[str, Any]) -> dict[str, Any]:
        from .features import Lifetime  # noqa: PLC0415
        from .labeling import CATEGORIES, Label, Loss, append_jsonl  # noqa: PLC0415

        uid = str(body.get("uid", ""))
        if uid not in {s.uid for s in self.training.samples()}:
            raise RejectedError(f"no sampled email {uid!r}")
        category = str(body.get("category", "other"))
        if category not in CATEGORIES:
            raise RejectedError(f"unknown category {category!r}")
        try:
            label = Label(
                uid=uid,
                labeler=TrainingStore.LABELER,
                action=Decision(str(body.get("action"))),
                lifetime=Lifetime(body.get("lifetime", "forever")),
                category=category,
                loss=Loss(body.get("loss", "none")),
                note=str(body.get("note", ""))[:500],
            )
        except ValueError as e:
            raise RejectedError(str(e)) from None
        append_jsonl(self.training.labels_path, label)
        return label.model_dump(mode="json")

    def start_training(self) -> None:
        with self.store.lock:
            self._check_idle()
            if not self.training.summary()["can_train"]:
                raise RejectedError(
                    f"label at least {TrainingStore.MIN_EACH} keeps and "
                    f"{TrainingStore.MIN_EACH} deletes first"
                )
            job = Job("train", 0, message="training the combiner")

        async def work() -> None:
            from . import ai_labels  # noqa: PLC0415
            from .labeling import train_combiner  # noqa: PLC0415

            labels = self.training.labels()
            ai_examples = ai_labels.load(
                self.config.ai_labels_path if self.config else None,
                exclude=set(labels),
            )
            combiner = await asyncio.to_thread(
                train_combiner,
                self.training.samples(),
                [labels],
                self.config,
                ai_examples=ai_examples,
            )
            combiner.save(self.training.combiner_path)
            self.ops.set_combiner(self.training.combiner_path)
            self.combiner_path = str(self.training.combiner_path)
            m = combiner.metrics
            job.message = (
                f"trained on {combiner.trained_on} emails"
                + (f" ({len(ai_examples)} labelled by the AI)" if ai_examples else "")
                + ": "
                f"{m.get('hand_false_deletes', m['false_deletes']):.0f} wrong deletes "
                "of your labels in cross-validation, "
                f"{m['deletes_caught']:.0f}/{m['delete_examples']:.0f} "
                "deletable caught; "
                "used from the next batch"
            )

        self._start(job, work)

    def training_samples(self) -> list[dict[str, Any]]:
        """Samples with their label (if any), trimmed for the labelling page."""
        from .text_utils import compact_urls  # noqa: PLC0415

        labels = self.training.labels()
        out = []
        for s in self.training.samples():
            e = s.email
            label = labels.get(s.uid)
            out.append(
                {
                    "uid": s.uid,
                    "sender": e.sender,
                    "subject": e.subject,
                    "date": e.date.isoformat(),
                    "sampled_at": s.sampled_at.isoformat(),
                    "attachments": e.attachments,
                    "body": compact_urls(" ".join(e.body.split()))[:2000],
                    "label": label.model_dump(mode="json") if label else None,
                }
            )
        return out

    def discard(self, batch_id: int) -> Batch:
        """Drop the batch under review without deleting. The batch prepared
        after it is dropped too, so the discarded emails are offered again in
        order (a running prefetch finishes unused)."""
        with self.store.lock:
            self._check_idle()
            batch = self._reviewable(batch_id)
            later = self.store.state.next_batch  # before this one closes
            now = utcnow()
            batch.status, batch.finished_at = BatchStatus.DISCARDED, now
            if later:
                later.status, later.finished_at = BatchStatus.DISCARDED, now
                later.error = f"dropped with batch {batch_id}"
            self.store.save()
            return batch

    def _reviewable(self, batch_id: int) -> Batch:
        """The batch under review, ready for a decision (store lock held)."""
        batch = self._batch(batch_id)
        if batch.status != BatchStatus.READY:
            raise RejectedError(f"batch {batch_id} is {batch.status}, not ready")
        if batch is not self.store.state.open_batch:
            raise RejectedError(
                f"batch {batch_id} comes after the batch under review; "
                "finish that one first"
            )
        return batch

    def _batch(self, batch_id: int) -> Batch:
        try:
            return self.store.state.batch(batch_id)
        except KeyError:
            raise RejectedError(f"no batch {batch_id}") from None

    def unsubscribe(self, batch_id: int) -> dict[str, Any]:
        """Per-sender unsubscribe links for a batch (shown, never visited)."""
        with self.store.lock:
            return self.store.unsubscribe(self._batch(batch_id))

    def snapshot(self) -> dict[str, Any]:
        with self.store.lock:
            state = self.store.state
            return {
                "email": state.email,
                "batches": [b.model_dump(mode="json") for b in state.batches],
                "open_batch": state.open_batch.id if state.open_batch else None,
                "next_batch": state.next_batch.id if state.next_batch else None,
                "prefetch": {
                    "enabled": self.prefetch,
                    "running": bool(self.prefetch_job and self.prefetch_job.running),
                    "error": self.prefetch_job.error if self.prefetch_job else None,
                    "progress": (
                        self.prefetch_job.progress if self.prefetch_job else None
                    ),
                },
                "cursor": state.cursor,
                "totals": self.store.totals(),
                "training": self.training.summary(),
                "combiner_active": bool(self.combiner_path),
                "job": self.job.as_dict() if self.job else None,
            }


# ---------------------------------------------------------------------------
# HTTP server
# ---------------------------------------------------------------------------

PAGE = "review.html"
MAX_BODY = 2_000_000


def page_html(token: str, settings: dict[str, Any]) -> bytes:
    template = resources.files("inbox_reaper.web").joinpath(PAGE).read_text()
    boot = json.dumps({"token": token, **settings}).replace("<", "\\u003c")
    return template.replace("/*__BOOT__*/null", boot).encode()


def _delete_request(body: dict[str, Any]) -> list[str]:
    """UIDs from a delete request, which must carry explicit confirmation."""
    uids = body.get("uids")
    if not isinstance(uids, list):
        raise RejectedError("expected a list of uids")
    if body.get("confirm") != "delete":
        raise RejectedError("deleting needs explicit confirmation")
    return [str(u) for u in uids]


class ReviewHandler(BaseHTTPRequestHandler):
    server: "ReviewServer"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        logger.debug("%s %s", self.address_string(), format % args)

    # -- plumbing ----------------------------------------------------------

    def _send(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(body)

    def _json(self, status: int, data: Any) -> None:
        self._send(status, json.dumps(data).encode(), "application/json")

    def _error(self, status: HTTPStatus, message: str) -> None:
        self._json(status, {"error": message})

    def _host_ok(self) -> bool:
        host = self.headers.get("Host", "")
        port = self.server.server_address[1]
        return host in {f"127.0.0.1:{port}", f"localhost:{port}"}

    def _token_ok(self) -> bool:
        given = self.headers.get("X-Reaper-Token", "")
        return secrets.compare_digest(given, self.server.token)

    def _body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            raise RejectedError("request too large")
        data = json.loads(self.rfile.read(length) or b"{}")
        if not isinstance(data, dict):
            raise RejectedError("expected a JSON object")
        return data

    def _guard(self) -> bool:
        if not self._host_ok():
            self._error(HTTPStatus.FORBIDDEN, "bad host")
            return False
        if self.path.startswith("/api/") and not self._token_ok():
            self._error(HTTPStatus.FORBIDDEN, "missing or wrong token")
            return False
        return True

    # -- routes ------------------------------------------------------------

    def do_GET(self) -> None:
        if not self._guard():
            return
        service = self.server.service
        parts = self.path.split("?")[0].strip("/").split("/")
        if parts == [""]:
            self._send(
                HTTPStatus.OK,
                page_html(self.server.token, self.server.settings),
                "text/html; charset=utf-8",
            )
        elif parts == ["api", "state"]:
            self._json(HTTPStatus.OK, service.snapshot())
        elif parts == ["api", "training", "samples"]:
            self._json(HTTPStatus.OK, service.training_samples())
        elif parts[:2] == ["api", "batches"] and parts[3:] in (
            ["report"],
            ["unsubscribe"],
        ):
            try:
                batch_id = int(parts[2])
                service._batch(batch_id)
            except (ValueError, RejectedError):
                self._error(HTTPStatus.NOT_FOUND, "no such batch")
                return
            if parts[3] == "report":
                self._json(HTTPStatus.OK, service.store.report_rows(batch_id))
            else:
                self._json(HTTPStatus.OK, service.unsubscribe(batch_id))
        else:
            self._error(HTTPStatus.NOT_FOUND, "not found")

    def do_POST(self) -> None:
        if not self._guard():
            return
        service = self.server.service
        parts = self.path.split("?")[0].strip("/").split("/")
        try:
            body = self._body()
            result: Any
            if parts == ["api", "batches"]:
                size = int(body.get("size", self.server.settings["batch_size"]))
                result = service.start_batch(size)
            elif parts == ["api", "training", "sample"]:
                service.start_sampling(int(body.get("count", 100)))
                result = {"ok": True}
            elif parts == ["api", "training", "labels"]:
                result = service.save_label(body)
            elif parts == ["api", "training", "train"]:
                service.start_training()
                result = {"ok": True}
            elif len(parts) == 4 and parts[:2] == ["api", "batches"]:
                batch_id = int(parts[2])
                if parts[3] == "delete":
                    result = service.delete(batch_id, _delete_request(body))
                elif parts[3] == "discard":
                    result = service.discard(batch_id)
                else:
                    self._error(HTTPStatus.NOT_FOUND, "not found")
                    return
            else:
                self._error(HTTPStatus.NOT_FOUND, "not found")
                return
        except BusyError as e:
            self._error(HTTPStatus.CONFLICT, str(e))
            return
        except (RejectedError, ValueError, json.JSONDecodeError) as e:
            self._error(HTTPStatus.BAD_REQUEST, str(e))
            return
        if isinstance(result, BaseModel):
            result = result.model_dump(mode="json")
        self._json(HTTPStatus.OK, result)


class ReviewServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, service: ReviewService, settings: dict[str, Any], port: int = 0):
        super().__init__(("127.0.0.1", port), ReviewHandler)
        self.service = service
        self.settings = settings
        self.token = secrets.token_urlsafe(32)

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server_address[1]}/"


def account_dir(email: str) -> Path:
    """Per-account data: review/ (batches), training/ (samples, labels),
    combiner.json."""
    safe = "".join(c if c.isalnum() or c in "@._-" else "_" for c in email)
    return Path.home() / ".inbox-reaper" / safe


def default_state_dir(email: str) -> Path:
    return account_dir(email) / "review"


def serve(
    config: Config,
    *,
    state_dir: Path | None = None,
    port: int = 0,
    batch_size: int = DEFAULT_BATCH_SIZE,
    open_browser: bool = True,
    prefetch: bool = True,
) -> None:
    """Run the review app until interrupted."""
    from .agents import ai_models  # noqa: PLC0415
    from .labeling import CATEGORIES  # noqa: PLC0415

    store = ReviewStore(state_dir or default_state_dir(config.email), config.email)
    training = TrainingStore(
        store.root.parent / "training", store.root.parent / "combiner.json"
    )
    # A combiner trained in the app is used when none is given explicitly
    if not config.combiner_path and training.combiner_path.exists():
        config = config.model_copy(
            update={"combiner_path": str(training.combiner_path)}
        )
        print(f"Using the combiner trained here: {training.combiner_path}")
    service = ReviewService(store, IMAPOps(config), training, config, prefetch=prefetch)
    service._batch_size = batch_size
    service.resume()
    settings = {
        "email": config.email,
        "batch_size": batch_size,
        "max_batch_size": MAX_BATCH_SIZE,
        "prefetch": prefetch,
        "ai": config.use_ai,
        "ai_backend": config.ai_backend if config.use_ai else None,
        "ai_models": ai_models(config) if config.use_ai else [],
        "categories": list(CATEGORIES),
    }
    server = ReviewServer(service, settings, port)
    print(f"Review app for {config.email}: {server.url}")
    print(f"Batch data: {store.root}")
    print("Press Ctrl-C to stop.")
    if open_browser:
        webbrowser.open(server.url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping (waiting for running jobs to finish)...")
        service.wait(timeout=600)
    finally:
        server.server_close()
