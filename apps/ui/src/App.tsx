import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { ArrowUpCircle, ArrowDown, Gamepad2, Keyboard, Link2Off, MoreHorizontal, MousePointer2, Pencil, Plus, Send, Settings as Gear, X } from "lucide-react";
import { onState, previewUrl, send } from "./bridge";
import { Connecting, useAttempt } from "./Connecting";
import { Dialog, Mark, Segmented, Toggle, useDismiss, usePresence } from "./controls";
import { FilesButton, SendTo, useDrop } from "./Files";
import { useWindowDrag, WindowFrame } from "./Frame";
import { noun, SettingsPanel } from "./Settings";
import type { Computer, Page, State, Viewer } from "./types";

export function App() {
  const [state, setState] = useState<State | null>(null);
  const [page, setPage] = useState<Page>(new URLSearchParams(location.search).get("page") === "settings" ? "settings" : "computers");
  const [adding, setAdding] = useState(false);
  const [sharingOpen, setSharingOpen] = useState(false);
  const [stopping, setStopping] = useState(false);
  const [chosen, choose] = useChosen();
  useEffect(() => onState(setState), []);
  useEffect(() => {
    window.bb1Show = setPage;
  }, []);
  const attempt = useAttempt(state);
  useWindowDrag(state);
  const drag = useDrop();

  const computers = state?.computers.filter((c) => c.name.toLowerCase() !== state.me.toLowerCase()) ?? [];
  // The one you're connecting to; else the one you picked; before that, the one you're connected to, or
  // the first that's there.
  const current =
    computers.find((c) => c.name === attempt?.label) ??
    computers.find((c) => c.name === chosen) ??
    computers.find((c) => c.name === state?.stream?.label) ??
    computers.find((c) => c.online) ??
    computers[0];
  const pairing = state?.sharing.pairing;
  const busy = !!attempt || !!pairing;
  const settings = usePresence(page === "settings", 160);
  const covered = usePresence(busy, 320);
  // Once its screen has opened out of the face, it's there already: nothing left to bring back into focus.
  const opened = useRef(false);
  if (busy) opened.current = attempt?.phase === "found";
  useLook(current?.name);

  // ← and → pick a computer, Return connects.
  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      if (!state || !current || busy || document.querySelector("[role=dialog], .menu")) return;
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
        const next = computers[computers.indexOf(current) + (e.key === "ArrowLeft" ? -1 : 1)];
        if (next) choose(next.name);
      } else if (e.key === "Enter" && !(e.target instanceof HTMLButtonElement)) {
        connect(current, state);
      }
    };
    document.addEventListener("keydown", key);
    return () => document.removeEventListener("keydown", key);
  });

  if (!state) return null;
  // Someone's watching: they'd be cut off, so ask first.
  const setSharing = (on: boolean) => (!on && state.sharing.viewers.length > 0 ? setStopping(true) : send({ cmd: "setSharing", on }));
  const watching = state.sharing.viewers.map((v) => shortName(v.name, state)).join(" and ");
  const frame = state.frame;
  const room = {
    "--left-room": `${frame?.left ?? 0}px`,
    "--right-room": `${(frame?.buttons?.length ?? 0) * 40}px`,
    "--middle": `${frame?.middle ?? 32}px`,
  } as React.CSSProperties;
  return (
    <div className={`app ${busy ? "busy" : ""}`} style={room}>
      <Backdrop c={current} computers={computers} state={state} />
      <Header state={state} setPage={setPage} onAdd={() => setAdding(true)} sharingOpen={sharingOpen} setSharingOpen={setSharingOpen} setSharing={setSharing} />
      {current ? (
        <div className="stage" inert={busy}>
          <Current key={current.name} c={current} state={state} />
          {computers.length > 1 && <Strip computers={computers} current={current} state={state} choose={choose} />}
        </div>
      ) : (
        !busy && <Empty state={state} />
      )}
      {state.lastEnded && !attempt && (
        <div className="toast glass" role="status">
          <span>{state.lastEnded}</span>
          <button className="icon-button small" onClick={() => send({ cmd: "dismissEnded" })} title="Dismiss">
            <X size={14} />
          </button>
        </div>
      )}
      {covered && !(covered === "out" && opened.current) && <div className={`veil ${covered}`}>{current && <Shot c={current} state={state} />}</div>}
      {pairing ? (
        <PairingCode device={shortName(pairing.device, state)} code={pairing.code} />
      ) : (
        attempt && <Connecting attempt={attempt} name={shortName(attempt.label, state)} screen={current && current.name === attempt.label && <Shot c={current} state={state} />} />
      )}
      {settings && <SettingsPanel state={state} setSharing={setSharing} leaving={settings === "out"} onClose={() => setPage("computers")} />}
      {adding && <AddByAddress onClose={() => setAdding(false)} />}
      {state.files && (
        <SendTo
          files={state.files}
          drag={drag}
          name={(n) => shortName(n, state)}
          screen={(n) => <Shot c={state.computers.find((c) => c.name === n) ?? { name: n, online: true, quiet: true }} state={state} />}
        />
      )}
      {stopping && (
        <Dialog
          title={`Stop sharing this ${noun(state)}?`}
          detail={watching ? `${watching} will be disconnected.` : "Your other computers won’t be able to reach it."}
          ok="Stop sharing"
          onCancel={() => setStopping(false)}
          onOk={() => {
            setStopping(false);
            send({ cmd: "setSharing", on: false, confirmed: true });
          }}
        />
      )}
      <WindowFrame state={state} />
    </div>
  );
}

