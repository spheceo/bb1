// Files between computers: the button at the top with what's going back and forth, and the screen that
// asks which computer to send to, while files are dragged over the window or after "Send with bb1".

import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { ArrowDown, ArrowUp, Check, FolderOpen, RotateCw, Send, X } from "lucide-react";
import { send } from "./bridge";
import { useDismiss, usePresence } from "./controls";
import type { DropEvent, FilesState, Transfer } from "./types";

type Name = (name: string) => string;

/** Files dragged over the window: how many, and where the pointer is. */
export function useDrop() {
  const [drag, setDrag] = useState<DropEvent | null>(null);
  useEffect(() => {
    window.bb1Drop = (e) => {
      if (e.kind !== "drop") return setDrag(e.kind === "over" ? e : null);
      const target = e.x === undefined || e.y === undefined ? null : targetAt(e.x, e.y);
      setDrag(null);
      // Next to all of them: the screen stays, and asks (state.files.sending).
      if (target) send({ cmd: "sendFiles", to: target });
    };
    return () => {
      window.bb1Drop = undefined;
    };
  }, []);
  return drag;
}

function targetAt(x: number, y: number) {
  return document.elementFromPoint(x, y)?.closest<HTMLElement>("[data-send-to]")?.dataset.sendTo;
}

/** "Send film.mov to": your computers, to drop it on or click. */
export function SendTo({ files, drag, name, screen }: { files: FilesState; drag: DropEvent | null; name: Name; screen: (computer: string) => React.ReactNode }) {
  const asking = files.sending;
  const shown = usePresence(!!drag || !!asking, 200);
  const last = useRef(asking);
  if (asking) last.current = asking;
  const panel = useRef<HTMLDivElement>(null);
  const [over, setOver] = useState<string | undefined>();
  useLayoutEffect(() => {
    setOver(drag?.x === undefined || drag.y === undefined ? undefined : targetAt(drag.x, drag.y));
  }, [drag]);
  useEffect(() => {
    if (!asking) return;
    panel.current?.querySelector<HTMLElement>("[data-send-to]")?.focus();
    const esc = (e: KeyboardEvent) => e.key === "Escape" && send({ cmd: "forgetDropped" });
    document.addEventListener("keydown", esc);
    return () => document.removeEventListener("keydown", esc);
  }, [!!asking]);
  if (!shown) return null;
  const count = drag?.count ?? 0;
  const what = asking?.label ?? last.current?.label ?? (count === 1 ? "it" : count > 1 ? `${count} files` : "them");
  return (
    <div
      ref={panel}
      className={`send-to ${shown === "out" ? "leaving" : ""}`}
      role="dialog"
      aria-modal
      aria-label="Send files"
      onMouseDown={(e) => asking && !(e.target as Element).closest("button") && send({ cmd: "forgetDropped" })}
    >
      <h1>{files.to.length === 0 ? "Nobody to send to yet" : asking ? `Send ${what} to` : `Drop ${what} on a computer`}</h1>
      {files.to.length === 0 && <p>Open bb1 on your other computer. It has to be this version or newer.</p>}
      <div className="send-targets">
        {files.to.map((c, i) => (
          <button
            key={c.id}
            data-send-to={c.id}
            className={`send-target ${over === c.id ? "over" : ""}`}
            style={{ animationDelay: `${i * 35}ms` }}
            onClick={() => asking && send({ cmd: "sendFiles", to: c.id })}
          >
            <div className="send-screen">{screen(c.name)}</div>
            <span>{name(c.name)}</span>
          </button>
        ))}
      </div>
      {asking && (
        <button className="button quiet" onClick={() => send({ cmd: "forgetDropped" })}>
          Cancel
        </button>
      )}
    </div>
  );
}

const busy = (t: Transfer) => t.phase === "waiting" || t.phase === "moving";

