"""Tests for IMAP response parsing and message extraction (no network)."""

import asyncio
import email
import json
from email.message import EmailMessage
from unittest.mock import AsyncMock

import pytest

from inbox_reaper.agents import ai_messages
from inbox_reaper.imap_client import (
    MAX_BODY_CHARS,
    AsyncIMAPClient,
    IMAPConnectionError,
    parse_fetch_literals,
)
from inbox_reaper.unsubscribe import parse_list_unsubscribe


def make_client() -> AsyncIMAPClient:
    return AsyncIMAPClient("me@example.com", "token", provider="gmail")


def raw_message(**headers: str) -> bytes:
    msg = EmailMessage()
    msg["From"] = headers.get("From", "Sender <sender@example.com>")
    msg["Subject"] = headers.get("Subject", "Hello")
    msg["Date"] = "Mon, 06 Jan 2025 10:00:00 +0000"
    if "List-Unsubscribe" in headers:
        msg["List-Unsubscribe"] = headers["List-Unsubscribe"]
    msg.set_content(headers.get("Body", "Plain body"))
    return msg.as_bytes()


class TestParseFetchLiterals:
    def test_uid_before_literal(self):
        lines = [
            b"1 FETCH (UID 101 BODY[] {5}",
            bytearray(b"first"),
            b")",
            b"2 FETCH (UID 102 BODY[] {6}",
            bytearray(b"second"),
            b")",
            b"Success",
        ]
        assert parse_fetch_literals(lines) == {"101": b"first", "102": b"second"}

    def test_uid_after_literal(self):
        lines = [
            b"1 FETCH (BODY[] {5}",
            bytearray(b"first"),
            b" UID 101)",
            b"2 FETCH (BODY[] {6}",
            bytearray(b"second"),
            b" UID 102 FLAGS (\\Seen))",
        ]
        assert parse_fetch_literals(lines) == {"101": b"first", "102": b"second"}

    def test_short_literals_are_kept(self):
        # The old parser dropped any literal of 100 bytes or fewer
        lines = [b"1 FETCH (UID 7 BODY[HEADER] {9}", bytearray(b"Subject:x"), b")"]
        assert parse_fetch_literals(lines) == {"7": b"Subject:x"}

    def test_ignores_status_lines(self):
        assert parse_fetch_literals([b"FETCH completed"]) == {}


