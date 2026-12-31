// What every bb1 app (Linux and Windows in Rust, the Mac in Swift) tells the UI, and what the UI
// asks of it. The app sends the whole `State` whenever something changes; the UI sends `Command`s.
// Keep this file and the apps' bridges in step (apps/windows/src/linux/ui.rs).

export type Platform = "linux" | "windows" | "mac";

export interface Computer {
  /** The name it announces (also its key). */
  name: string;
  /** Where to connect; absent while offline. */
  address?: string;
  online: boolean;
  /** Paired, or on this Tailscale account: connects without a code. */
  quiet: boolean;
  latencyMs?: number;
  /** Bumps with every new screenshot; fetch `bb1://…/preview/<name>?v=<version>` (see `previewUrl`). */
  previewVersion?: number;
  /** "2 min ago": when the screenshot was taken, for offline computers. */
  previewAgo?: string;
  /** It's paired with this one, so it can be forgotten (it pairs again next time). */
  canForget?: boolean;
  /** It runs an older bb1 than the newest: offer to update it (Mac). */
  canUpdate?: boolean;
  /** Mac: how to reach it when both work, and whether it can be renamed here. */
  route?: "home" | "tailscale";
  routes?: ("home" | "tailscale")[];
  canRename?: boolean;
  /** Being updated right now (0…1). */
  updating?: number;
}

export interface Stream {
  label: string;
  status: string;
  connected: boolean;
  /** The other computer shows a 6-digit code to type here. */
  askingCode?: string;
}

export interface Viewer {
  id: number;
  name: string;
  mouse: boolean;
  keyboard: boolean;
  controller: boolean;
}

export interface Sharing {
  state: "off" | "starting" | "on" | "failed";
  error?: string;
  /** What sharing needs here ("Needs an NVIDIA graphics card"). */
  note?: string;
  /** This computer's addresses, to connect by hand. */
  addresses?: string;
  /** Someone is pairing: show them this code. */
  pairing?: { device: string; code: string };
  viewers: Viewer[];
}

export type ModifierLayout = "standard" | "mac" | "ctrl";

export interface Settings {
  sound: boolean;
  clipboard: boolean;
  modifierLayout: ModifierLayout;
  allowTailscale: boolean;
  allowPairing: boolean;
  sharing: boolean;
  nightly: boolean;
  /** Take files from the other computers. */
  receiveFiles?: boolean;
}

/** One transfer. The app writes the words, so they're the same in the stream window and here. */
export interface Transfer {
  id: string;
  /** "holiday.mov", "3 files" */
  name: string;
  peer: string;
  incoming: boolean;
  phase: "waiting" | "moving" | "done" | "failed" | "cancelled";
  /** 0…1 */
  fraction: number;
  /** "Sending to Studio", "Saved in Downloads/bb1", or what went wrong. */
  status: string;
  /** "1.2 of 4.2 GB, 2 min left" */
  progress?: string;
}

export interface FilesState {
  /** Where files that come in are saved ("~/Downloads/bb1"), and whether that's the usual place. */
  folder: string;
  isDefault: boolean;
  /** Computers where bb1 is open: they can be sent files, connected or not. */
  to: { id: string; name: string }[];
  /** Newest first. */
  transfers: Transfer[];
  /** Files waiting for a computer to be picked (dropped here, or "Send with bb1"). */
  sending?: { label: string };
}

/** Files dragged over the window. The web view doesn't tell the page where they are on the disk, so the
 *  app takes the drop and tells the page where the pointer is (px in the page). */
export interface DropEvent {
  kind: "over" | "leave" | "drop";
  x?: number;
  y?: number;
  count?: number;
}

/** The update button at the top: "Install Update", "Updating · 40%", "Updated". The version is in Settings. */
export interface UpdatePill {
  kind: "offer" | "busy" | "done" | "failed";
  label: string;
  progress?: number;
  /** Also updates these computers first (they run an older bb1). */
  also?: string[];
}

export interface MutedApp {
  id: string;
  name: string;
  muted: boolean;
}

export type Page = "computers" | "settings";

export type Edge = "top" | "bottom" | "left" | "right" | "topLeft" | "topRight" | "bottomLeft" | "bottomRight";

/** The window has no title bar: the page reaches its top edge, and moves and closes the window itself. */
export interface Frame {
  /** Mac: the system's window buttons sit over the page. How far they reach from the left, and the middle
   *  of their row (px). */
  left?: number;
  middle?: number;
  /** The buttons the page draws, in order (Windows, Linux). */
  buttons?: ("minimize" | "maximize" | "close")[];
  maximized?: boolean;
  /** The edges the page has to resize the window by; the system takes care of the others. */
  edges?: Edge[];
}

