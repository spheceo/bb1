// A pretend app for designing the UI in a browser (bun run dev): sample computers, a connection
// that asks for a code, sharing with a viewer.

import type { Command, State, Transfer } from "./types";

export function startMock(push: (s: State) => void): (c: Command) => void {
  let s: State = {
    platform: "linux",
    me: "mandalorian",
    build: "v0.0.1",
    tailscaleRunning: true,
    computers: [
      { name: "Siphesihle’s MacBook Air", address: "100.80.66.124", online: true, quiet: true, latencyMs: 7, previewVersion: 1 },
      { name: "Siphesihle’s MacBook Air M4", address: "192.168.68.103:47800", online: true, quiet: false, latencyMs: 3, previewVersion: 1 },
      { name: "PC", online: false, quiet: true, previewAgo: "2 days ago" },
    ],
    stream: null,
    sharing: { state: "off", viewers: [] },
    settings: { sound: true, clipboard: true, modifierLayout: "standard", allowTailscale: true, allowPairing: true, sharing: false, nightly: true },
    logDir: "~/.local/state/bb1",
    files: {
      folder: "~/Downloads/bb1",
      isDefault: true,
      to: [
        { id: "air", name: "Sam’s MacBook Air" },
        { id: "m4", name: "Sam’s MacBook Air M4" },
      ],
      transfers: [],
    },
  };
  // ?demo=sharing / ?demo=code: start in that state (for screenshots).
  const demo = new URLSearchParams(location.search).get("demo");
  if (demo === "sharing") {
    s.settings.sharing = true;
    s.sharing = {
      state: "on",
      pairing: { device: "Siphesihle’s MacBook Air M4", code: "482913" },
      viewers: [{ id: 1, name: "Siphesihle’s MacBook Air", mouse: true, keyboard: true, controller: false }],
    };
    s.stream = { label: "Siphesihle’s MacBook Air", status: "Connected · 60 fps · 7 ms", connected: true };
  }
  // ?demo=empty / many / failed / elsewhere: no other computers, a lot of them, sharing that didn't start,
  // connected to a computer that isn't in the list.
  if (demo === "empty") s.computers = [];
  if (demo === "many") s.computers = [...s.computers, ...["Studio", "Living room TV", "Lee’s Gaming PC", "Old ThinkPad"].map((name, i) => ({ name, address: name, online: i < 3, quiet: i !== 1, latencyMs: 12 + i }))];
  if (demo === "failed") s.sharing = { state: "failed", error: "The desktop said no to sharing the screen.", viewers: [] };
  if (demo === "elsewhere") s.stream = { label: "100.80.1.2", status: "Connected · 60 fps · 7 ms", connected: true };
  if (demo === "watching") s.sharing = { state: "on", viewers: [{ id: 1, name: "Siphesihle’s MacBook Air", mouse: true, keyboard: true, controller: false }] };
  // ?demo=files / drop / sendto: transfers in every state; files dragged over the window; asking who to send to.
  if (demo === "files") {
    const transfers: Transfer[] = [
      { id: "1", name: "Holiday in Cape Town, final cut.mov", peer: "Sam’s MacBook Air", incoming: false, phase: "moving", fraction: 0.42, status: "Sending to Sam’s MacBook Air", progress: "1.8 of 4.2 GB, 2 min left" },
      { id: "2", name: "3 files", peer: "Sam’s MacBook Air M4", incoming: true, phase: "done", fraction: 1, status: "Saved in Downloads/bb1" },
      { id: "3", name: "notes.txt", peer: "PC", incoming: false, phase: "failed", fraction: 0, status: "Couldn’t reach PC. Is bb1 open there?" },
    ];
    setTimeout(() => update((s) => ({ ...s, files: { ...s.files!, transfers } })), 300);
  }
  if (demo === "sendto") s.files!.sending = { label: "holiday.mov" };
  if (demo === "drop") setTimeout(() => window.bb1Drop?.({ kind: "over", x: window.innerWidth / 2 - 120, y: window.innerHeight / 2, count: 2 }), 400);
  // ?platform=windows / mac: what those apps add (update button, sound, controllers, permissions…).
  const platform = new URLSearchParams(location.search).get("platform");
  if (platform === "windows" || platform === "mac") {
    s.platform = platform;
    s.me = platform === "mac" ? "Siphesihle’s MacBook Air M4" : "PC";
    s.computers = s.computers.map((c, i) => ({ ...c, canForget: c.quiet, canUpdate: i === 0, canRename: platform === "mac", ...(platform === "mac" && c.online ? { routes: ["home", "tailscale"] as const, route: "tailscale" as const } : {}) }));
    s.update = { kind: "offer", label: "Install Update", also: ["Siphesihle’s MacBook Air"] };
    s.updateStatus = { text: "v0.0.2 is ready", canCheck: false };
    s.pairedCount = 2;
    s.mutedApps = [
      { id: "discord", name: "Discord", muted: true },
      { id: "chrome", name: "Google Chrome", muted: false },
    ];
    if (platform === "windows") {
      s.controllerDriver = { state: "missing" };
      s.sharing.note = "Needs an NVIDIA graphics card.";
    } else {
      s.permissions = { screenRecording: true, accessibility: false, accessibilityName: "System & App Protection Override", accessibilitySteps: "In Privacy & Security, click +, pick bb1 and choose Override System Protections" };
      s.mic = { state: "missing" };
      s.app = { openAtLogin: true, keepRunning: true, dock: "open" };
    }
  }
  // ?demo=looking / found / lost: the connecting screen, stopped at that point.
  const label = "Siphesihle’s MacBook Air M4";
  if (demo === "looking" || demo === "found" || demo === "lost") s.stream = { label, status: `Connecting to ${label}…`, connected: false };
  if (demo === "found") setTimeout(() => update((s) => ({ ...s, stream: { label, status: "Connected", connected: true } })), 1500);
  if (demo === "lost") setTimeout(() => update((s) => ({ ...s, stream: null, lastEnded: "Couldn't sign in: it doesn't remember this computer." })), 300);
  // ?frame=1: a window without a title bar, as that platform's app has it.
  if (new URLSearchParams(location.search).get("frame")) {
    s.frame = platform === "mac" ? { left: 66, middle: 26 } : { buttons: ["minimize", "maximize", "close"], edges: ["top"] };
  }
  if (demo === "code") s.stream = { label: "Siphesihle’s MacBook Air M4", status: "Waiting for the code", connected: false, askingCode: "Siphesihle’s MacBook Air M4" };
  const update = (f: (s: State) => State) => {
    s = f(s);
    push(s);
  };
  setTimeout(() => push(s), 50);
  return (c) => {
    switch (c.cmd) {
      case "connect":
        update((s) => ({ ...s, lastEnded: undefined, stream: { label: c.label || c.address, status: "Connecting…", connected: false } }));
        setTimeout(() => {
          // Cancelled meanwhile.
          if (s.stream?.label !== (c.label || c.address)) return;
          // One that never works, to see that too.
          if (c.label === "Lee’s Gaming PC") return update((s) => ({ ...s, stream: null, lastEnded: "Couldn't sign in: Lee’s Gaming PC doesn't allow new computers." }));
          const quiet = s.computers.find((x) => x.name === c.label)?.quiet ?? false;
          update((s) => ({
            ...s,
            stream: s.stream && (quiet ? { ...s.stream, status: `Connected to ${s.stream.label}`, connected: true } : { ...s.stream, status: "Waiting for the code", askingCode: s.stream.label }),
          }));
        }, 3200);
        break;
      case "sendCode":
        update((s) => ({ ...s, stream: s.stream && { ...s.stream, askingCode: undefined, status: `Connected to ${s.stream.label}`, connected: true } }));
        break;
      case "disconnect":
        update((s) => ({ ...s, stream: null }));
        break;
      case "setSharing":
        update((s) => ({ ...s, settings: { ...s.settings, sharing: c.on }, sharing: { state: c.on ? "starting" : "off", viewers: [] } }));
        if (c.on) {
          setTimeout(() => update((s) => ({ ...s, sharing: { state: "on", viewers: [] } })), 1200);
          setTimeout(() => update((s) => ({ ...s, sharing: { ...s.sharing, pairing: { device: "Siphesihle’s MacBook Air M4", code: "482 913" } } })), 3000);
          setTimeout(
            () =>
              update((s) =>
                s.sharing.state === "on"
                  ? { ...s, sharing: { state: "on", viewers: [{ id: 1, name: "Siphesihle’s MacBook Air M4", mouse: true, keyboard: true, controller: false }] } }
                  : s,
              ),
            6000,
          );
        }
        break;
      case "setViewerAccess":
        update((s) => ({ ...s, sharing: { ...s.sharing, viewers: s.sharing.viewers.map((v) => (v.id === c.id ? { ...v, [c.what]: c.on } : v)) } }));
        break;
      case "disconnectViewer":
        update((s) => ({ ...s, sharing: { ...s.sharing, viewers: s.sharing.viewers.filter((v) => v.id !== c.id) } }));
        break;
      case "setSettings":
        update((s) => ({ ...s, settings: { ...s.settings, ...c.settings } }));
        break;
      case "pickFiles":
      case "sendFiles": {
        const id = String(Math.random());
        const peer = s.files!.to.find((t) => t.id === c.to)!.name;
        const label = s.files!.sending?.label ?? "holiday.mov";
        const at = (t: Partial<Transfer>) =>
          update((s) => ({ ...s, files: { ...s.files!, transfers: s.files!.transfers.map((x) => (x.id === id ? { ...x, ...t } : x)) } }));
        const fresh: Transfer = { id, name: label, peer, incoming: false, phase: "waiting", fraction: 0, status: `Sending to ${peer}` };
        update((s) => ({ ...s, files: { ...s.files!, sending: undefined, transfers: [fresh, ...s.files!.transfers] } }));
        for (let i = 1; i <= 40; i++) setTimeout(() => at({ phase: "moving", fraction: i / 40, progress: `${(i / 20).toFixed(1)} of 2.0 GB` }), 400 + i * 80);
        setTimeout(() => at({ phase: "done", status: `Sent to ${peer}` }), 3700);
        break;
      }
      case "forgetDropped":
        update((s) => ({ ...s, files: { ...s.files!, sending: undefined } }));
        break;
      case "cancelTransfer":
      case "clearTransfer":
        update((s) => ({ ...s, files: { ...s.files!, transfers: s.files!.transfers.filter((t) => t.id !== c.id) } }));
        break;
      case "installMic":
      case "removeMic":
        update((s) => ({ ...s, mic: { state: "installing" } }));
        setTimeout(() => update((s) => ({ ...s, mic: { state: c.cmd === "installMic" ? "ready" : "missing" } })), 1500);
        break;
      case "dismissEnded":
        update((s) => ({ ...s, lastEnded: undefined }));
        break;
      default:
        break;
    }
  };
}
