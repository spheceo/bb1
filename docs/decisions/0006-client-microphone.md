# 0006 — The client's microphone: our own virtual mic on the host

**Status:** accepted for Mac to Mac (2026-12-23), in testing

## Context

The host's sound reaches the client, but nothing went the other way: a dictation app or a call on the host couldn't hear the person sitting at the client.

## Decision

- **Path:** the client sends its microphone as UDP on the video path it already has. Same shape as the host's sound (48 kHz, 16-bit, 5 ms, each packet twice), but mono, packet type 4, with its own key.
- **On the host:** a virtual microphone called **bb1 mic**. bb1 plays into a hidden device; apps record from the visible one. The driver is a modified copy of [BlackHole](https://github.com/ExistentialAudio/BlackHole) (GPL-3, like bb1) in `apps/mac/driver`. Its licence doesn't cover the BlackHole name, so nothing the user sees uses it.
- **Installing:** Settings → Sharing → Microphone → Add. macOS only loads audio devices from `/Library/Audio/Plug-Ins/HAL`, so this asks for the admin password, then restarts macOS's audio (sound stops for a second). An app update never touches it; if a newer bb1 brings a newer driver (a higher `CFBundleVersion`), Settings offers Update.
- **On the client:** a mic button in the stream's title bar. Off by default, remembered per computer. The microphone is only open while the host is taking it.
- **One at a time:** with several viewers, whoever turned it on last is heard; the other one is told.

## Why

- Asking people to install BlackHole themselves, and to know which of its devices is for what, isn't something bb1's users should have to do.
- The mic has its own key because the host's sound is already sealed with the video key and numbered from 1. Using that key for packets in the other direction would use the same nonce twice, which breaks ChaCha20-Poly1305.
- bb1 opens the hidden device by its UID and nothing else, so a client's mic can't end up on the host's speakers.

## Consequences

- Two new messages, `setMic` (client → host) and `mic` (host → client). Peers that don't know them skip them; a client that hears no `mic` within 2 s of connecting says the host needs updating.
- The app is signed with the `com.apple.security.device.audio-input` entitlement. Without it, macOS refuses the microphone under the hardened runtime without asking.
- No echo cancellation: in a call, the client's speakers are heard by its mic. Headphones fix that.
- `scripts/mic-test.sh` runs client → host → bb1 mic with a test tone on every release build. A real microphone, the permission prompt and the password prompt need a real Mac.
- Not on Windows or Linux yet. Linux can make a virtual mic in PipeWire without a driver; Windows needs a signed one.
