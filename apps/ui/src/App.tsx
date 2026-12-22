import { useEffect, useRef, useState } from "react";
import { Download, Gamepad2, Keyboard, MoreHorizontal, MousePointer2, Plus, Settings as Gear, X } from "lucide-react";
import { onState, previewUrl, send } from "./bridge";
import type { Computer, ModifierLayout, State, Viewer } from "./types";

type Page = "computers" | "settings";

export function App() {
  const [state, setState] = useState<State | null>(null);
  const [page, setPage] = useState<Page>(new URLSearchParams(location.search).get("page") === "settings" ? "settings" : "computers");
  const [adding, setAdding] = useState(false);
  const [sharingOpen, setSharingOpen] = useState(false);
  const [chosen, choose] = useChosen();
  useEffect(() => onState(setState), []);

  const computers = state?.computers.filter((c) => c.name.toLowerCase() !== state.me.toLowerCase()) ?? [];
  // The one you picked; before that, the one you're connected to, or the first that's there.
  const current =
    computers.find((c) => c.name === chosen) ?? computers.find((c) => c.name === state?.stream?.label) ?? computers.find((c) => c.online) ?? computers[0];
  const covered = page === "settings" || !!state?.sharing.pairing;

  // ← and → pick a computer, Return connects.
  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      if (page === "settings" && e.key === "Escape") return setPage("computers");
      if (!state || !current || covered || adding || state.stream?.askingCode || document.querySelector(".modal, .menu")) return;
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

  if (!state) return <div className="app loading" />;
  const pairing = state.sharing.pairing;
  return (
    <div className="app">
      <Backdrop c={current} state={state} dimmed={covered} />
      <Header state={state} page={page} setPage={setPage} onAdd={() => setAdding(true)} sharingOpen={sharingOpen} setSharingOpen={setSharingOpen} />
      {pairing ? (
        <PairingCode device={shortName(pairing.device, state)} code={pairing.code} />
      ) : current ? (
        <div className="stage">
          <Current key={current.name} c={current} state={state} />
          {computers.length > 1 && <Strip computers={computers} current={current} state={state} choose={choose} />}
        </div>
      ) : (
        <Empty state={state} />
      )}
      {page === "settings" && <SettingsPage state={state} />}
      {state.lastEnded && (
        <div className="toast" role="status">
          <span>{state.lastEnded}</span>
          <button className="icon-button small" onClick={() => send({ cmd: "dismissEnded" })} title="Dismiss">
            <X size={14} />
          </button>
        </div>
      )}
      {adding && <AddByAddress onClose={() => setAdding(false)} />}
      {state.stream?.askingCode && <CodeEntry host={shortName(state.stream.askingCode, state)} />}
    </div>
  );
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

function noun(state: State) {
  return state.platform === "mac" ? "Mac" : state.platform === "windows" ? "PC" : "computer";
}

// MARK: Header

function Header(p: {
  state: State;
  page: Page;
  setPage: (p: Page) => void;
  onAdd: () => void;
  sharingOpen: boolean;
  setSharingOpen: (open: boolean) => void;
}) {
  const { state } = p;
  // The Mac app presses "Settings" (.icon-button) and "Done" (.pill.link) itself: WebDashboard.show.
  return (
    <header>
      <Mark size={28} />
      <div className="header-actions">
        {p.page === "settings" ? (
          <button className="pill link" onClick={() => p.setPage("computers")}>
            Done
          </button>
        ) : (
          <>
            {state.update && <UpdateButton u={state.update} />}
            <div className="sharing-anchor">
              <button className={`share-button ${state.sharing.state}`} aria-expanded={p.sharingOpen} onClick={() => p.setSharingOpen(!p.sharingOpen)}>
                <span className={`dot ${state.sharing.state === "on" ? "on" : state.sharing.state === "starting" ? "pulse" : ""}`} />
                {sharingLabel(state)}
              </button>
              {p.sharingOpen && <SharingPopover state={state} onClose={() => p.setSharingOpen(false)} />}
            </div>
            <button className="icon-button" title="Connect by address" onClick={p.onAdd}>
              <Plus size={19} />
            </button>
            <button className="icon-button" title="Settings" onClick={() => p.setPage("settings")}>
              <Gear size={17} />
            </button>
          </>
        )}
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
      {u.kind === "offer" && <Download size={14} />}
      {u.label}
    </button>
  );
}

// MARK: Sharing this computer

/** Closes on a click outside `within` (the popover and the button that opens it), or Escape. */
function useDismiss(within: string, onClose: () => void) {
  const close = useRef(onClose);
  close.current = onClose;
  useEffect(() => {
    const away = (e: MouseEvent) => !(e.target as Element).closest?.(within) && close.current();
    const esc = (e: KeyboardEvent) => e.key === "Escape" && close.current();
    document.addEventListener("mousedown", away);
    document.addEventListener("keydown", esc);
    return () => {
      document.removeEventListener("mousedown", away);
      document.removeEventListener("keydown", esc);
    };
  }, [within]);
}

function SharingPopover({ state, onClose }: { state: State; onClose: () => void }) {
  useDismiss(".sharing-anchor", onClose);
  const s = state.sharing;
  const on = s.state === "on" || s.state === "starting";
  return (
    <div className="popover">
      <div className="popover-row">
        <span>Share this {noun(state)}</span>
        <Toggle label={`Share this ${noun(state)}`} on={on} onChange={(v) => send({ cmd: "setSharing", on: v })} />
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
      <div className="code">{digits.length === 6 ? `${digits.slice(0, 3)} ${digits.slice(3)}` : code}</div>
      <button className="button quiet" onClick={() => send({ cmd: "cancelPairing" })}>
        Don’t allow
      </button>
    </div>
  );
}

// MARK: Your computers

/** A computer's screen. A new screenshot is decoded first, then swapped in, so it never flashes. */
function Shot({ c, state }: { c: Computer; state: State }) {
  const wanted = c.online && c.previewVersion !== undefined ? previewUrl(state.platform, c.name, c.previewVersion) : null;
  const [shown, setShown] = useState<string | null>(null);
  useEffect(() => {
    if (!wanted) return setShown(null);
    let current = true;
    const img = new Image();
    img.onload = () => current && setShown(wanted);
    img.src = wanted;
    return () => {
      current = false;
    };
  }, [wanted]);
  if (shown) return <img src={shown} alt="" draggable={false} />;
  return (
    <div className="face">
      <Mark asleep={!c.online} />
    </div>
  );
}

function Backdrop({ c, state, dimmed }: { c?: Computer; state: State; dimmed: boolean }) {
  return <div className={`backdrop ${dimmed ? "dimmed" : ""}`}>{c && <Shot key={c.name} c={c} state={state} />}</div>;
}

function status(c: Computer, state: State): string {
  const ms = c.latencyMs !== undefined ? `, ${Math.round(c.latencyMs)} ms` : "";
  if (c.updating !== undefined) return `Updating, ${Math.round(c.updating * 100)}%`;
  if (state.stream?.label === c.name) return state.stream.status.replace(` to ${c.name}`, ""); // its name is right above
  if (!c.online) return c.previewAgo ? `Offline, seen ${c.previewAgo}` : "Offline";
  return c.quiet ? `Ready${ms}` : `Ready, asks for a code${ms}`;
}

function Current({ c, state }: { c: Computer; state: State }) {
  const [menu, setMenu] = useState(false);
  const [renaming, setRenaming] = useState(false);
  // Also when you connected by address, to one that isn't in the list.
  const stream = state.stream;
  const here = stream?.label === c.name;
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
        {hasMenu && (
          <div className="menu-anchor">
            <button className="button quiet more" title="More" aria-label="More" aria-expanded={menu} onClick={() => setMenu(!menu)}>
              <MoreHorizontal size={18} />
            </button>
            {menu && (
              <Menu onClose={() => setMenu(false)}>
                {c.routes?.includes("tailscale") && c.routes.includes("home") && (
                  <>
                    <MenuItem label="Connect over the home network" checked={c.route === "home"} onClick={() => send({ cmd: "setRoute", name: c.name, route: "home" })} />
                    <MenuItem label="Connect over Tailscale" checked={c.route === "tailscale"} onClick={() => send({ cmd: "setRoute", name: c.name, route: "tailscale" })} />
                  </>
                )}
                {c.canUpdate && c.updating === undefined && <MenuItem label="Update bb1 there" onClick={() => send({ cmd: "updateComputer", name: c.name })} />}
                {c.canRename && <MenuItem label="Rename…" onClick={() => setRenaming(true)} />}
                {c.canForget && <MenuItem label="Forget pairing" danger onClick={() => send({ cmd: "forgetComputer", name: c.name })} />}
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
        <Prompt
          title={`Rename ${c.name}`}
          detail="The name you see for it on this computer."
          initial={c.name}
          ok="Rename"
          onDone={(v) => {
            setRenaming(false);
            if (v !== null) send({ cmd: "renameComputer", name: c.name, newName: v });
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
    selected.current?.scrollIntoView({ block: "nearest", inline: "nearest" });
  }, [current.name]);
  return (
    <div className="strip">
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

// MARK: Connecting

function CodeEntry({ host }: { host: string }) {
  const [digits, setDigits] = useState("");
  const input = useRef<HTMLInputElement>(null);
  useEffect(() => input.current?.focus(), []);
  const submit = (code: string) => send({ cmd: "sendCode", code });
  return (
    <div className="modal-backdrop">
      <div className="modal">
        <h2>Pair with {host}</h2>
        <p className="muted">It shows a 6-digit code. Type it here; after that it connects by itself.</p>
        <div className="code-boxes" onClick={() => input.current?.focus()}>
          {Array.from({ length: 6 }, (_, i) => (
            <div key={i} className={`code-box ${i === digits.length ? "current" : ""}`}>
              {digits[i] ?? ""}
            </div>
          ))}
          <input
            ref={input}
            className="code-input"
            inputMode="numeric"
            autoComplete="one-time-code"
            value={digits}
            onChange={(e) => {
              const d = e.target.value.replace(/\D/g, "").slice(0, 6);
              setDigits(d);
              if (d.length === 6) submit(d);
            }}
            onKeyDown={(e) => e.key === "Escape" && submit("")}
          />
        </div>
        <div className="modal-actions">
          <button className="pill secondary" onClick={() => submit("")}>
            Cancel
          </button>
          <button className="pill primary" disabled={digits.length < 6} onClick={() => submit(digits)}>
            Pair
          </button>
        </div>
      </div>
    </div>
  );
}

function Prompt({ title, detail, initial, ok, onDone }: { title: string; detail: string; initial: string; ok: string; onDone: (v: string | null) => void }) {
  const [value, setValue] = useState(initial);
  return (
    <div className="modal-backdrop" onMouseDown={(e) => e.target === e.currentTarget && onDone(null)}>
      <div className="modal">
        <h2>{title}</h2>
        <p className="muted">{detail}</p>
        <input
          className="text"
          autoFocus
          value={value}
          onFocus={(e) => e.target.select()}
          onChange={(e) => setValue(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter" && value.trim()) onDone(value.trim());
            if (e.key === "Escape") onDone(null);
          }}
        />
        <div className="modal-actions">
          <button className="pill secondary" onClick={() => onDone(null)}>
            Cancel
          </button>
          <button className="pill primary" disabled={!value.trim()} onClick={() => onDone(value.trim())}>
            {ok}
          </button>
        </div>
      </div>
    </div>
  );
}

function Menu({ onClose, children }: { onClose: () => void; children: React.ReactNode }) {
  useDismiss(".menu-anchor", onClose);
  return (
    <div className="menu" onClick={onClose}>
      {children}
    </div>
  );
}

function MenuItem({ label, onClick, checked, danger }: { label: string; onClick: () => void; checked?: boolean; danger?: boolean }) {
  return (
    <button className={`menu-item ${danger ? "danger" : ""}`} onClick={onClick}>
      <span className="menu-check">{checked ? "✓" : ""}</span>
      {label}
    </button>
  );
}

function AddByAddress({ onClose }: { onClose: () => void }) {
  const [address, setAddress] = useState("");
  const go = () => {
    if (address.trim()) {
      send({ cmd: "connect", address: address.trim(), label: "" });
      onClose();
    }
  };
  return (
    <div className="modal-backdrop" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className="modal">
        <h2>Connect by address</h2>
        <p className="muted">A Tailscale IP or name (100.80.66.124, my-mac), or a home-network address (192.168.1.20, my-mac.local).</p>
        <input
          className="text"
          autoFocus
          placeholder="Address"
          value={address}
          onChange={(e) => setAddress(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") go();
            if (e.key === "Escape") onClose();
          }}
        />
        <div className="modal-actions">
          <button className="pill secondary" onClick={onClose}>
            Cancel
          </button>
          <button className="pill primary" disabled={!address.trim()} onClick={go}>
            Connect
          </button>
        </div>
      </div>
    </div>
  );
}

// MARK: Settings

function SettingsPage({ state }: { state: State }) {
  const s = state.settings;
  const set = (settings: Partial<State["settings"]>) => send({ cmd: "setSettings", settings });
  const sharing = state.sharing.state === "on" || state.sharing.state === "starting";
  const superName = state.platform === "windows" ? "Windows key" : "Super";
  const shareDetail = sharing
    ? state.platform === "linux"
      ? "On while bb1 is open"
      : state.app?.openAtLogin
        ? "On, and starts at login"
        : "On"
    : state.sharing.state === "failed"
      ? state.sharing.error
      : "Off";
  return (
    <aside className="settings">
      <h1>Settings</h1>
      <Section title={`This ${noun(state)}`} detail={state.sharing.note}>
        <Row title={`Share this ${noun(state)}`} detail={shareDetail}>
          <Toggle label={`Share this ${noun(state)}`} on={sharing} onChange={(on) => send({ cmd: "setSharing", on })} />
        </Row>
        {state.permissions && !state.permissions.screenRecording && (
          <Row title="Screen Recording" detail="Needed so your other computers can see this screen">
            <button className="pill primary small" onClick={() => send({ cmd: "fixPermission", which: "screenRecording" })}>
              Allow…
            </button>
          </Row>
        )}
        {state.permissions && !state.permissions.accessibility && (
          <Row title="Accessibility" detail="Needed so your other computers can control this one">
            <button className="pill primary small" onClick={() => send({ cmd: "fixPermission", which: "accessibility" })}>
              Allow…
            </button>
          </Row>
        )}
        {state.controllerDriver && <ControllerRow d={state.controllerDriver} />}
        {state.sharing.addresses && <Row title="Addresses" detail={state.sharing.addresses} />}
      </Section>
      {state.mutedApps && (
        <Section title="Share sound from" detail="A browser is one app: all its tabs, or none.">
          {state.mutedApps.length === 0 && <Row title="No apps to leave out here" />}
          {state.mutedApps.map((a) => (
            <Row key={a.id} title={a.name}>
              <Toggle label={a.name} on={!a.muted} onChange={(on) => send({ cmd: "setMuted", id: a.id, muted: !on })} />
            </Row>
          ))}
        </Section>
      )}
      <Section title="Who can connect">
        <Row title="My Tailscale computers" detail="They get in without a code">
          <Toggle label="My Tailscale computers" on={s.allowTailscale} onChange={(on) => set({ allowTailscale: on })} />
        </Row>
        <Row title="New computers" detail="With a 6-digit code shown here">
          <Toggle label="New computers" on={s.allowPairing} onChange={(on) => set({ allowPairing: on })} />
        </Row>
        {state.pairedCount !== undefined && (
          <Row title="Paired computers" detail={state.pairedCount === 0 ? "None yet" : `${state.pairedCount} get in without a code`}>
            {state.pairedCount > 0 && (
              <button className="pill secondary small" onClick={() => send({ cmd: "forgetPaired" })}>
                Forget all
              </button>
            )}
          </Row>
        )}
      </Section>
      {state.platform !== "mac" && (
        <Section title="When I connect" detail="Applies from the next connection.">
          <Row title="Play its sound here">
            <Toggle label="Play its sound here" on={s.sound} onChange={(on) => set({ sound: on })} />
          </Row>
          <Row title="Share the clipboard" detail="Except copies from password managers">
            <Toggle label="Share the clipboard" on={s.clipboard} onChange={(on) => set({ clipboard: on })} />
          </Row>
          <Row title="Mac's ⌘ key" detail={layoutDetail(s.modifierLayout, superName)}>
            <Segmented<ModifierLayout>
              value={s.modifierLayout}
              options={[
                ["standard", superName],
                ["mac", "Alt"],
                ["ctrl", "Ctrl"],
              ]}
              onChange={(v) => set({ modifierLayout: v })}
            />
          </Row>
          <Row title="Full screen" detail="Ctrl+Alt+Enter" />
          <Row title="Switch screens" detail="Ctrl+Alt+← or →" />
        </Section>
      )}
      {state.app && (
        <Section title="App">
          <Row title="Open at login">
            <Toggle label="Open at login" on={state.app.openAtLogin} onChange={(on) => send({ cmd: "setApp", app: { openAtLogin: on } })} />
          </Row>
          <Row title="Keep running when closed" detail="In the menu bar">
            <Toggle label="Keep running when closed" on={state.app.keepRunning} onChange={(on) => send({ cmd: "setApp", app: { keepRunning: on } })} />
          </Row>
          <Row title="Dock icon">
            <Segmented<"always" | "open" | "never">
              value={state.app.dock}
              options={[
                ["always", "Always"],
                ["open", "While open"],
                ["never", "Never"],
              ]}
              onChange={(v) => send({ cmd: "setApp", app: { dock: v } })}
            />
          </Row>
        </Section>
      )}
      <Section title="Updates" detail={state.platform === "linux" ? "On Linux, bb1 is built from source for now." : undefined}>
        <Row title="bb1" detail={state.updateStatus ? `${state.build} · ${state.updateStatus.text}` : state.build}>
          {state.updateStatus?.canCheck && (
            <button className="pill secondary small" onClick={() => send({ cmd: "checkUpdates" })}>
              Check now
            </button>
          )}
        </Row>
        {state.platform !== "linux" && (
          <Row title="Channel" detail={s.nightly ? "Every nightly, as soon as it's out" : "Releases only"}>
            <Segmented<"stable" | "nightly">
              value={s.nightly ? "nightly" : "stable"}
              options={[
                ["stable", "Stable"],
                ["nightly", "Nightly"],
              ]}
              onChange={(v) => set({ nightly: v === "nightly" })}
            />
          </Row>
        )}
      </Section>
      <Section title="Help">
        <Row title="Logs" detail={state.logDir}>
          <button className="pill secondary small" onClick={() => send({ cmd: "openLogs" })}>
            Open folder
          </button>
        </Row>
      </Section>
    </aside>
  );
}

function ControllerRow({ d }: { d: NonNullable<State["controllerDriver"]> }) {
  const detail = d.state === "failed" ? `Couldn't install the controller driver: ${d.error ?? ""}` : "Friends' controllers become Xbox controllers here (needs the ViGEmBus driver)";
  return (
    <Row title="Game controllers" detail={detail}>
      {d.state === "ready" && <span className="muted small-text">Ready</span>}
      {(d.state === "downloading" || d.state === "installing") && <span className="muted small-text">{d.state === "downloading" ? "Downloading…" : "Installing…"}</span>}
      {(d.state === "missing" || d.state === "failed") && (
        <button className="pill primary small" onClick={() => send({ cmd: "installControllerDriver" })}>
          {d.state === "missing" ? "Install driver" : "Try again"}
        </button>
      )}
    </Row>
  );
}

function layoutDetail(l: ModifierLayout, superName: string) {
  if (l === "mac") return "Alt is ⌘ and the key next to it ⌥, where they sit on a Mac keyboard";
  if (l === "ctrl") return `Ctrl is ⌘, so Ctrl+C copies; ${superName} is ⌃`;
  return `${superName} is ⌘, Alt is ⌥, Ctrl is ⌃`;
}

function Section({ title, detail, children }: { title: string; detail?: string; children: React.ReactNode }) {
  return (
    <section>
      <h2>{title}</h2>
      {detail && <p className="muted">{detail}</p>}
      <div className="group">{children}</div>
    </section>
  );
}

function Row({ title, detail, children }: { title: string; detail?: string; children?: React.ReactNode }) {
  return (
    <div className="row">
      <div className="row-text">
        <div className="row-title">{title}</div>
        {detail && <div className="row-detail">{detail}</div>}
      </div>
      {children && <div className="row-control">{children}</div>}
    </div>
  );
}

// MARK: Controls

function Toggle({ label, on, onChange }: { label: string; on: boolean; onChange: (on: boolean) => void }) {
  return <button role="switch" aria-label={label} aria-checked={on} className={`toggle ${on ? "on" : ""}`} onClick={() => onChange(!on)} />;
}

function Segmented<T extends string>({ value, options, onChange }: { value: T; options: [T, string][]; onChange: (v: T) => void }) {
  return (
    <div className="segmented">
      {options.map(([v, label]) => (
        <button key={v} className={v === value ? "on" : ""} onClick={() => onChange(v)}>
          {label}
        </button>
      ))}
    </div>
  );
}

/** bb1's mark (as in its icon): a screen with two eyes looking to the right, cut out of it. Asleep: eyes closed. */
function Mark({ size = 20, asleep }: { size?: number; asleep?: boolean }) {
  const screen = "M19 0h46a19 19 0 0 1 19 19v28a19 19 0 0 1-19 19H19A19 19 0 0 1 0 47V19A19 19 0 0 1 19 0Z";
  const open = "M38.5 17a5.5 5.5 0 0 0-5.5 5.5v14a5.5 5.5 0 0 0 11 0v-14a5.5 5.5 0 0 0-5.5-5.5ZM62.5 17a5.5 5.5 0 0 0-5.5 5.5v14a5.5 5.5 0 0 0 11 0v-14a5.5 5.5 0 0 0-5.5-5.5Z";
  return (
    <svg className="mark" width={size} height={(size * 66) / 84} viewBox="0 0 84 66" fill="currentColor" aria-hidden>
      <path fillRule="evenodd" d={asleep ? screen : screen + open} />
      {asleep && <path d="M29 31q7.5 8 15 0M55 31q7.5 8 15 0" fill="none" stroke="var(--bg)" strokeWidth="6" strokeLinecap="round" />}
    </svg>
  );
}
