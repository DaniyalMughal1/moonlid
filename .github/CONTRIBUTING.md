# Contributing to Moonlid

Moonlid is a small personal alpha, an independent GPL-3.0 fork of
[MeowDisplay](https://github.com/raiseCatError/meowdisplay) v2.2.0. Issues and
pull requests are welcome at <https://github.com/DaniyalMughal1/moonlid>.

- **Security problems**: never in public. Use the repository's private
  **Security ▸ Report a vulnerability** form (see [SECURITY.md](SECURITY.md)).
- **Bugs**: say which agent you used, how the phone was connected, whether the lid
  was open, and both apps' commits. Remove device names, addresses, pairing codes
  and personal screen content from anything you attach.
- **Code**: keep the upstream security model (pairing, pinned trust, per-device
  input consent) intact. New agent features must start in a dry run or muted state,
  never take commands, paths, scripts or model endpoints from the phone, and never
  claim an outcome the Mac didn't observe.
- **Build and test**: `./generate.sh` (needs `.env`, see `scripts/install.sh --check`),
  then the `OpenSidecarMac` scheme's tests in Xcode, and `SkydiveKit/test.sh` for the
  agent, voice and availability logic. `scripts/tests/install-test.sh` covers the installer's
  signing checks without Xcode or an iPhone. Keep build products out of iCloud-synced folders.
- **Streaming, pairing or input bugs that also happen in MeowDisplay** belong upstream.

By contributing you agree your contribution is licensed under GPL-3.0, like the rest
of the project.