export interface State {
  platform: Platform;
  /** Absent: the window still has a title bar. */
  frame?: Frame;
  /** This computer's name. */
  me: string;
  /** "v0.0.1", "nightly-38" */
  build: string;
  tailscaleRunning: boolean;
  computers: Computer[];
  stream: Stream | null;
  /** Why the last connection ended (not shown for a plain disconnect). */
  lastEnded?: string;
  sharing: Sharing;
  settings: Settings;
  logDir: string;
  update?: UpdatePill;
  /** Settings → Updates: "Up to date", "v0.0.2 is ready", … */
  updateStatus?: { text: string; canCheck: boolean };
  /** Computers that sign in here without a code (Settings → Forget all). */
  pairedCount?: number;
  /** Apps whose sound isn't shared (Windows, Mac). */
  mutedApps?: MutedApp[];
  /** Windows: the ViGEmBus driver friends' controllers need. */
  controllerDriver?: { state: "ready" | "missing" | "downloading" | "installing" | "failed"; error?: string };
  /** Mac: "bb1 mic", which apps here record from when a connected computer shares its microphone. */
  mic?: { state: "ready" | "missing" | "outdated" | "installing" | "failed"; error?: string };
  /** Mac: what sharing needs from System Settings. */
  permissions?: {
    screenRecording: boolean;
    accessibility: boolean;
    /** What this macOS calls the Accessibility permission (renamed in 27, again in 27.3). */
    accessibilityName?: string;
    /** How to allow it, where it takes more than a switch. */
    accessibilitySteps?: string;
  };
  /** Sending files. Absent: this app can't. */
  files?: FilesState;
  /** Mac, Linux: how bb1 sits on this computer. `dock`: Mac only. */
  app?: { openAtLogin: boolean; keepRunning: boolean; dock?: "always" | "open" | "never" };
}

export type Command =
  | { cmd: "connect"; address: string; label: string }
  | { cmd: "disconnect" }
  | { cmd: "sendCode"; code: string }
  /** The computer being looked at, and how many pixels wide its picture is shown: that one comes sharp. */
  | { cmd: "look"; name: string; width: number }
  /** `confirmed`: the page already asked whether to cut off who's watching. */
  | { cmd: "setSharing"; on: boolean; confirmed?: boolean }
  | { cmd: "setViewerAccess"; id: number; what: "mouse" | "keyboard" | "controller"; on: boolean }
  | { cmd: "disconnectViewer"; id: number }
  | { cmd: "setSettings"; settings: Partial<Settings> }
  | { cmd: "openLogs" }
  | { cmd: "dismissEnded" }
  | { cmd: "ready" }
  // The window (see Frame)
  | { cmd: "dragWindow" }
  /** A double click on the top: whatever that does to a window here (fills the screen, or back). */
  | { cmd: "zoomWindow" }
  | { cmd: "minimizeWindow" }
  | { cmd: "closeWindow" }
  | { cmd: "resizeWindow"; edge: Edge }
  // Updates
  | { cmd: "update" }
  | { cmd: "updateComputer"; name: string }
  | { cmd: "checkUpdates" }
  | { cmd: "dismissUpdate" }
  // A computer's menu
  | { cmd: "forgetComputer"; name: string }
  | { cmd: "renameComputer"; name: string; newName: string }
  | { cmd: "setRoute"; name: string; route: "home" | "tailscale" }
  // Sharing
  | { cmd: "cancelPairing" }
  | { cmd: "forgetPaired" }
  | { cmd: "setMuted"; id: string; muted: boolean }
  | { cmd: "installControllerDriver" }
  /** Asks for the admin password. Also how an outdated one is replaced. */
  | { cmd: "installMic" }
  | { cmd: "removeMic" }
  // Files
  /** Pick files in the system's own window, then send them. */
  | { cmd: "pickFiles"; to: string }
  /** Send what's waiting (`files.sending`, or what was just dropped). */
  | { cmd: "sendFiles"; to: string }
  | { cmd: "forgetDropped" }
  | { cmd: "cancelTransfer"; id: string }
  | { cmd: "clearTransfer"; id: string }
  | { cmd: "retryTransfer"; id: string }
  | { cmd: "showTransfer"; id: string }
  | { cmd: "openFolder" }
  | { cmd: "chooseFolder" }
  | { cmd: "resetFolder" }
  | { cmd: "fixPermission"; which: "screenRecording" | "accessibility" }
  | { cmd: "setApp"; app: Partial<NonNullable<State["app"]>> };