/** Tells the app which computer fills the window, and at how many pixels, so that one's picture comes sharp. */
function useLook(name: string | undefined) {
  useEffect(() => {
    if (!name) return;
    const tell = () => send({ cmd: "look", name, width: Math.ceil(window.innerWidth * window.devicePixelRatio) });
    tell();
    let t = 0;
    const resized = () => {
      clearTimeout(t);
      t = window.setTimeout(tell, 500);
    };
    window.addEventListener("resize", resized);
    return () => {
      clearTimeout(t);
      window.removeEventListener("resize", resized);
    };
  }, [name]);
}

/** The computer you last picked, remembered between runs where the web view allows it. */
function useChosen(): [string | null, (name: string) => void] {
  const [chosen, setChosen] = useState<string | null>(() => {
    try {
      return localStorage.getItem("bb1.computer");
    } catch {
      return null;
    }
  });
  const choose = (name: string) => {
    setChosen(name);
    try {
      localStorage.setItem("bb1.computer", name);
    } catch {
      // Not remembered, then.
    }
  };
  return [chosen, choose];
}

function connect(c: Computer, state: State) {
  if (c.online && c.address && !state.stream && c.updating === undefined) send({ cmd: "connect", address: c.address, label: c.name });
}

const OWNER = /^(.+?)[’']s\s+(?=\S)/;

/** "Sam’s MacBook Air" → "MacBook Air" when Sam is you: the owner in this computer's name, or in two or
 *  more of the others'. Anyone else's computer, and names that would then be the same, stay whole. */
function shortName(name: string, state: State): string {
  const all = [state.me, ...state.computers.map((c) => c.name)].filter((n, i, a) => a.indexOf(n) === i);
  const ownerOf = (n: string) => OWNER.exec(n)?.[1];
  const owner = ownerOf(name);
  if (!owner) return name;
  const mine = ownerOf(state.me) ?? all.map(ownerOf).find((o, i, a) => o && a.indexOf(o) !== i);
  if (owner !== mine) return name;
  const short = name.replace(OWNER, "");
  const clash = all.some((n) => n !== name && (n === short || (ownerOf(n) === mine && n.replace(OWNER, "") === short)));
  return clash ? name : short;
}

// MARK: Header

function Header(p: {
  state: State;
  setPage: (p: Page) => void;
  onAdd: () => void;
  sharingOpen: boolean;
  setSharingOpen: (open: boolean) => void;
  setSharing: (on: boolean) => void;
}) {
  const { state } = p;
  return (
    <header>
      <Mark size={28} />
      <div className="header-actions">
        {state.update && <UpdateButton u={state.update} />}
        <div className="sharing-anchor">
          <button className={`share-button ${state.sharing.state}`} aria-expanded={p.sharingOpen} onClick={() => p.setSharingOpen(!p.sharingOpen)}>
            <span className={`dot ${state.sharing.state === "on" ? "on" : state.sharing.state === "starting" ? "pulse" : ""}`} />
            {sharingLabel(state)}
          </button>
          {p.sharingOpen && <SharingPopover state={state} setSharing={p.setSharing} onClose={() => p.setSharingOpen(false)} />}
        </div>
        {state.files && <FilesButton files={state.files} name={(n) => shortName(n, state)} />}
        <button className="icon-button" title="Connect by address" onClick={p.onAdd}>
          <Plus size={19} />
        </button>
        <button className="icon-button" title="Settings" onClick={() => p.setPage("settings")}>
          <Gear size={17} />
        </button>
      </div>
    </header>
  );
}

function sharingLabel(state: State) {
  const s = state.sharing;
  if (s.state === "starting") return "Starting…";
  if (s.state === "failed") return "Couldn’t share";
  if (s.state === "off") return "Not sharing";
  return s.viewers.length > 0 ? `${s.viewers.length} watching` : "Sharing";
}

function UpdateButton({ u }: { u: NonNullable<State["update"]> }) {
  const title = u.also?.length ? `Updates ${u.also.join(", ")} first, then this one` : undefined;
  if (u.kind === "busy") {
    return (
      <div className="update busy" title={title}>
        <div className="update-progress" style={{ width: `${Math.round((u.progress ?? 0) * 100)}%` }} />
        <span>{u.label}</span>
      </div>
    );
  }
  const cmd = u.kind === "done" ? "dismissUpdate" : "update";
  return (
    <button className={`update ${u.kind}`} title={u.kind === "failed" ? "Try again" : title} onClick={() => send({ cmd })}>
      {u.kind === "offer" && <ArrowDown size={13} strokeWidth={2.6} />}
      {u.label}
    </button>
  );
}

// MARK: Sharing this computer

function SharingPopover({ state, setSharing, onClose }: { state: State; setSharing: (on: boolean) => void; onClose: () => void }) {
  useDismiss(".sharing-anchor", onClose);
  const s = state.sharing;
  const on = s.state === "on" || s.state === "starting";
  return (
    <div className="popover glass">
      <div className="popover-row">
        <span>Share this {noun(state)}</span>
        <Toggle label={`Share this ${noun(state)}`} on={on} onChange={setSharing} />
      </div>
      {s.state === "off" && <p>Your other computers can’t see or use it.{s.note ? ` ${s.note}` : ""}</p>}
      {s.state === "starting" && (
        <p>{state.platform === "linux" ? "Allow the screen and remote control in the desktop’s dialog. bb1 asks only once." : "Waiting for permission to share the screen."}</p>
      )}
      {s.state === "failed" && (
        <p className="warn">
          {s.error}
          {s.note ? ` ${s.note}` : ""}
        </p>
      )}
      {s.state === "on" && s.viewers.length === 0 && <p>Nobody’s watching.</p>}
      {s.viewers.map((v) => (
        <ViewerRow key={v.id} v={v} name={shortName(v.name, state)} />
      ))}
    </div>
  );
}

function ViewerRow({ v, name }: { v: Viewer; name: string }) {
  const access = (what: "mouse" | "keyboard" | "controller", on: boolean, icon: React.ReactNode, label: string) => (
    <button
      className={`access ${on ? "on" : ""}`}
      aria-pressed={on}
      aria-label={label}
      title={`${label}: ${on ? "allowed" : "off"}`}
      onClick={() => send({ cmd: "setViewerAccess", id: v.id, what, on: !on })}
    >
      {icon}
    </button>
  );
  return (
    <div className="popover-row viewer">
      <span className="viewer-name" title={v.name}>
        {name}
      </span>
      {access("mouse", v.mouse, <MousePointer2 size={16} />, "Mouse")}
      {access("keyboard", v.keyboard, <Keyboard size={16} />, "Keyboard")}
      {access("controller", v.controller, <Gamepad2 size={16} />, "Controller")}
      <button className="access on" title="Disconnect" aria-label="Disconnect" onClick={() => send({ cmd: "disconnectViewer", id: v.id })}>
        <X size={16} />
      </button>
    </div>
  );
}

/** Another computer wants in: nothing else matters until its code is typed there. */
function PairingCode({ device, code }: { device: string; code: string }) {
  const digits = code.replace(/\D/g, "");
  return (
    <div className="pairing" role="alert">
      <div>
        <b>{device}</b> wants to connect. Type this on it:
      </div>
      <div className="pairing-code">{digits.length === 6 ? `${digits.slice(0, 3)} ${digits.slice(3)}` : code}</div>
      <button className="button quiet" onClick={() => send({ cmd: "cancelPairing" })}>
        Don’t allow
      </button>
    </div>
  );
}

// MARK: Your computers

/** The screenshot last shown of each computer: it's decoded already, so another place can start with it. */
const lastShot = new Map<string, string>();

/** A computer's screen. A new screenshot is decoded first, then swapped in, so it never flashes. */
function Shot({ c, state }: { c: Computer; state: State }) {
  const wanted = c.online && c.previewVersion !== undefined ? previewUrl(state.platform, c.name, c.previewVersion) : null;
  const [shown, setShown] = useState<string | null>(() => (wanted && lastShot.get(c.name)) || null);
  useEffect(() => {
    if (!wanted) return setShown(null);
    let current = true;
    const img = new Image();
    img.src = wanted;
    img.decode().then(
      () => {
        if (!current) return;
        lastShot.set(c.name, wanted);
        setShown(wanted);
      },
      () => {}, // no picture after all: keep what's there
    );
    return () => {
      current = false;
    };
  }, [wanted, c.name]);
  if (shown) return <img src={shown} alt="" draggable={false} />;
  return (
    <div className="face">
      <Mark asleep={!c.online} />
    </div>
  );
}

/** The chosen computer's screen, filling the window. Picking another one slides its screen in from the side
 *  it sits on in the strip, over the old one, which moves off a little slower. */
function Backdrop({ c, computers, state }: { c?: Computer; computers: Computer[]; state: State }) {
  const [layers, setLayers] = useState<{ id: number; name: string; from: number }[]>([]);
  const top = layers.at(-1);
  if (c && top?.name !== c.name) {
    const at = (name?: string) => computers.findIndex((x) => x.name === name);
    const from = at(top?.name) < 0 ? 0 : at(c.name) < at(top?.name) ? -1 : 1;
    setLayers([...layers.slice(-2), { id: (top?.id ?? 0) + 1, name: c.name, from }]);
  }
  return (
    <div className="backdrop">
      {layers.map((l) => {
        const shown = computers.find((x) => x.name === l.name);
        const moving = l === top ? (l.from === 0 ? "" : "entering") : "leaving";
        return (
          <div
            key={l.id}
            className={`layer ${moving}`}
            style={{ "--from": l === top ? l.from : (top?.from ?? 0) } as React.CSSProperties}
            onAnimationEnd={(e) => e.target === e.currentTarget && l === top && setLayers((all) => all.filter((x) => x.id >= l.id))}
          >
            {shown && <Shot c={shown} state={state} />}
          </div>
        );
      })}
      <div className="soften top" aria-hidden>
        <i />
        <i />
        <i />
        <i />
      </div>
      <div className="soften bottom" aria-hidden>
        <i />
        <i />
        <i />
      </div>
    </div>
  );
}

function status(c: Computer, state: State): string {
  const ms = c.latencyMs !== undefined ? `, ${Math.round(c.latencyMs)} ms` : "";
  if (c.updating !== undefined) return `Updating, ${Math.round(c.updating * 100)}%`;
  if (state.stream?.label === c.name) return state.stream.status.replace(` to ${c.name}`, ""); // its name is right above
  if (!c.online && state.files?.to.some((t) => t.name === c.name)) return "Not shared right now, but it takes files";
  if (!c.online) return c.previewAgo ? `Offline, seen ${c.previewAgo}` : "Offline";
  return c.quiet ? `Ready${ms}` : `Ready, asks for a code${ms}`;
}

function Current({ c, state }: { c: Computer; state: State }) {
  const [menu, setMenu] = useState(false);
  const [renaming, setRenaming] = useState(false);
  // Also when you connected by address, to one that isn't in the list.
  const stream = state.stream;
  const here = stream?.label === c.name;
  const to = state.files?.to.find((f) => f.name.toLowerCase() === c.name.toLowerCase());
  const hasMenu = c.canForget || c.canRename || (c.routes?.length ?? 0) > 1 || c.canUpdate;
  return (
    <div className="current">
      <h1 title={c.name}>{shortName(c.name, state)}</h1>
      <div className="status">{status(c, state)}</div>
      <div className="actions">
        {here ? (
          <button className="button quiet" onClick={() => send({ cmd: "disconnect" })}>
            {stream.connected ? "Disconnect" : "Cancel"}
          </button>
        ) : (
          c.online && (
            <button className="button" disabled={!c.address || !!stream || c.updating !== undefined} onClick={() => connect(c, state)}>
              {c.quiet ? "Connect" : "Pair"}
            </button>
          )
        )}
        {to && (
          <button className="button quiet more" title="Send files" aria-label="Send files" onClick={() => send({ cmd: "pickFiles", to: to.id })}>
            <Send size={16} />
          </button>
        )}
        {hasMenu && (
          <div className="menu-anchor">
            <button className="button quiet more" title="More" aria-label="More" aria-expanded={menu} onClick={() => setMenu(!menu)}>
              <MoreHorizontal size={18} />
            </button>
            {menu && (
              <Menu onClose={() => setMenu(false)}>
                {c.routes?.includes("tailscale") && c.routes.includes("home") && (
                  <div className="menu-route">
                    <span>Connect over</span>
                    <Segmented<"home" | "tailscale">
                      value={c.route ?? "tailscale"}
                      options={[
                        ["tailscale", "Tailscale"],
                        ["home", "Home network"],
                      ]}
                      onChange={(route) => send({ cmd: "setRoute", name: c.name, route })}
                    />
                  </div>
                )}
                {c.canUpdate && c.updating === undefined && (
                  <MenuItem icon={<ArrowUpCircle size={16} />} label="Update bb1 there" onClick={() => send({ cmd: "updateComputer", name: c.name })} />
                )}
                {c.canRename && <MenuItem icon={<Pencil size={16} />} label="Rename" onClick={() => setRenaming(true)} />}
                {c.canForget && <MenuItem icon={<Link2Off size={16} />} label="Forget pairing" onClick={() => send({ cmd: "forgetComputer", name: c.name })} />}
              </Menu>
            )}
          </div>
        )}
      </div>
      {stream && !here && (
        <div className="elsewhere">
          <span className={`dot ${stream.connected ? "on" : "pulse"}`} />
          <span>
            {shortName(stream.label, state)}: {stream.status}
          </span>
          <button onClick={() => send({ cmd: "disconnect" })}>{stream.connected ? "Disconnect" : "Cancel"}</button>
        </div>
      )}
      {renaming && (
        <Rename
          name={c.name}
          onDone={(newName) => {
            setRenaming(false);
            if (newName !== null) send({ cmd: "renameComputer", name: c.name, newName });
          }}
        />
      )}
    </div>
  );
}

function Strip({ computers, current, state, choose }: { computers: Computer[]; current: Computer; state: State; choose: (name: string) => void }) {
  const selected = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    // In braces: newer engines return a promise from this, which React would take for a cleanup.
    selected.current?.scrollIntoView({ block: "nearest", inline: "nearest", behavior: "smooth" });
  }, [current.name]);
  // One ring that slides to whichever is selected.
  const [ring, setRing] = useState<number | null>(null);
  useLayoutEffect(() => setRing(selected.current?.offsetLeft ?? null), [current.name, computers.length]);
  return (
    <div className="strip">
      {ring !== null && <div className="ring" style={{ transform: `translateX(${ring}px)` }} />}
      {computers.map((c) => {
        const on = c === current;
        return (
          <button key={c.name} ref={on ? selected : undefined} className={`thumb ${on ? "selected" : ""}`} aria-pressed={on} title={c.name} onClick={() => choose(c.name)} onDoubleClick={() => connect(c, state)}>
            <div className="thumb-screen">
              <Shot c={c} state={state} />
            </div>
            <div className="thumb-name">
              {state.stream?.label === c.name && <span className={`dot ${state.stream.connected ? "on" : "pulse"}`} />}
              <span>{shortName(c.name, state)}</span>
            </div>
          </button>
        );
      })}
    </div>
  );
}