export function FilesButton({ files, name }: { files: FilesState; name: Name }) {
  const [open, setOpen] = useState(false);
  const moving = files.transfers.filter(busy);
  const newest = files.transfers[0]?.id;
  // One that begins opens the list, so it's clear it's going. Not the ones from before the window opened.
  const seen = useRef(newest);
  useEffect(() => {
    if (newest && newest !== seen.current && moving.some((t) => t.id === newest)) setOpen(true);
    seen.current = newest;
  }, [newest]);
  // The ring closes, and is a tick for a moment.
  const was = useRef(false);
  const [done, setDone] = useState(false);
  useEffect(() => {
    if (was.current && moving.length === 0 && files.transfers[0]?.phase === "done") {
      setDone(true);
      const t = setTimeout(() => setDone(false), 2600);
      was.current = false;
      return () => clearTimeout(t);
    }
    was.current = moving.length > 0;
  }, [moving.length === 0]);
  const fraction = moving.reduce((sum, t) => sum + t.fraction, 0) / Math.max(1, moving.length);
  return (
    <div className="files-anchor">
      <button className={`icon-button files-button ${moving.length ? "busy" : ""} ${done ? "done" : ""}`} title="Send files" aria-label="Send files" aria-expanded={open} onClick={() => setOpen(!open)}>
        {moving.length > 0 && <Ring fraction={fraction} />}
        {done ? <Check size={17} strokeWidth={2.6} /> : moving.length === 0 ? <Send size={16} /> : moving.every((t) => t.incoming) ? <ArrowDown size={14} strokeWidth={2.6} /> : <ArrowUp size={14} strokeWidth={2.6} />}
      </button>
      {open && <FilesPopover files={files} name={name} onClose={() => setOpen(false)} />}
    </div>
  );
}

function Ring({ fraction }: { fraction: number }) {
  const around = 2 * Math.PI * 12;
  return (
    <svg className="files-ring" viewBox="0 0 28 28" aria-hidden>
      <circle cx="14" cy="14" r="12" />
      <circle cx="14" cy="14" r="12" strokeDasharray={around} strokeDashoffset={around * (1 - Math.max(0.03, fraction))} />
    </svg>
  );
}

function FilesPopover({ files, name, onClose }: { files: FilesState; name: Name; onClose: () => void }) {
  useDismiss(".files-anchor", onClose);
  return (
    <div className="popover glass files-popover">
      {files.transfers.length > 0 && (
        <div className="transfers">
          {files.transfers.map((t) => (
            <TransferRow key={t.id} t={t} name={name} />
          ))}
        </div>
      )}
      <h2>Send files to</h2>
      {files.to.length === 0 && <p>Nobody yet. Open bb1 on your other computer, this version or newer.</p>}
      {files.to.map((c) => (
        <button key={c.id} className="menu-item" onClick={() => send({ cmd: "pickFiles", to: c.id })}>
          <span className="viewer-name">{name(c.name)}</span>
          <Send size={14} />
        </button>
      ))}
      <button className="menu-item files-folder" onClick={() => send({ cmd: "openFolder" })}>
        <span className="viewer-name">Received files</span>
        <FolderOpen size={15} />
      </button>
    </div>
  );
}

function TransferRow({ t, name }: { t: Transfer; name: Name }) {
  const action = (label: string, icon: React.ReactNode, onClick: () => void) => (
    <button className="access" title={label} aria-label={label} onClick={onClick}>
      {icon}
    </button>
  );
  // "Sending to Sam’s MacBook Air" → "Sending to MacBook Air"
  const status = t.status.replace(t.peer, name(t.peer));
  return (
    <div className={`transfer ${t.phase}`}>
      <div className="transfer-text">
        <div className="transfer-name" title={t.name}>
          {t.name}
        </div>
        <div className="transfer-status">
          {status}
          {busy(t) && t.progress && <div>{t.progress}</div>}
        </div>
        {busy(t) && (
          <div className="transfer-bar">
            <i style={{ transform: `scaleX(${Math.max(0.01, t.fraction)})` }} />
          </div>
        )}
      </div>
      {busy(t) && action("Cancel", <X size={15} />, () => send({ cmd: "cancelTransfer", id: t.id }))}
      {t.phase === "done" && t.incoming && action("Show it", <FolderOpen size={15} />, () => send({ cmd: "showTransfer", id: t.id }))}
      {t.phase === "failed" && !t.incoming && action("Try again", <RotateCw size={14} />, () => send({ cmd: "retryTransfer", id: t.id }))}
      {!busy(t) && action("Clear", <X size={15} />, () => send({ cmd: "clearTransfer", id: t.id }))}
    </div>
  );
}
