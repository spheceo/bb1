# Protocol (draft)

Written so a Windows or browser client can be built from this page alone. All integers are little-endian.

**What's actually on the wire** is what `apps/mac/Sources/BB1Core` does: control messages are Swift `Codable` JSON (`{"key":{"_0":{…}}}`), length-prefixed and sealed with ChaCha20-Poly1305. `protocol/vectors.json` (written by `swift run bb1-selftest --vectors`) has every message and crypto step with fixed inputs; the Windows client's tests check against it. Regenerate it whenever a message changes.

## Channels

| Channel | Carries | Delivery |
|---|---|---|
| **Video** | Encoded frames, split into packets | Unreliable. Lost packets are not resent; the client asks for recovery instead. |
| **Control** | Handshake, keys, mouse buttons, clipboard, keyframe requests, stats | Reliable, in order |
| **Pointer** | Mouse moves, scroll | Unreliable, newest wins |

Whether these are one QUIC connection (streams + datagrams) or UDP plus a small reliable layer is decided in [0003](decisions/0003-udp-transport.md).

## Packet size

Video payload per packet: **≤ 1200 bytes**. Tailscale's MTU is 1280, so this fits both at home and away without the network splitting packets.

## Video packet header

```
u8   type          = 0x01
u8   flags         bit0 keyframe, bit1 last packet of frame
u16  stream_epoch  bumps every time the encoder restarts
u32  frame_id
u16  packet_index
u16  packet_count
u64  capture_time_us  host clock, for latency measurement
...  payload (HEVC/H.264 bytes, Annex B)
```

The client assembles a frame once all `packet_count` packets arrive. If a frame is missing packets after a short wait (about 1 frame interval), it's dropped and the client sends `RECOVER` (below). A frame from an older `stream_epoch` is thrown away.

## Microphone packets (client → host)

On the video path, after the client has sent `setMic(true)`. Mac only so far; see [0006](decisions/0006-client-microphone.md).

| Bytes | What |
|---|---|
| 0 | type, `4` |
| 1 | flags, `0` |
| 2–5 | sequence number, from 1; never repeats under the same key |
| 6–13 | capture time (client's clock, µs) |
| 14– | 240 frames of 16-bit mono PCM at 48 kHz, sealed; then the 16-byte tag |

Sealed with ChaCha20-Poly1305 under the session key derived with the label `mic` (next to `c2h`, `h2c` and `video`), nonce `"MIC\0"` + the sequence number as 8 bytes, header authenticated. Each packet is sent again 10 ms later.

After `welcome` the host sends `mic` with a state: `missing` (no bb1 mic there) or `ready`, and again when that changes. The client sends `setMic(true)` only once it's `ready`; the host answers `on` or `failed`, and later `taken` if another viewer's mic replaces it.

## Control messages

| Message | Direction | Purpose |
|---|---|---|
| `HELLO` / `HELLO_ACK` | both | Version, device key, client screen size, codecs supported (`codecs`: the client lists what it decodes, e.g. `["h264"]` from Windows; Mac clients leave it out and get HEVC) |
| `STREAM_CONFIG` | host → client | Codec, resolution, fps, parameter sets (VPS/SPS/PPS) |
| `KEY` | client → host | Key code, down/up, modifier state |
| `MOUSE_BUTTON` | client → host | Button, down/up, position |
| `RECOVER` | client → host | "I lost frame N." Host sends a keyframe (or later, a recovery frame from a long-term reference) |
| `PING` / `PONG` | both | Every 250 ms. Round-trip time, clock offset, heartbeat, and frame counters for stall detection: host `captured`/`encoded`/`sent`, client `received`/`decoded`/`displayed` (see [04](04-reliability.md)). The client's ping also carries `rttMs`: its last round trip, or how long its oldest unanswered ping has waited if longer; a Windows host lowers that viewer's bitrate when it climbs well above the connection's normal (its line is backing up), before frames arrive late |
| `STATS` | client → host | Loss, decode time, display time; used for bitrate decisions |
| `CLIPBOARD` | both | Later |
| `BYE` | both | Clean disconnect |
| `DISPLAYS` | host → client | The host's screens (`id`, `name`, `width`, `height`, `primary`) and which one is shared. Sent after `WELCOME` and whenever either changes |
| `SELECT_DISPLAY` | client → host | Share this screen instead (an `id` from `DISPLAYS`). One capture serves everyone, so it changes for every viewer; each gets a new `STREAM_CONFIG` (new epoch) and a keyframe. Only viewers allowed the mouse or keyboard may switch |
| `GAMEPAD` | client → host | One controller's state when it changes, Xbox layout whatever the controller: `pad` 0–3, `connected`, `buttons` (XInput `wButtons` bits), triggers `lt`/`rt` 0–255, sticks `lx`/`ly`/`rx`/`ry` −32768…32767 with up and right positive, `name` on the first one. A Windows host plugs in a virtual Xbox 360 controller per (viewer, pad) through ViGEmBus; only while the owner allows that viewer's controller |
| `RUMBLE` | host → client | The game set a controller's motors: `pad`, `large`, `small` 0–255 (0, 0 stops) |

Peers ignore message types they don't know, so these work with older builds on the other side (they're just not acted on).