function Empty({ state }: { state: State }) {
  return (
    <div className="empty">
      <Mark size={84} asleep />
      <h1>No other computers yet</h1>
      <p>
        Open bb1 on another computer and turn on sharing.{" "}
        {state.tailscaleRunning ? "It shows up here if it’s on this network or your Tailscale." : "Tailscale isn’t running here, so only computers on this network show up."}
      </p>
      {state.stream && (
        <button className="button quiet" onClick={() => send({ cmd: "disconnect" })}>
          {state.stream.connected ? "Disconnect" : "Cancel"} {state.stream.label}
        </button>
      )}
    </div>
  );
}

function Menu({ onClose, children }: { onClose: () => void; children: React.ReactNode }) {
  useDismiss(".menu-anchor", onClose);
  return <div className="menu glass" onClick={(e) => (e.target as Element).closest(".menu-item") && onClose()}>{children}</div>;
}

function MenuItem({ icon, label, onClick }: { icon: React.ReactNode; label: string; onClick: () => void }) {
  return (
    <button className="menu-item" onClick={onClick}>
      {icon}
      {label}
    </button>
  );
}

// MARK: Dialogs

function Rename({ name, onDone }: { name: string; onDone: (newName: string | null) => void }) {
  const [value, setValue] = useState(name);
  return (
    <Dialog title={`Rename ${name}`} detail="The name you see for it on this computer." ok="Rename" disabled={!value.trim()} onOk={() => onDone(value.trim())} onCancel={() => onDone(null)}>
      <input className="text" autoFocus aria-label="Name" value={value} onFocus={(e) => e.target.select()} onChange={(e) => setValue(e.target.value)} />
    </Dialog>
  );
}

function AddByAddress({ onClose }: { onClose: () => void }) {
  const [address, setAddress] = useState("");
  return (
    <Dialog
      title="Connect by address"
      detail="A Tailscale IP or name (100.101.102.103, my-mac), or a home-network address (192.168.1.20, my-mac.local)."
      ok="Connect"
      disabled={!address.trim()}
      onCancel={onClose}
      onOk={() => {
        send({ cmd: "connect", address: address.trim(), label: "" });
        onClose();
      }}
    >
      <input className="text" autoFocus aria-label="Address" placeholder="Address" value={address} onChange={(e) => setAddress(e.target.value)} />
    </Dialog>
  );
}
