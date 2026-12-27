# Inbox Reaper for Mac

A native SwiftUI app with the same engine as the Python tool, ported to Swift.
Local models run in the app with [mlx-swift](https://github.com/ml-explore/mlx-swift).
It uses the same data folder (`~/.inbox-reaper/<email>/`), so don't run both at once.

```bash
scripts/build-app.sh --install   # build, sign, copy to /Applications
```

Building needs Xcode with the Metal toolchain
(`xcodebuild -downloadComponent MetalToolchain`), and macOS 26 on Apple silicon.

- `Sources/ReaperCore`: parsing, rules, combiner, Claude, IMAP, sign-in, scans.
  `Senders.swift` holds your decisions and is the only code that moves emails
- `Sources/ReaperMLX`: on-device yes/no classifier
- `Sources/InboxReaper`: the interface
- `Sources/reaper-check` and `scripts/parity.py`: compare decisions with Python's.
  Their files hold email text, so delete them afterwards.

Gmail and Outlook sign in through the browser. AOL uses an app password, and its
`export` server, because the normal one shows only 10,000 emails per folder.

You decide by sender, over everything scanned so far. Decisions are kept in
`senders.json` and offered again for later scans, but nothing moves until you say so.
Undo moves emails from Trash back to the INBOX, where they get new numbers; the app
confirms each delete until an undo has worked once on the account.

Home charts how many emails arrive a day and how many reach the inbox (7-day averages),
over four quests: quiet the inbox, clear the old junk, sharpen search and free up space.
Each shows its next step and a level worked out from the mail itself, so keeping a sender
counts as much as deleting it. The graph uses
the server's arrival dates (`INTERNALDATE`), so it needs no scan. Sizes also come from
standard IMAP (`RFC822.SIZE`, and `QUOTA` where the server has it). Space is only freed once Trash is
emptied. The biggest emails include archived ones, found by the server's special-use
folders (RFC 6154). Sent mail is left out: anything also in Sent, from the account
itself, or without a Message-ID is skipped. Undo returns an email to its own folder.
If the server has trouble listing the archive, the app tries again by itself. Home also
totals the emails moved to Trash so far, less those put back.
Old clutter goes to Trash in parts of 500 that can be stopped and undone separately. It
leaves out anything that looks like a receipt, a statement or mail from a person.

Everything works from the keyboard; each page lists its keys at the bottom. D accepts a
sender's suggestions without asking. Each delete starts 30 seconds after its decision,
so Undo (⌘Z) before then costs nothing and the mail server isn't touched. Bigger deletes
ask first (Return for yes, Escape for no) until Undo has brought emails back once on the
account. Automatic deleting
and unsubscribing are switched in Settings, under Cleanup.

Senders that only take unsubscribe emails get one over SMTP, with the account's own
sign-in, when you click Send Email: one recipient, and the subject and text from their
link. The app asks each time until you tell it not to,
and always asks when the address may be a person's. It first checks DNS that the
address's domain still takes mail, and doesn't send if not.

Senders are listed by how much future mail deciding them is likely to stop, from how
often they've written lately. Those silent for over a year are set aside in one
group, and the app doesn't unsubscribe from them. The Old Senders tab lists those that left
20 emails or more, biggest first, to free space and tidy search. It judges each sender as a
whole: if all it sent was notifications or ads, nearly everything is suggested, less
anything that may be a receipt, a record or a message from a person. What you pick is
remembered, so a move that fails or is cut short carries on later.

With Always Do This on (or the switch in Settings), new mail from senders you chose to delete goes to Trash by
itself; the app looks for new mail every half hour while it's open. What Undo brings
back stays. Old notices gathers delivery updates, statement notices and calendar
reminders over 30 days old, to delete together.

Deleting a sender's emails also unsubscribes you, once they've moved, when the newest
deleted email has a one-click link (RFC 8058): a fixed POST to that https link, with no
cookies or redirects. Senders that also send mail worth keeping, and possible debt, safety
or government notices, are left to you. Results are kept in `unsubscribed.jsonl` and shown
under Unsubscribe. Settings turns it off. After you open
a sender's own page, its row stays highlighted until you mark it done. Undoing a delete later doesn't resubscribe you.

The on-device model reads the sender, the subject, the first 200 characters and a summary of the
automated checks, which look at the whole email. Claude reads more of the body. Once an account has 1,000 on-device answers, a small scorer
trained on them decides the clear cases without the model (`fast-path.json` in the account's folder);
one in ten of those still goes to the model as a check.

With the on-device model, or none, the app scans by itself, newest first, in batches of 500 until the
INBOX is done, and carries on when it's next opened. Pausing lasts until you resume. With
Claude it scans only when asked, because that costs money.

Moves wait and try again when the mail server says it's busy, and AOL gets 10 emails at a time: it publishes
no limit, but refuses bigger copies. Decisions waiting to be carried out share those batches. A scan that hits a server fault carries on by itself after a minute or more.

There's no screen for labelling or training now; the engine still has both. Training > Save 300 Recent
Emails to Label writes a random pick, weighted to newer mail, to `training/samples.jsonl`.
`Similarity.swift` compares emails by their words. It can
adjust the on-device model's answers, which is off (`similarity` in `mac-app.json`)
until it's shown to help on new labels:

```bash
reaper-check labels ~/.inbox-reaper/<email> mlx-community/Qwen3.5-4B-MLX-4bit scores.json 2026-12-22T00:00:00Z
```

Each scan is a "batch" on disk, the name the Python tool uses. That tool scans oldest
first from the last message number scanned, so in an account the app has started it finds
only newer mail.

Test with a copy of the data by setting `INBOX_REAPER_HOME`. Run the tests with:

```bash
xcodebuild -scheme InboxReaper-Package -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/dd-test -skipMacroValidation -only-testing:ReaperCoreTests test
```
