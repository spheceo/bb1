// The window's own business, for apps whose window has no title bar (types.ts, Frame): the top of the
// page drags it, and on Windows and Linux the page draws the window's buttons.

import { useEffect } from "react";
import { Minus, Square, Copy, X } from "lucide-react";
import { send } from "./bridge";
import type { State } from "./types";

/** How much of the top drags the window. */
const DRAG_HEIGHT = 56;
const OWN_CLICKS = "button, input, a, .popover, .menu, .send-to, .window-edge, [role=dialog]";

export function useWindowDrag(state: State | null) {
  const on = !!state?.frame;
  const mac = state?.platform === "mac";
  useEffect(() => {
    if (!on) return;
    const free = (e: MouseEvent) => e.button === 0 && e.clientY < DRAG_HEIGHT && !(e.target as Element).closest?.(OWN_CLICKS);
    const down = (e: MouseEvent) => {
      if (!free(e)) return;
      // Moving the window isn't a click beside whatever's open.
      if ((e.target as Element).closest?.(".modal-backdrop")) e.stopPropagation();
      if (e.detail === 1) send({ cmd: "dragWindow" });
      else if (e.detail === 2 && !mac) send({ cmd: "zoomWindow" });
    };
    // The Mac zooms when the second click ends, so a drag that starts with a double click still drags.
    const up = (e: MouseEvent) => mac && e.detail === 2 && free(e) && send({ cmd: "zoomWindow" });
    document.addEventListener("mousedown", down, true);
    document.addEventListener("mouseup", up, true);
    return () => {
      document.removeEventListener("mousedown", down, true);
      document.removeEventListener("mouseup", up, true);
    };
  }, [on, mac]);
}

export function WindowFrame({ state }: { state: State }) {
  const f = state.frame;
  if (!f) return null;
  return (
    <>
      {!f.maximized && f.edges?.map((edge) => <div key={edge} className={`window-edge ${edge}`} onMouseDown={(e) => e.button === 0 && send({ cmd: "resizeWindow", edge })} />)}
      {f.buttons && f.buttons.length > 0 && (
        <div className="window-buttons">
          {f.buttons.map((b) =>
            b === "minimize" ? (
              <button key={b} tabIndex={-1} aria-label="Minimize" onClick={() => send({ cmd: "minimizeWindow" })}>
                <Minus size={15} />
              </button>
            ) : b === "maximize" ? (
              <button key={b} tabIndex={-1} aria-label={f.maximized ? "Restore" : "Maximize"} onClick={() => send({ cmd: "zoomWindow" })}>
                {f.maximized ? <Copy size={12} className="restore" /> : <Square size={12} />}
              </button>
            ) : (
              <button key={b} tabIndex={-1} className="close" aria-label="Close" onClick={() => send({ cmd: "closeWindow" })}>
                <X size={16} />
              </button>
            ),
          )}
        </div>
      )}
    </>
  );
}