class TestMessageParsing:
    def test_parse_message_fields(self):
        msg = make_client()._parse_message(
            "5",
            raw_message(
                Subject="=?utf-8?q?Caf=C3=A9?=",
                **{"List-Unsubscribe": "<mailto:u@example.com>"},
            ),
        )
        assert msg.uid == "5"
        assert msg.subject == "Café"
        assert msg.sender == "Sender <sender@example.com>"
        assert msg.body.strip() == "Plain body"
        assert msg.has_list_unsubscribe is True

    def test_keeps_feature_headers_links_and_pixels(self):
        msg = EmailMessage()
        msg["From"] = "Shop <news@e.shop.example>"
        msg["Subject"] = "Sale"
        msg["Date"] = "Mon, 06 Jan 2025 10:00:00 +0000"
        msg["List-Id"] = "<news.shop.example>"
        msg["Precedence"] = "bulk"
        msg["X-Github-Reason"] = "mention"
        msg["Received"] = "from relay.example (dropped: routing header)"
        msg.set_content("See https://shop.example/plain")
        msg.add_alternative(
            '<p>Sale <a href="https://click.e.shop.example/t?u=1">shop</a></p>'
            '<img src="logo.png"><img src="p.gif" width="1" height="1">',
            subtype="html",
        )
        email = make_client()._parse_message("9", msg.as_bytes())
        assert email.headers == {
            "list-id": "<news.shop.example>",
            "precedence": "bulk",
            "x-github-reason": "mention",
        }
        # HTML links win over plain-text URLs
        assert email.links == ["https://click.e.shop.example/t?u=1"]
        assert (email.image_count, email.tracking_pixels) == (2, 1)

    def test_plain_text_links_when_no_html(self):
        email = make_client()._parse_message(
            "9", raw_message(Body="Track it at https://carrier.example/t/123 today")
        )
        assert email.links == ["https://carrier.example/t/123"]
        assert "[link: carrier.example]" in email.body

    def test_list_unsubscribe_absent(self):
        msg = make_client()._parse_message("5", raw_message())
        assert msg.has_list_unsubscribe is False

    def test_html_body_is_stripped_and_keeps_footer(self):
        msg = EmailMessage()
        msg["From"] = "shop@example.com"
        msg.set_content("x")
        style = "<style>" + ("p{color:red}" * 500) + "</style>"
        filler = "<p>" + ("Lots of content. " * 1000) + "</p>"
        msg.add_alternative(
            f"<html><head>{style}</head><body>{filler}"
            "<a href='#'>Unsubscribe</a></body></html>",
            subtype="html",
        )
        # Drop the text/plain part so the HTML fallback is used
        msg.get_payload().pop(0)

        body = make_client()._extract_body(email.message_from_bytes(msg.as_bytes()))

        assert "<" not in body
        assert "color:red" not in body
        assert body.endswith("Unsubscribe")
        assert len(body) <= MAX_BODY_CHARS

    def test_blank_plain_part_falls_back_to_html(self):
        msg = EmailMessage()
        msg.set_content("\r\n")
        msg.add_alternative("<p>The schedule is here</p>", subtype="html")
        body = make_client()._extract_body(email.message_from_bytes(msg.as_bytes()))
        assert body == "The schedule is here"

    def test_nested_mime_headers_and_css_are_dropped(self):
        msg = EmailMessage()
        msg.set_content(
            "Content-Type: text/plain; charset=UTF-8\r\n"
            "Content-Transfer-Encoding: 7bit\r\n\r\n"
            "span {font-family: Arial !important;}\nToday's Deliveries"
        )
        body = make_client()._extract_body(email.message_from_bytes(msg.as_bytes()))
        assert body.strip() == "Today's Deliveries"

    def test_respects_declared_charset(self):
        msg = EmailMessage()
        msg.set_content("Grüße", charset="iso-8859-1", cte="8bit")
        body = make_client()._extract_body(email.message_from_bytes(msg.as_bytes()))
        assert body.strip() == "Grüße"


class TestFetchMessages:
    async def _client_with_response(self, result: str, lines: list) -> AsyncIMAPClient:
        client = make_client()
        client.client = AsyncMock()
        client.client.uid.return_value = AsyncMock(result=result, lines=lines)
        return client

    @pytest.mark.parametrize("uids", [["1", "2"]])
    def test_batches_into_single_fetch(self, uids):

        lines = []
        for uid in uids:
            lines += [f"{uid} FETCH (UID {uid} BODY[] {{1}}".encode()]
            lines += [bytearray(raw_message(Subject=f"S{uid}")), b")"]

        async def run():
            client = await self._client_with_response("OK", lines)
            messages = await client.fetch_messages(uids)
            return client, messages

        client, messages = asyncio.run(run())

        assert client.client.uid.await_count == 1
        args = client.client.uid.await_args.args
        assert args[:2] == ("fetch", "1,2")
        assert "BODY.PEEK[]" in args[2]
        assert {m.subject for m in messages.values()} == {"S1", "S2"}

    def test_timeout_raises_connection_error(self):

        async def run():
            client = make_client()
            client.timeout = 0.01
            client.client = AsyncMock()

            async def hang(*args):
                await asyncio.sleep(1)

            client.client.uid.side_effect = hang
            await client.fetch_messages(["1"])

        with pytest.raises(IMAPConnectionError):
            asyncio.run(run())


