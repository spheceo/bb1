// What the window shows from "Connect" until the other computer's screen is there: bb1's face looking
// around for it, the pairing code when it asks for one, and what went wrong when it doesn't work out.
// The stream's own window comes up over it with the first picture.

import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { reconnect, send } from "./bridge";
import type { State } from "./types";

export interface Attempt {
  phase: "looking" | "code" | "found" | "failed";
  /** The computer's name, as the app knows it. */
  label: string;
  /** The app's own words: what it's doing, or why it didn't work. */
  text: string;
}

/** How long the screen takes to open out of the face (styles.css, .opening). */
const OPENING_MS = 760;
/** After this long without an answer, say what could be wrong. */
const SLOW_MS = 8000;

/** Follows a connection from the first try to the first picture. null: nothing to show. */
export function useAttempt(state: State | null): Attempt | null {
  const [attempt, setAttempt] = useState<Attempt | null>(null);
  const next = state ? step(attempt, state) : null;
  if (next !== attempt) setAttempt(next);
  const found = next?.phase === "found";
  useEffect(() => {
    if (!found) return;
    const t = setTimeout(() => setAttempt(null), OPENING_MS);
    return () => clearTimeout(t);
  }, [found]);
  return next;
}

function step(was: Attempt | null, { stream, lastEnded }: State): Attempt | null {
  if (stream && !stream.connected) {
    const phase = stream.askingCode ? "code" : "looking";
    if (was?.phase === phase && was.label === stream.label && was.text === stream.status) return was;
    return { phase, label: stream.label, text: stream.status };
  }
  const trying = was?.phase === "looking" || was?.phase === "code";
  if (stream) {
    if (trying) return { ...was, phase: "found" };
    return was?.phase === "found" ? was : null;
  }
  if (trying && lastEnded) return { ...was, phase: "failed", text: lastEnded };
  return was?.phase === "failed" && lastEnded ? was : null;
}

export function Connecting({ attempt, name, screen }: { attempt: Attempt; name: string; screen: React.ReactNode }) {
  const { phase } = attempt;
  const face = useRef<HTMLDivElement>(null);
  const [digits, setDigits] = useState("");
  const [from, setFrom] = useState<React.CSSProperties | null>(null);
  const slow = useSlow(phase === "looking");

  // Found it: its screen opens out of the face, so start from exactly where the face is.
  useLayoutEffect(() => {
    if (phase !== "found") return setFrom(null);
    const r = face.current!.getBoundingClientRect();
    setFrom({
      "--top": `${r.top}px`,
      "--left": `${r.left}px`,
      "--right": `${window.innerWidth - r.right}px`,
      "--bottom": `${window.innerHeight - r.bottom}px`,
      "--round": `${(r.width * 19) / 84}px`,
    } as React.CSSProperties);
  }, [phase]);

  useEffect(() => {
    const key = (e: KeyboardEvent) => e.key === "Escape" && (phase === "failed" ? send({ cmd: "dismissEnded" }) : send({ cmd: "disconnect" }));
    document.addEventListener("keydown", key);
    return () => document.removeEventListener("keydown", key);
  }, [phase]);

  const retry = reconnect();
  return (
    <div className={`connecting ${phase}`} role="status">
      {from && (
        <div className="opening" style={from}>
          {screen}
        </div>
      )}
      <div ref={face} className="connecting-face">
        <Mascot mood={phase} look={phase === "code" ? digits.length / 6 : undefined} />
      </div>
      <div className="connecting-words" key={phase === "looking" || phase === "found" ? "try" : phase}>
        {phase === "code" ? (
          <>
            <h1>Type the code on {name}</h1>
            <p>It’s showing 6 digits. You only do this once.</p>
            <CodeBoxes digits={digits} setDigits={setDigits} />
          </>
        ) : phase === "failed" ? (
          <>
            <h1>Couldn’t connect to {name}</h1>
            <p>{attempt.text}</p>
          </>
        ) : (
          <>
            <h1>Connecting to {name}</h1>
            <p>{phase === "looking" && detail(attempt.text, slow, name)}</p>
          </>
        )}
        <div className="connecting-actions">
          {phase === "failed" && retry && (
            <button className="button" autoFocus onClick={() => send(retry)}>
              Try again
            </button>
          )}
          {phase === "failed" ? (
            <button className="button quiet" onClick={() => send({ cmd: "dismissEnded" })}>
              Close
            </button>
          ) : (
            <button className="button quiet" onClick={() => send({ cmd: "disconnect" })}>
              Cancel
            </button>
          )}
        </div>
      </div>
    </div>
  );
}

/** Under the name: nothing while it's quick, the app's own news ("Reconnecting…"), or a hint once it drags on. */
function detail(text: string, slow: boolean, name: string) {
  if (!/^connect(ing|ed)\b/i.test(text)) return text;
  return slow ? `Still trying. Is ${name} awake, with sharing on?` : "";
}

function useSlow(trying: boolean) {
  const [slow, setSlow] = useState(false);
  useEffect(() => {
    if (!trying) return;
    const t = setTimeout(() => setSlow(true), SLOW_MS);
    return () => {
      clearTimeout(t);
      setSlow(false);
    };
  }, [trying]);
  return slow;
}

function CodeBoxes({ digits, setDigits }: { digits: string; setDigits: (d: string) => void }) {
  const input = useRef<HTMLInputElement>(null);
  const sent = digits.length === 6;
  useEffect(() => input.current?.focus(), []);
  return (
    <div className={`code-boxes ${sent ? "sent" : ""}`} onClick={() => input.current?.focus()}>
      {Array.from({ length: 6 }, (_, i) => (
        <div key={i} className={`code-box ${i === digits.length ? "current" : ""}`}>
          {digits[i] ?? ""}
        </div>
      ))}
      <input
        ref={input}
        className="code-input"
        aria-label="6-digit code"
        inputMode="numeric"
        autoComplete="one-time-code"
        value={digits}
        readOnly={sent}
        onChange={(e) => {
          const d = e.target.value.replace(/\D/g, "").slice(0, 6);
          setDigits(d);
          if (d.length === 6) send({ cmd: "sendCode", code: d });
        }}
      />
    </div>
  );
}

/** bb1's face, alive: it looks around while connecting, reads along with the code, lights up when it's
 *  found the computer, and nods off when it can't. `look`: 0 (left) … 1 (right), instead of looking around. */
export function Mascot({ mood, look }: { mood: Attempt["phase"]; look?: number }) {
  const body = { width: 84, height: 66, rx: 19 };
  return (
    <svg className={`mascot ${mood}`} viewBox="0 0 84 66" aria-hidden>
      {mood === "looking" && [0, 1, 2].map((i) => <rect key={i} className="ripple" style={{ animationDelay: `${i * 0.8}s` }} {...body} />)}
      <g className="mascot-body">
        <rect {...body} fill="#fff" />
        {/* As in the mark, the eyes sit where they look to the right; 17 to the left of that, they look left. */}
        <g className="mascot-eyes" style={look === undefined ? undefined : { transform: `translate(${(look - 1) * 17}px, 2px)` }}>
          <g className="mascot-blink">
            <rect x="33" y="17" width="11" height="25" rx="5.5" />
            <rect x="57" y="17" width="11" height="25" rx="5.5" />
          </g>
        </g>
        <path className="mascot-happy" d="M20.5 35q7.5 -11 15 0M48.5 35q7.5 -11 15 0" />
        <path className="mascot-asleep" d="M20.5 32q7.5 8 15 0M48.5 32q7.5 8 15 0" />
      </g>
    </svg>
  );
}
