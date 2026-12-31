// Settings: a panel in the middle of the window. A click beside it closes it.

import { useState } from "react";
import { X } from "lucide-react";
import { send } from "./bridge";
import { Dialog, Modal, Segmented, Toggle } from "./controls";
import type { ModifierLayout, State } from "./types";

type Tab = "sharing" | "files" | "sound" | "connecting" | "app";

export function noun(state: State) {
  return state.platform === "mac" ? "Mac" : state.platform === "windows" ? "PC" : "computer";
}

export function SettingsPanel({ state, setSharing, leaving, onClose }: { state: State; setSharing: (on: boolean) => void; leaving: boolean; onClose: () => void }) {
  const [tab, setTab] = useState<Tab>("sharing");
  const [forgetting, setForgetting] = useState(false);
  const tabs: [Tab, string][] = [["sharing", "Sharing"]];
  if (state.files) tabs.push(["files", "Files"]);
  if (state.mutedApps) tabs.push(["sound", "Sound"]);
  if (state.platform !== "mac") tabs.push(["connecting", "Connecting"]);
  tabs.push(["app", state.app ? "App" : "Updates"]);
  return (
    <>
      <Modal className="settings" label="Settings" leaving={leaving} onClose={onClose}>
        <nav>
          <h1>Settings</h1>
          {tabs.map(([id, label]) => (
            <button key={id} className={id === tab ? "on" : ""} aria-current={id === tab} onClick={() => setTab(id)}>
              {label}
            </button>
          ))}
        </nav>
        <div className="settings-page" key={tab}>
          {tab === "sharing" && <SharingTab state={state} setSharing={setSharing} onForgetAll={() => setForgetting(true)} />}
          {tab === "files" && state.files && <FilesTab state={state} files={state.files} />}
          {tab === "sound" && <SoundTab state={state} />}
          {tab === "connecting" && <ConnectingTab state={state} />}
          {tab === "app" && <AppTab state={state} />}
        </div>
        <button className="icon-button settings-close" title="Close" aria-label="Close" onClick={onClose}>
          <X size={17} />
        </button>
      </Modal>
      {forgetting && (
        <Dialog
          title="Forget all paired computers?"
          detail="They’ll need a new code the next time they connect here, unless they’re on your Tailscale."
          ok="Forget all"
          onCancel={() => setForgetting(false)}
          onOk={() => {
            setForgetting(false);
            send({ cmd: "forgetPaired" });
          }}
        />
      )}
    </>
  );
}

function SharingTab({ state, setSharing, onForgetAll }: { state: State; setSharing: (on: boolean) => void; onForgetAll: () => void }) {
  const s = state.settings;
  const set = (settings: Partial<State["settings"]>) => send({ cmd: "setSettings", settings });
  const sharing = state.sharing.state === "on" || state.sharing.state === "starting";
  const shareDetail = sharing
    ? state.platform === "linux"
      ? "On while bb1 is running"
      : state.app?.openAtLogin
        ? "On, and starts at login"
        : "On"
    : state.sharing.state === "failed"
      ? state.sharing.error
      : "Off";
  return (
    <>
      <Section title={`This ${noun(state)}`} detail={state.sharing.note}>
        <Row title={`Share this ${noun(state)}`} detail={shareDetail}>
          <Toggle label={`Share this ${noun(state)}`} on={sharing} onChange={setSharing} />
        </Row>
        {state.permissions && !state.permissions.screenRecording && (
          <Row title="Screen Recording" detail="Needed so your other computers can see this screen">
            <button className="button small" onClick={() => send({ cmd: "fixPermission", which: "screenRecording" })}>
              Allow…
            </button>
          </Row>
        )}
        {state.permissions && !state.permissions.accessibility && (
          <Row
            title={state.permissions.accessibilityName ?? "Accessibility"}
            detail={state.permissions.accessibilitySteps ?? "Needed so your other computers can control this one"}
          >
            <button className="button small" onClick={() => send({ cmd: "fixPermission", which: "accessibility" })}>
              Allow…
            </button>
          </Row>
        )}
        {state.controllerDriver && <ControllerRow d={state.controllerDriver} />}
        {state.mic && <MicRow mic={state.mic} />}
        {state.sharing.addresses && <Row title="Addresses" detail={state.sharing.addresses} />}
      </Section>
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
              <button className="button quiet small" onClick={onForgetAll}>
                Forget all
              </button>
            )}
          </Row>
        )}
      </Section>
    </>
  );
}