class TestDeleteEmails:
    def client(self, capabilities: set[str]) -> AsyncIMAPClient:
        client = AsyncIMAPClient("me@example.com", "token", provider="outlook")
        imap = AsyncMock()
        imap.has_capability = lambda c: c in capabilities
        ok = AsyncMock(result="OK", lines=[])
        imap.uid.return_value = ok
        imap.expunge.return_value = ok
        client.client = imap
        return client

    def test_expunges_only_our_uids_with_uidplus(self):
        client = self.client({"UIDPLUS"})
        assert asyncio.run(client.delete_emails(["5", "9"])) == 2
        calls = [c.args for c in client.client.uid.call_args_list]
        assert calls == [("store", "5,9", "+FLAGS", r"(\Deleted)"), ("expunge", "5,9")]
        client.client.expunge.assert_not_called()

    def test_plain_expunge_without_uidplus(self):
        client = self.client(set())
        asyncio.run(client.delete_emails(["5"]))
        client.client.expunge.assert_awaited_once()


class TestListUnsubscribe:
    def parse(self, value: str, post: str | None = None):
        msg = EmailMessage()
        msg["From"] = "Shop <news@shop.example>"
        msg["Subject"] = "Deals"
        msg["Date"] = "Mon, 06 Jan 2025 10:00:00 +0000"
        msg["List-Unsubscribe"] = value
        if post is not None:
            msg["List-Unsubscribe-Post"] = post
        msg.set_content("Save 50%")
        return make_client()._parse_message("1", msg.as_bytes())

    def test_https_and_mailto_with_one_click(self):
        msg = self.parse(
            "<mailto:unsub@shop.example?subject=unsubscribe>, "
            "<https://shop.example/u?id=42>",
            "List-Unsubscribe=One-Click",
        )
        assert msg.has_list_unsubscribe is True
        assert msg.unsubscribe is not None
        assert msg.unsubscribe.https == ["https://shop.example/u?id=42"]
        assert msg.unsubscribe.mailto == [
            "mailto:unsub@shop.example?subject=unsubscribe"
        ]
        assert msg.unsubscribe.one_click is True

    def test_mailto_only_is_never_one_click(self):
        msg = self.parse("<mailto:u@shop.example>", "List-Unsubscribe=One-Click")
        assert msg.unsubscribe is not None
        assert msg.unsubscribe.one_click is False

    def test_unsafe_schemes_are_dropped(self):
        msg = self.parse(
            "<http://shop.example/u>, <javascript:alert(1)>, <data:text/html,x>"
        )
        assert msg.has_list_unsubscribe is True
        assert msg.unsubscribe is None

    def test_absent(self):
        msg = make_client()._parse_message("1", raw_message())
        assert msg.unsubscribe is None


class TestParseListUnsubscribe:
    def test_folded_and_unbracketed_values(self):
        folded = parse_list_unsubscribe("<https://shop.example/u?\r\n a=1>")
        assert folded is not None and folded.https == ["https://shop.example/u?a=1"]
        bare = parse_list_unsubscribe("https://shop.example/u, mailto:u@shop.example")
        assert bare is not None
        assert (bare.https, bare.mailto) == (
            ["https://shop.example/u"],
            ["mailto:u@shop.example"],
        )

    def test_duplicates_and_junk(self):
        u = parse_list_unsubscribe("<https://a.example/x>, <https://a.example/x>")
        assert u is not None and u.https == ["https://a.example/x"]
        assert parse_list_unsubscribe("") is None
        assert parse_list_unsubscribe("<https://>") is None
        assert parse_list_unsubscribe(f"<https://a.example/{'x' * 3000}>") is None
        assert parse_list_unsubscribe('<https://a.example/"onclick=x>') is None

    def test_links_are_not_in_the_ai_prompt(self):
        msg = TestListUnsubscribe().parse(
            "<https://secret-unsub.example/token123>", "List-Unsubscribe=One-Click"
        )
        assert msg.unsubscribe is not None
        prompt = json.dumps(ai_messages(msg))
        assert "secret-unsub" not in prompt and "token123" not in prompt
