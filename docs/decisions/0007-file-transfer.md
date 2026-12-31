# 0007 — Files between computers, on connections of their own

**Status:** accepted (2026-12-31)

## Context

Getting a file from one computer to the other meant AirDrop, a cloud drive or a cable, while both had bb1 open. It should work both ways, at any size, from wherever the file is: dropped on the stream window or the main window, from the menu bar or tray icon, or from a right-click in Finder, Explorer or a Linux file manager. And without being connected: it's enough that bb1 is open on the other computer.

## Decision

- **One connection per transfer**, marked `purpose: "files"`, with the usual handshake and encryption. A stream's own messages never wait behind a file.
- **Port 47803, always on.** Any bb1 that's running takes files there, shared or not, and announces it on the home network as `_bb1-files._tcp` (TXT `id`: its device ID). Computers on the same Tailscale account are asked at their address. A shared one also takes them on its control port (47800), in case a firewall only lets that through.
- **Who may send:** the computers that could connect without asking anyone. That's a pairing in either direction (`device`, or `host` when the sender is the one that's usually connected *to*) or the same Tailscale account. Strangers are turned away; there's no code to type here. Receiving can be turned off in Settings → Files.
- **Received, never opened.** Files go into `Downloads/bb1` (or the folder picked in Settings) without a question, since the sender is one of your own computers. Nothing is overwritten (`film (2).mov`), names can't lead out of the folder, and links are only made at the end and only when they stay inside what was sent.
- **It carries on.** The sender offers, the receiver answers with the item and byte to start from, and everything follows in order. What arrives is kept in `.bb1-incoming/<transfer>` inside the save folder and only moves next to the other files when all of it is there. After a break the sender comes back with the same ID for up to an hour. The receiver checks for room on the disk first.
- **A stream comes first.** While one is running on either side, a transfer sends small pieces and watches how long they take: as soon as that grows by more than 15 ms it slows down. With no stream it keeps up to 32 MB on the way, which fills a gigabit line even at long distances.
- **Being fetched.** A computer that's being watched can't always connect to the one watching (a firewall there). It says `fileWaiting` over the stream instead, and that computer connects back and gets the files.

## Why

- Sending files over the stream's control connection would hold up clicks and keyframe requests behind megabytes of data.
- The clipboard's way (one message with everything in it) needs the whole file in memory. Here a 100 GB film takes no more memory than a photo.
- Resuming by byte offset needs no list of pieces, because TCP keeps them in order.

## Consequences

- Hellos carry `features` (`["files"]`). A sender leaves before signing in when the other side doesn't have it: older versions would take the connection for a new viewer and end the stream that's running.
- A firewall on the receiving computer has to let 47803 in. The Windows installer adds the rule; on Linux the install script says how.
- macOS asks once whether bb1 may use the Downloads folder.
- A sender that quits forgets what it was sending; the other side throws the unfinished part away after an hour.
- Files the two apps share by design: `BB1Core/Files.swift` and `FileStore.swift`, and `core/files.rs` and `core/filestore.rs`. Both have tests that break the connection halfway.