function FilesTab({ state, files }: { state: State; files: NonNullable<State["files"]> }) {
  const on = state.settings.receiveFiles ?? true;
  return (
    <Section title="Files from your other computers" detail="Whoever can connect here without a code can also send files, while bb1 is open.">
      <Row title="Receive files" detail={on ? "They’re only saved, never opened" : "Nobody can send files here"}>
        <Toggle label="Receive files" on={on} onChange={(receiveFiles) => send({ cmd: "setSettings", settings: { receiveFiles } })} />
      </Row>
      <Row title="Save in" detail={files.folder}>
        <div className="row-buttons">
          {!files.isDefault && (
            <button className="button quiet small" onClick={() => send({ cmd: "resetFolder" })}>
              Reset
            </button>
          )}
          <button className="button quiet small" onClick={() => send({ cmd: "chooseFolder" })}>
            Change…
          </button>
        </div>
      </Row>
      <Row title="Received files">
        <button className="button quiet small" onClick={() => send({ cmd: "openFolder" })}>
          Open folder
        </button>
      </Row>
    </Section>
  );
}

function SoundTab({ state }: { state: State }) {
  const apps = state.mutedApps ?? [];
  return (
        <Section title="Share sound from" detail="A browser is one app: all its tabs, or none.">
          {apps.length === 0 && <Row title="No apps to leave out here" />}
          {apps.map((a) => (
            <Row key={a.id} title={a.name}>
              <Toggle label={a.name} on={!a.muted} onChange={(on) => send({ cmd: "setMuted", id: a.id, muted: !on })} />
            </Row>
          ))}
        </Section>
  );
}

function ConnectingTab({ state }: { state: State }) {
  const s = state.settings;
  const set = (settings: Partial<State["settings"]>) => send({ cmd: "setSettings", settings });
  const superName = state.platform === "windows" ? "Windows key" : "Super";
  return (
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
  );
}

function AppTab({ state }: { state: State }) {
  const s = state.settings;
  const set = (settings: Partial<State["settings"]>) => send({ cmd: "setSettings", settings });
  return (
    <>
      {state.app && (
        <Section title="App">
          <Row title="Open at login">
            <Toggle label="Open at login" on={state.app.openAtLogin} onChange={(on) => send({ cmd: "setApp", app: { openAtLogin: on } })} />
          </Row>
          <Row title="Keep running when closed" detail={state.platform === "mac" ? "In the menu bar" : "In the bar, if your desktop has one"}>
            <Toggle label="Keep running when closed" on={state.app.keepRunning} onChange={(on) => send({ cmd: "setApp", app: { keepRunning: on } })} />
          </Row>
          {state.app.dock && (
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
          )}
        </Section>
      )}
      <Section title="Updates" detail={state.platform === "linux" ? "On Linux, bb1 is built from source for now." : undefined}>
        <Row title="bb1" detail={state.updateStatus ? `${state.build} · ${state.updateStatus.text}` : state.build}>
          {state.updateStatus?.canCheck && (
            <button className="button quiet small" onClick={() => send({ cmd: "checkUpdates" })}>
              Check now
            </button>
          )}
          {state.update?.kind === "offer" && !state.updateStatus?.canCheck && (
            <button className="button small" onClick={() => send({ cmd: "update" })}>
              Install
            </button>
          )}
        </Row>
        {state.platform !== "linux" && (
          <Row title="Channel" detail={s.nightly ? "Releases, and test builds in between" : "Releases only"}>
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
          <button className="button quiet small" onClick={() => send({ cmd: "openLogs" })}>
            Open folder
          </button>
        </Row>
      </Section>
    </>
  );
}

function ControllerRow({ d }: { d: NonNullable<State["controllerDriver"]> }) {
  const detail = d.state === "failed" ? `Couldn't install the controller driver: ${d.error ?? ""}` : "Friends' controllers become Xbox controllers here (needs the ViGEmBus driver)";
  return (
    <Row title="Game controllers" detail={detail}>
      {d.state === "ready" && <span className="muted small-text">Ready</span>}
      {(d.state === "downloading" || d.state === "installing") && <span className="muted small-text">{d.state === "downloading" ? "Downloading…" : "Installing…"}</span>}
      {(d.state === "missing" || d.state === "failed") && (
        <button className="button small" onClick={() => send({ cmd: "installControllerDriver" })}>
          {d.state === "missing" ? "Install driver" : "Try again"}
        </button>
      )}
    </Row>
  );
}

function MicRow({ mic }: { mic: NonNullable<State["mic"]> }) {
  const detail =
    mic.state === "failed"
      ? mic.error
      : mic.state === "ready"
        ? "Pick “bb1 mic” in an app here to use the mic of whoever is connected"
        : mic.state === "outdated"
          ? "There’s a newer bb1 mic"
          : "Use the mic of the computer you connect from. Adds “bb1 mic” to this Mac, and asks for its password";
  const install = { missing: "Add", outdated: "Update", failed: "Try again" }[mic.state as string];
  return (
    <Row title="Microphone" detail={detail}>
      {mic.state === "installing" && <span className="muted small-text">One moment…</span>}
      {install && (
        <button className="button small" onClick={() => send({ cmd: "installMic" })}>
          {install}
        </button>
      )}
      {mic.state === "ready" && (
        <button className="button quiet small" onClick={() => send({ cmd: "removeMic" })}>
          Remove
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
