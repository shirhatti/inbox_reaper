# Inbox Reaper for Mac

A native SwiftUI app with the same engine as the Python tool, ported to Swift.
Local models run in the app with [mlx-swift](https://github.com/ml-explore/mlx-swift).
It uses the same data folder (`~/.inbox-reaper/<email>/`), so don't run both at once.

```bash
scripts/build-app.sh --install   # build, sign, copy to /Applications
```

Building needs Xcode with the Metal toolchain
(`xcodebuild -downloadComponent MetalToolchain`), and macOS 26 on Apple silicon.

- `Sources/ReaperCore`: parsing, rules, combiner, Claude, IMAP, sign-in, pages
- `Sources/ReaperMLX`: on-device yes/no classifier
- `Sources/InboxReaper`: the interface
- `Sources/reaper-check` and `scripts/parity.py`: compare decisions with Python's.
  Their files hold email text, so delete them afterwards.

`Similarity.swift` compares emails by their words. The Train tab uses it to pick
varied emails to label (a quarter stay random, to measure accuracy on). It can also
adjust the on-device model's answers, which is off (`similarity` in `mac-app.json`)
until it's shown to help on new labels:

```bash
reaper-check labels ~/.inbox-reaper/<email> mlx-community/Qwen3.5-4B-MLX-4bit scores.json 2026-12-22T00:00:00Z
```

What the interface calls a page is a "batch" on disk, the name the Python tool uses.

Test with a copy of the data by setting `INBOX_REAPER_HOME`. Run the tests with:

```bash
xcodebuild -scheme InboxReaper-Package -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/dd-test -skipMacroValidation -only-testing:ReaperCoreTests test
```
