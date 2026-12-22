# bb1, for coding agents

bb1 is a low-latency remote desktop. One app is host and client on every system.

| Where | What |
|---|---|
| `apps/mac` | The Mac app (Swift). `Sources/BB1Core` is protocol, crypto and Tailscale; `Sources/bb1` is the app. |
| `apps/windows` | The Windows and Linux app (Rust). `src/core` is shared, `src/win` and `src/linux` are the two systems, `src/host` is the Windows host. |
| `apps/ui` | bb1's main window (React), one page all three apps embed. The stream window is native in each app. |
| `protocol` | Test vectors both implementations check themselves against. |
| `docs` | Goals, protocol, limits; `docs/decisions` says why things are the way they are. |

A feature or fix usually belongs in both the Swift and the Rust app. Check the other one before calling it done.

## Releases

**Ship versions, not nightlies.** "Release it", "push an update" or "add it to the new version" means the next `v0.0.x`:

- Add one to the last digit of the newest version: v0.0.1 → v0.0.2 → … → v0.0.9 → v0.0.10.
- Change the first or second digit only when the owner explicitly asks for a bigger release.
- If that version's tag already exists, take the next free one. Never move or replace a published version.
- A nightly (`--publish`) is only for when the owner asks for a test build.

Publishing is public and installed copies offer it right away, so release only when the owner asks. Steps:

1. Set `apps/mac/VERSION` (Windows and Linux use it too).
2. Add `## v<VERSION> — <date>` at the top of the versions in `apps/mac/CHANGELOG.md`. Write for the people using bb1: what was wrong or what's new, in plain words.
3. Commit on `main` and push. For a check without publishing: `gh workflow run release.yml -f notarize=false`.
4. When that's green: `apps/mac/scripts/release.sh --release` (needs zsh). Without zsh, make the checks in `scripts/tag-release.sh` by hand, then push the tag `v<VERSION>`.
5. Watch the Release workflow until it's published, check the files on the release, and give it short, readable notes.

- Updates compare **build numbers** (the commit count), so never rewrite or squash `main`'s history.
- Keep the release file names (`bb1-v<VERSION>-build<N>.zip`, `bb1-windows-…-setup.exe`, `SHA256SUMS`): installed copies look for them.
- The pre-release tagged `0.0.1` is how copies up to nightly-51 reach versions. Leave it up.

More: `docs/07-building-and-running.md`, `docs/decisions/0005-self-update.md`.

## Checking your work

- UI: `cd apps/ui && bun install && bun run build`. `bun run dev` shows it in a browser with sample computers (options in `apps/ui/README.md`).
- Rust: `cd apps/windows && cargo test`. Build `apps/ui` first, since the app embeds it.
- Mac: `cd apps/mac && swift run bb1-selftest`; needs a Mac. Elsewhere, GitHub Actions is the only real compile.
- Say what you didn't test. Screen capture, input, permissions and streaming only show their problems on real computers.

## Things that have bitten us

- **Tailscale on a Mac:** `Tailscale.app`'s program is the app *and* the command-line tool. Set `TAILSCALE_BE_CLI=1` when running it, or it starts as the app and never answers.
- **macOS permission names:** Accessibility is "Device Control and Data Access" in macOS 27 and "System & App Protection Override" from 27.3. Use `Permissions.controlName`, never a fixed name.
- **A failed check isn't a "no":** if bb1 couldn't find something out, say that, and offer another way (sign-in falls back to a 6-digit code).

## Style

- Text in the app is short and plain, for people who aren't technical. Version numbers live in Settings, not on buttons.
- The look is black, white and grey; the logo's face is where the fun goes.
- This repository is public: no names, emails, addresses, keys or logs from real computers in code, docs or commits.