## Files

A connection of its own per transfer, `purpose: "files"` in the client's hello, to port 47803 (any bb1 that's running) or 47800 (one that's shared). Only with peers whose hello lists `files` in `features`: check that before signing in. Besides the usual sign-in modes there's `host`: the secret of a pairing in the other direction. Why it's like this: [0007](decisions/0007-file-transfer.md).

| Message | Direction | Purpose |
|---|---|---|
| `fileOffer` | sender → receiver | `id`, `name` ("holiday.mov", "3 files"), `files`, `bytes`. The same `id` again carries on where it stopped |
| `fileReady` | receiver → sender | `index`, `offset`: send from here |
| `fileItem` | sender → receiver | The next file, folder or link: `index`, `path` ("Holiday/day 1/beach.jpg"), `kind` (`file`, `folder`, `link`), `size`, `modified` (ms since 1970), `executable`, `target`. Folders come before what's in them, links last |
| `fileEnd` | sender → receiver | That was everything |
| `fileResult` | receiver → sender | `ok`, and why not. Only after `ok` is it saved |
| `fileCancel` | both | Stop, and throw away what arrived |
| `fileWaiting` | host → client, on the stream's connection | There's something for you (a `fileOffer`): come and get it |
| `fileFetch` | client → host | The first message on that new connection: `id`. The host answers with `fileOffer` |

A frame that doesn't start with `{` is binary, sealed like the rest:

| Frame | Contents |
|---|---|
| Chunk | `0x01`, item index (u32), offset in the item (u64), then the bytes (256 KB at most) |
| Receipt | `0x02`, bytes received on this connection (u64), `1` while a stream is running on the receiver's side (u8) |

## Pointer messages

```
u8   type = 0x10 move | 0x11 scroll
u32  seq            client ignores older seq numbers on the host side
f32  x, y           0..1 relative to the remote display (moves)
f32  dx, dy         scroll deltas, with phase for trackpad momentum
```

Positions are relative (0..1) so the client window can be any size.

## Keyboard codes

- **Mac → Mac:** send macOS virtual key codes as-is. Nothing to translate.
- **Windows → Mac:** the client maps PC scan codes (keyboard positions) to Mac key codes itself (`apps/windows/src/core/keymap.rs`), so the host needs no changes. The Windows key is Cmd by default; the stream window's menu can make Alt Cmd (Mac key positions) or Ctrl Cmd (Ctrl+C copies).
- Modifier state is sent with every key, so a lost or stuck modifier fixes itself on the next keystroke.
- When the client loses focus or disconnects, the host releases every key and button it thinks is held. This prevents a stuck Cmd or Shift on the Mac.
