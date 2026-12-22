// The small parts every screen shares: switches, dialogs, menus' surfaces and bb1's face.

import { useEffect, useRef, useState } from "react";

/** Keeps something on screen while it animates away: "in", then "out" for `ms`, then null. */
export function usePresence(open: boolean, ms: number): "in" | "out" | null {
  const [shown, setShown] = useState(open);
  if (open && !shown) setShown(true);
  useEffect(() => {
    if (open || !shown) return;
    const t = setTimeout(() => setShown(false), ms);
    return () => clearTimeout(t);
  }, [open, shown, ms]);
  return open ? "in" : shown ? "out" : null;
}

/** Closes on a click outside `within` (the popover and the button that opens it), or Escape. */
export function useDismiss(within: string, onClose: () => void) {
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

/** Anything that opens over the window. A click beside it, or Escape, closes it. */
export function Modal({ className, label, leaving, onClose, children }: { className: string; label: string; leaving?: boolean; onClose: () => void; children: React.ReactNode }) {
  const close = useRef(onClose);
  close.current = onClose;
  const panel = useRef<HTMLDivElement>(null);
  useEffect(() => {
    // The keyboard goes with it, unless something inside already took it (autoFocus).
    const before = document.activeElement as HTMLElement | null;
    if (!panel.current?.contains(before)) panel.current?.focus();
    // Only the one on top: a question asked over Settings goes first.
    const onTop = () => [...document.querySelectorAll("[role=dialog]")].at(-1) === panel.current;
    const esc = (e: KeyboardEvent) => e.key === "Escape" && onTop() && close.current();
    document.addEventListener("keydown", esc);
    return () => {
      document.removeEventListener("keydown", esc);
      if (before?.isConnected) before.focus();
    };
  }, []);
  return (
    <div className={`modal-backdrop ${leaving ? "leaving" : ""}`} onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div ref={panel} className={`glass ${className}`} role="dialog" aria-modal aria-label={label} tabIndex={-1}>
        {children}
      </div>
    </div>
  );
}

/** A question or one field, with the answer on the right. */
export function Dialog(p: { title: string; detail?: string; ok: string; disabled?: boolean; onOk: () => void; onCancel: () => void; children?: React.ReactNode }) {
  return (
    <Modal className="dialog" label={p.title} onClose={p.onCancel}>
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (!p.disabled) p.onOk();
        }}
      >
        <h2>{p.title}</h2>
        {p.detail && <p>{p.detail}</p>}
        {p.children}
        <div className="dialog-actions">
          <button type="button" className="button quiet" onClick={p.onCancel}>
            Cancel
          </button>
          <button type="submit" className="button" autoFocus={!p.children} disabled={p.disabled}>
            {p.ok}
          </button>
        </div>
      </form>
    </Modal>
  );
}

export function Toggle({ label, on, onChange }: { label: string; on: boolean; onChange: (on: boolean) => void }) {
  return <button role="switch" aria-label={label} aria-checked={on} className={`toggle ${on ? "on" : ""}`} onClick={() => onChange(!on)} />;
}

export function Segmented<T extends string>({ value, options, onChange }: { value: T; options: [T, string][]; onChange: (v: T) => void }) {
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
export function Mark({ size = 20, asleep }: { size?: number; asleep?: boolean }) {
  const screen = "M19 0h46a19 19 0 0 1 19 19v28a19 19 0 0 1-19 19H19A19 19 0 0 1 0 47V19A19 19 0 0 1 19 0Z";
  const open = "M38.5 17a5.5 5.5 0 0 0-5.5 5.5v14a5.5 5.5 0 0 0 11 0v-14a5.5 5.5 0 0 0-5.5-5.5ZM62.5 17a5.5 5.5 0 0 0-5.5 5.5v14a5.5 5.5 0 0 0 11 0v-14a5.5 5.5 0 0 0-5.5-5.5Z";
  return (
    <svg className="mark" width={size} height={(size * 66) / 84} viewBox="0 0 84 66" fill="currentColor" aria-hidden>
      <path fillRule="evenodd" d={asleep ? screen : screen + open} />
      {asleep && <path d="M29 31q7.5 8 15 0M55 31q7.5 8 15 0" fill="none" stroke="var(--bg)" strokeWidth="6" strokeLinecap="round" />}
    </svg>
  );
}
