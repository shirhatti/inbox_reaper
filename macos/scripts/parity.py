"""Write what the Python engine computes for some emails, for `reaper-check parity`.

    uv run python macos/scripts/parity.py ACCOUNT_DIR OUT.jsonl [--raw N]

Without --raw it uses the account's stored samples. With it, N random INBOX
messages are fetched read-only and their raw bytes included, so parsing is
compared too. The output holds email text: delete it afterwards.
"""

import argparse
import asyncio
import base64
import json
import random
from pathlib import Path

from inbox_reaper.agents import question_messages
from inbox_reaper.ai_cache import verdict_key
from inbox_reaper.combiner import Combiner
from inbox_reaper.features import FeatureContext, describe_features, extract_features
from inbox_reaper.imap_client import AsyncIMAPClient, parse_fetch_literals
from inbox_reaper.langgraph_streaming import IMAPSession, classify_deterministic
from inbox_reaper.state import Config, Email
from inbox_reaper.timeutil import utcnow


async def fetch_raw(
    address: str, count: int, seed: int
) -> dict[str, tuple[Email, bytes]]:
    out: dict[str, tuple[Email, bytes]] = {}
    async with IMAPSession(address) as session:
        uids = await session.run(lambda c: c.search_uids("ALL"))
        picked = random.Random(seed).sample(uids, min(count, len(uids)))
        for i in range(0, len(picked), 25):
            batch = picked[i : i + 25]

            async def get(c: AsyncIMAPClient, batch: list[str] = batch) -> None:
                assert c.client is not None
                r = await c.client.uid("fetch", ",".join(batch), "(UID BODY.PEEK[])")
                for uid, raw in parse_fetch_literals(r.lines).items():
                    out[uid] = (c._parse_message(uid, raw), raw)

            await session.run(get)
    return out


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("account", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--raw", type=int, default=0)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args()

    address = args.account.name
    config = Config(email=address)
    combiner = Combiner.load(args.account / "combiner.json")
    now = utcnow()
    emails: list[tuple[Email, bytes | None]]
    if args.raw:
        found = asyncio.run(fetch_raw(address, args.raw, args.seed))
        emails = list(found.values())
    else:
        lines = (args.account / "training/samples.jsonl").read_text().splitlines()
        emails = [(Email.model_validate(json.loads(x)["email"]), None) for x in lines]

    with args.out.open("w") as f:
        for email, raw in emails:
            features = extract_features(email, FeatureContext(config=config, now=now))
            signals = describe_features(features)
            found_decision = classify_deterministic(
                email, config, None, heuristics=False, now=now
            )
            verdict, _ = combiner.decide(features)
            decision = None
            if found_decision:
                decision = f"{found_decision.decision}:{found_decision.reason}"
            elif verdict:
                decision = f"{verdict}:combiner"
            messages = question_messages(email, signals, "keep_or_delete", address)
            row = {
                "email": email.model_dump(mode="json"),
                "raw": base64.b64encode(raw).decode() if raw else None,
                "now": now.isoformat(),
                "features": features,
                "signals": signals,
                "probability": combiner.probability(features),
                "decision": decision,
                "key": verdict_key("claude-sonnet-5-5", "low", messages),
            }
            f.write(json.dumps(row) + "\n")
    print(f"{len(emails)} emails -> {args.out}")


if __name__ == "__main__":
    main()
