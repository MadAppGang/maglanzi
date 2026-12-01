import {
  KEYCODES,
  CATEGORIES,
  DEFAULT_CODES,
  CONTROLS,
  labelFor as keyLabelFor,
  hex,
  validCode,
  parseProfile,
} from "./keycodes.js";

// Device state is kept apart from the key-map draft, so background keepalive refreshes never overwrite unapplied edits.
const state = {
  page: "keymap",
  device: null,
  baseline: [],
  draft: new Map(),
  selected: 0,
  category: "basic",
  search: "",
  busy: false,
  error: "",
  errorSource: null,
  generation: 0,
  needsRefresh: false,
  profiles: readProfiles(),
  testing: false,
  pressed: new Set(),
  events: [],
};
const icons = {
  settings:
    '<path d="m9 3 1-2h4l1 2 2 1 2-1 2 4-2 2v3l2 2-2 4-2-1-2 1-1 3h-4l-1-3-2-1-2 1-2-4 2-2V9L3 7l2-4 2 1Z"/><circle cx="12" cy="11" r="3"/>',
  keys: '<rect x="3" y="5" width="18" height="14" rx="3"/><path d="M7 9h.01M11 9h.01M15 9h.01M7 13h.01M11 13h.01M15 13h.01M7 16h10"/>',
  test: '<path d="M3 12h4l3-7 4 14 3-7h4"/>',
  profiles:
    '<path d="M3 7a2 2 0 0 1 2-2h5l2 2h7a2 2 0 0 1 2 2v10H3Z"/><path d="M8 12h8M8 15h5"/>',
  device:
    '<rect x="7" y="2" width="10" height="20" rx="4"/><circle cx="12" cy="7" r="2"/><path d="M10 12h4M10 16h4"/>',
  arrow: '<path d="M5 12h14m-5-5 5 5-5 5"/>',
  refresh:
    '<path d="M20 7v5h-5M4 17v-5h5"/><path d="M6 7a7 7 0 0 1 12-1l2 3M4 15l2 3a7 7 0 0 0 12-1"/>',
  download: '<path d="M12 3v12m-4-4 4 4 4-4M4 16v5h16v-5"/>',
  upload: '<path d="M12 16V4m-4 4 4-4 4 4M4 16v5h16v-5"/>',
  search: '<circle cx="10.5" cy="10.5" r="6.5"/><path d="m16 16 4 4"/>',
  check: '<path d="m5 12 4 4L19 6"/>',
  plug: '<path d="M9 3v5m6-5v5M7 8h10v4a5 5 0 0 1-10 0Zm5 9v4"/>',
  info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v6m0-10h.01"/>',
};
const icon = (name) =>
  `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${icons[name] || icons.info}</svg>`;
const escapeHTML = (text) =>
  String(text ?? "").replace(
    /[&<>"']/g,
    (c) =>
      ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[
        c
      ],
  );
// The device value 0x01 stays the same; it only means Fn once the host-side bridge is enabled.
const labelFor = code => code === 1 && !state.device?.fnBridge?.enabled ? "0x01 · Fn disabled" : keyLabelFor(code);
const connected = () => !!state.device?.connected;
const usable = () =>
  connected() && state.device?.online === true && state.baseline.length === 6;
const current = (index) =>
  state.draft.has(index)
    ? state.draft.get(index)
    : state.baseline.find((k) => k.index === index)?.code;
const disabled = (value) => (value ? " disabled" : "");
const timeLabel = (stamp) => {
  if (!stamp) return "Not received yet";
  const date = new Date(
    typeof stamp === "number" && stamp < 1e12 ? stamp * 1000 : stamp,
  );
  return Number.isNaN(+date)
    ? "Unknown"
    : date.toLocaleTimeString("zh-CN", { hour12: false });
};

function readProfiles() {
  try {
    const parsed = JSON.parse(
      localStorage.getItem("molanzi.profiles.v1") || "[]",
    );
    return Array.isArray(parsed)
      ? parsed
          .filter((p) => {
            try {
              parseProfile(p);
              return typeof p.name === "string";
            } catch {
              return false;
            }
          })
          .slice(0, 30)
      : [];
  } catch {
    return [];
  }
}
function persistProfiles() {
  try {
    localStorage.setItem("molanzi.profiles.v1", JSON.stringify(state.profiles));
    return true;
  } catch {
    toast("Browser storage is unavailable; export a JSON backup.", true);
    return false;
  }
}
function toast(message, error = false) {
  const el = document.querySelector("#toast");
  el.textContent = message;
  el.className = `visible ${error ? "error" : ""}`;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => (el.className = ""), 4500);
}
async function confirmAction(title, message) {
  const dialog = document.querySelector("#confirm-dialog");
  document.querySelector("#dialog-title").textContent = title;
  document.querySelector("#dialog-message").textContent = message;
  dialog.returnValue = "cancel";
  dialog.showModal();
  return new Promise((resolve) =>
    dialog.addEventListener(
      "close",
      () => resolve(dialog.returnValue === "confirm"),
      { once: true },
    ),
  );
}
async function api(path, payload) {
  const response = await fetch(
    `/api/${path}`,
    payload === undefined
      ? {}
      : {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(payload),
        },
  );
  const result = await response.json();
  if (!response.ok) {
    if (result.state) state.device = result.state;
    const error = new Error(result.error || "The operation failed. Please try again.");
    error.state = result.state;
    throw error;
  }
  return result;
}
async function operate(task, errorSource = "operation") {
  if (state.busy) return;
  state.busy = true;
  state.generation += 1;
  state.error = "";
  state.errorSource = null;
  render();
  try {
    await task();
  } catch (error) {
    state.error = error.message;
    state.errorSource = errorSource;
    toast(error.message, true);
  } finally {
    state.busy = false;
    render();
  }
}
function acceptDevice(device, preserveDraft = false) {
  state.device = device;
  state.baseline = structuredClone(device.keys || []);
  if (preserveDraft) {
    for (const [index, code] of state.draft) {
      if (state.baseline.find((k) => k.index === index)?.code === code)
        state.draft.delete(index);
    }
  } else state.draft.clear();
  state.needsRefresh = false;
}
function assign(index, code) {
  if (!usable() || state.busy || !validCode(code)) return;
  if (state.baseline.find((k) => k.index === index)?.code === code)
    state.draft.delete(index);
  else state.draft.set(index, code);
  render();
}
function profileData(name = "Vibe Key profile") {
  const keys = CONTROLS.map((_, index) => ({ index, code: current(index) }));
  const profile = { version: 1, device: "AU05", name, keys };
  parseProfile(profile);
  return profile;
}
function loadProfile(profile) {
  if (!usable()) {
    toast("Connect the device before loading a profile.", true);
    return;
  }
  const codes = parseProfile(profile);
  codes.forEach((code, index) => {
    if (state.baseline.find((k) => k.index === index)?.code === code)
      state.draft.delete(index);
    else state.draft.set(index, code);
  });
  state.page = "keymap";
  render();
  toast("Draft loaded. Nothing is written until you click \"Apply to device\".");
}

function render() {
  const device = state.device;
  const online = device?.online;
  const status = connected()
    ? online === false
      ? "Device offline"
      : online !== true
        ? "Status pending"
        : device?.demo
          ? "Demo device"
          : "Device connected"
    : "No device connected";
  const pages = {
    keymap: "Key mapping",
    tester: "Key tester",
    profiles: "Profiles",
    device: "Device & connection",
  };
  document.querySelector("#app").innerHTML = `
    <header class="app-bar">
      <a class="brand" href="#" data-action="home" aria-label="Molanzi home">MOLANZI</a>
      <nav class="main-nav" aria-label="Main navigation">${[
        ["keymap", "keys", "Key mapping"],
        ["tester", "test", "Key tester"],
        ["profiles", "profiles", "Profiles"],
        ["device", "settings", "Device & connection"],
      ]
        .map(
          ([id, i, label]) =>
            `<button class="nav-item ${state.page === id ? "active" : ""}" data-page="${id}" aria-label="${label}" title="${label}"${state.page === id ? ' aria-current="page"' : ""}>${icon(i)}<span class="nav-tooltip">${label}</span></button>`,
        )
        .join("")}</nav>
      <div class="header-status">${device?.demo ? '<span class="demo-badge">Demo mode</span>' : ""}<button class="connection-chip" data-page="device"><span class="status-dot ${connected() && online === true ? "on" : ""}"></span>${status}</button></div>
    </header>
    <main id="main-content" class="page-${state.page}">
      ${state.page !== "keymap" ? `<div class="page-heading"><h1>${pages[state.page]}</h1>${connected() ? `<button class="button secondary" data-action="refresh"${disabled(state.busy)}>${icon("refresh")}Reload</button>` : `<button class="button primary" data-action="connect"${disabled(state.busy)}>${icon("plug")}Connect device</button>`}</div>` : ""}
      ${state.error || device?.error ? `<div class="alert" role="alert">${icon("info")}<span>${escapeHTML(state.error || device.error)}</span></div>` : ""}
      ${state.page === "keymap" ? keymapPage() : state.page === "profiles" ? profilesPage() : state.page === "device" ? devicePage() : testerPage()}
    </main>`;
  bindEvents();
}
function hardwareKey(index, type) {
  const symbols = {
    mic: '<rect x="10" y="5" width="8" height="14" rx="4"/><path d="M6 14v2a8 8 0 0 0 16 0v-2M14 24v4"/>',
    yes: '<path d="M5 15a10 10 0 0 1 18-7M23 15a10 10 0 0 1-18 7M4 20l1 4 4-1M24 10l-1-4-4 1M9 15l4 4 7-8"/>',
    no: '<path d="M5 15a10 10 0 0 1 18-7M23 15a10 10 0 0 1-18 7M4 20l1 4 4-1M24 10l-1-4-4 1M10 10l9 10M19 10l-9 10"/>',
  };
  return `<button class="hardware-key key-${index} ${state.selected === index ? "selected" : ""}" data-control="${index}" aria-label="Select ${CONTROLS[index]}" aria-pressed="${state.selected === index}"><span class="key-well"><svg viewBox="0 0 28 32" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${symbols[type]}</svg></span>${state.draft.has(index) ? '<i class="change-dot"></i>' : ""}</button>`;
}
function keymapPage() {
  const code = current(state.selected);
  const codeLabel = (i) =>
    escapeHTML(usable() ? labelFor(current(i)) : "Not connected");
  return `<section class="device-panel" aria-label="Device key map preview">
    <div class="device-heading"><div><h1>Ulanzi Vibe Key</h1><span>AU05</span></div><div class="device-tools">${connected() ? `<button class="button text-button" data-action="refresh"${disabled(state.busy)} title="Reload">${icon("refresh")}<span>Reload</span></button>` : `<button class="button primary" data-action="connect"${disabled(state.busy)}>${icon("plug")}${state.busy ? "Connecting…" : "Connect Vibe Key"}</button>`}</div></div>
    <div class="device-stage"><div class="device-canvas">
      <div class="hardware" aria-label="Silver Vibe Key: top grille, round knob, three white keys">
        <div class="hardware-logo">Ulanzi</div><div class="speaker-grille" aria-hidden="true">${Array.from({ length: 6 }, () => "<i></i>").join("")}</div>
        <button class="knob ${state.selected === 3 ? "selected" : ""}" data-control="3" aria-label="Select knob press" aria-pressed="${state.selected === 3}"><span class="knob-face"><i></i><i></i><i></i><i></i></span>${state.draft.has(3) ? '<i class="change-dot"></i>' : ""}</button>
        <div class="hardware-keys">${hardwareKey(0, "mic")}${hardwareKey(1, "yes")}${hardwareKey(2, "no")}</div>
      </div>
      <div class="knob-callout ${state.selected === 3 ? "active" : ""}"><small>Knob press</small><strong>${codeLabel(3)}</strong><span class="connector"></span></div>
      <div class="rotation-controls">${[
        [5, "↶", "Twist left"],
        [4, "↷", "Twist right"],
      ]
        .map(
          ([i, symbol, label]) =>
            `<button data-control="${i}" class="rotation-key ${state.selected === i ? "selected" : ""}" aria-label="Select knob ${label.toLowerCase()}" aria-pressed="${state.selected === i}"><span class="rotation-symbol">${symbol}</span><span><small>${label}</small><strong>${codeLabel(i)}</strong></span>${state.draft.has(i) ? '<i class="change-dot"></i>' : ""}</button>`,
        )
        .join("")}</div>
      <div class="key-callouts">${[0, 1, 2].map((i) => `<div class="key-callout ${state.selected === i ? "active" : ""}"><span class="connector"></span><small>Key ${i + 1}</small><strong>${codeLabel(i)}</strong>${state.draft.has(i) ? '<span class="draft-label">Modified</span>' : ""}</div>`).join("")}</div>
      <span class="canvas-hint">${usable() ? "Click a key or the knob on the device, then pick a key code below" : "Connect the device to read and configure its six actions"}</span>
    </div></div>
    <div class="selection-bar"><span>Selected</span><strong>${CONTROLS[state.selected]}</strong><span class="selection-arrow">→</span><div class="mapping-preview"><span>${usable() ? escapeHTML(labelFor(code)) : "—"}</span><small>${usable() ? hex(code) : ""}</small></div>${state.draft.has(state.selected) ? `<div class="previous-mapping">Was <span>${escapeHTML(labelFor(state.baseline.find((k) => k.index === state.selected)?.code))}</span> → <span>${escapeHTML(labelFor(code))}</span></div>` : ""}<span class="device-storage-note">${icon("device")}${state.device?.demo ? "Simulated mapping, no hardware writes" : "Mapping is stored on the device"}</span></div>
  </section>
  <section class="key-library" aria-labelledby="key-library-title"><div class="library-sidebar"><h2 id="key-library-title">Key codes</h2><div class="library-tabs" role="tablist" aria-label="Key code categories" aria-orientation="vertical">${CATEGORIES.map(([id, label]) => `<button role="tab" aria-selected="${id === state.category}" data-category="${id}" class="${id === state.category ? "active" : ""}">${label}</button>`).join("")}</div></div><div class="library-content"><div class="library-header"><span>Pick a key to assign to <strong>${CONTROLS[state.selected]}</strong></span><label class="search-box">${icon("search")}<input id="key-search" placeholder="Search keys / key codes" aria-label="Search keys or key codes" value="${escapeHTML(state.search)}"><kbd>/</kbd></label></div><div id="key-grid" class="key-grid" role="tabpanel" aria-label="Available key codes">${keyGrid()}</div><div class="library-note">${icon("info")}<span>${state.category === "modifier" ? "Modifiers are sent as single keys; key combinations are not verified yet." : "Standard keyboard key codes are supported. Key combinations, media keys and macros will follow once the protocol is verified."}</span></div></div></section>
  ${current(state.selected) === 1 || state.category === "modifier" ? fnPanel(true) : ""}<div class="apply-bar"><div><span class="status-dot ${usable() ? "on" : ""}"></span><span><strong>${state.needsRefresh ? "Reload the device state" : state.draft.size ? `${state.draft.size} mapping${state.draft.size === 1 ? "" : "s"} pending` : usable() ? "All changes synced" : "Waiting for the device"}</strong><small>${state.needsRefresh ? "The write was not fully confirmed; the draft is kept" : state.draft.size ? "Applying writes to the device and reads back to verify" : ""}</small></span></div><div><button class="button text-button" data-action="discard"${disabled(!state.draft.size || state.busy)}>Discard changes</button><button class="button primary" data-action="apply"${disabled(!state.draft.size || !usable() || state.busy || state.needsRefresh)}>${state.busy ? "Working…" : "Apply to device"}${icon("arrow")}</button></div></div>`;
}
function keyGrid() {
  const search = state.search.trim().toLowerCase();
  const keys = KEYCODES.filter((k) =>
    search
      ? `${k.label} ${k.aliases} ${hex(k.code)} ${k.code}`
          .toLowerCase()
          .includes(search)
      : k.category === state.category,
  );
  return keys.length
    ? keys
        .map(
          (k) =>
            `<button class="keycap ${usable() && current(state.selected) === k.code ? "assigned" : ""}" data-code="${k.code}" title="${escapeHTML(k.label)} · ${hex(k.code)}" aria-label="Assign ${escapeHTML(k.label)}" aria-pressed="${usable() && current(state.selected) === k.code}"${disabled(!usable() || state.busy)}><span>${escapeHTML(k.label)}</span><small>${hex(k.code)}</small></button>`,
        )
        .join("")
    : '<div class="empty-search">No matching keys. Try F13, Enter or 0x68.</div>';
}
function profilesPage() {
  return `<section class="surface profile-intro"><div class="profile-art">${icon("profiles")}</div><div><span class="panel-eyebrow">LOCAL PROFILES</span><h2>Switch workflows in one click.</h2><p>Profiles are stored in this browser and can be exported as JSON.<br>Loading a profile only updates the draft; you decide when to apply it to the device.</p></div></section>
  <section class="surface"><div class="section-heading"><h2>Save current mapping</h2><span class="subtle-tag">Local only</span></div><form id="save-profile-form" class="profile-form"><label for="profile-name">Profile name</label><div><input id="profile-name" maxlength="60" placeholder="e.g. Daily work, Editing, Presenting" required><button class="button primary"${disabled(!usable() || state.busy)}>Save profile</button></div></form><div class="profile-toolbar"><button class="button secondary" data-action="export"${disabled(!usable() || state.busy)}>${icon("download")}Export current mapping</button><button class="button secondary" data-action="import"${disabled(!usable() || state.busy)}>${icon("upload")}Import JSON</button><button class="button text-button" data-action="defaults"${disabled(!usable() || state.busy)}>Load factory mapping</button></div></section>
  <section class="surface"><div class="section-heading"><h2>My profiles</h2><span class="muted">${state.profiles.length} profile${state.profiles.length === 1 ? "" : "s"}</span></div>${state.profiles.length ? `<div class="profile-list">${state.profiles.map((p, i) => `<article class="profile-card"><div class="profile-card-icon">${icon("keys")}</div><div><h3>${escapeHTML(p.name)}</h3><p>${p.keys.map((k) => escapeHTML(labelFor(k.code))).join(" · ")}</p></div><button class="button secondary" data-load-profile="${i}"${disabled(!usable() || state.busy)}>Load</button><button class="button text-button" data-delete-profile="${i}"${disabled(state.busy)} aria-label="Delete ${escapeHTML(p.name)}">Delete</button></article>`).join("")}</div>` : '<div class="empty-state"><span>No saved profiles yet</span><p>Connect the device and name your first mapping.</p></div>'}</section>`;
}
function fnPanel(compact = false) {
  const fn = state.device?.fnBridge;
  const permissions = value => state.device?.demo ? "Not checked in demo" : value === true ? "Granted" : value === false ? "Not granted" : "Pending";
  return `<section class="fn-panel ${compact ? "compact" : "surface"}" aria-label="Mac Fn bridge settings">
    <div class="fn-heading"><div><h${compact ? "3" : "2"}>Mac Fn bridge</h${compact ? "3" : "2"}><span class="fn-status">${fn?.active ? "Listening" : fn?.enabled ? state.device?.demo ? "Demo switch on" : "Waiting until ready" : "Off"}</span></div>
    <button class="button ${fn?.enabled ? "secondary" : "primary"}" role="switch" aria-label="Mac Fn bridge" aria-checked="${!!fn?.enabled}" data-action="toggle-fn"${disabled(state.busy || !state.device)}> ${fn?.enabled ? "Turn off bridge" : "Turn on bridge"}</button></div>
    <p>Turns the device's <code>0x01</code> press and release into Mac Fn. The local service must keep running; every control using this key code shares the bridge.</p>
    ${fn?.enabled ? `<div class="fn-permissions"><span>Input Monitoring: ${permissions(fn.inputPermission)}</span><span>Accessibility: ${permissions(fn.accessibilityPermission)}</span><span>${fn.pressed ? "Fn held" : "Fn released"}</span>${!state.device?.demo && (fn.inputPermission !== true || fn.accessibilityPermission !== true) ? `<button class="button text-button" data-action="fn-permissions"${disabled(state.busy)}>Request system permissions</button>` : ""}</div>` : ""}
    ${fn?.error || fn?.settingsError ? `<p class="fn-error" role="status">${escapeHTML(fn.error || fn.settingsError)}</p>` : ""}
    ${!compact ? '<p class="fn-help">Turn on the bridge, then pick Mac Fn under Modifiers in Key mapping and apply. The top key uses 0x01 from the factory, so it needs no remapping once the bridge is on. What the Globe key does is set in macOS settings; the browser key tester cannot show whether it worked.</p>' : ""}
  </section>`;
}
function devicePage() {
  const d = state.device;
  const heartbeat = d?.heartbeat;
  return `<div class="device-info-grid"><section class="surface"><div class="section-heading"><h2>Vibe Key <span class="muted">AU05</span></h2><span class="subtle-tag">${d?.demo ? "Simulated device" : "USB receiver"}</span></div><div class="device-identity">${icon("device")}<div><h3>Your creative companion</h3><p>3 keys · 1 knob · 6 actions</p></div></div><dl class="info-list"><div><dt>Receiver</dt><dd>${connected() ? "Connected" : "Not connected"}</dd></div><div><dt>Device status</dt><dd>${d?.online === true ? "Online" : d?.online === false ? "Offline / asleep" : "Not confirmed yet"}</dd></div><div><dt>Firmware</dt><dd>${escapeHTML(d?.device?.firmware || "Not read yet")}</dd></div><div><dt>Battery</dt><dd>${d?.device?.battery == null ? "Not read yet" : `${escapeHTML(d.device.battery)}%`}</dd></div><div><dt>Connection</dt><dd>${d?.demo ? "Local simulation" : "Local USB · vendor channel"}</dd></div></dl><button class="button ${connected() ? "secondary" : "primary"}" data-action="${connected() ? "disconnect" : "connect"}"${disabled(state.busy)}>${icon("plug")}${connected() ? "Disconnect device" : "Connect Vibe Key"}</button></section>
  <section class="surface"><div class="section-heading"><h2>Background keepalive</h2><span class="subtle-tag ${heartbeat?.enabled ? "pink-text" : ""}">${heartbeat?.enabled ? "Running" : "Stopped"}</span></div><div class="heartbeat-visual"><svg viewBox="0 0 300 65" aria-hidden="true"><path d="M0 35H80L98 35 112 10 130 56 148 20 163 35H300"/></svg><span>1<span> per second</span></span></div><p class="body-copy">Once connected, it sends the same heartbeat as Studio every second. It keeps sending after the browser page closes, as long as the local service is running.</p><dl class="info-list"><div><dt>Last sent</dt><dd>${timeLabel(heartbeat?.lastSent)}</dd></div><div><dt>Device status check</dt><dd>Separate query · every 2 seconds</dd></div></dl><div class="inline-note">${icon("info")}<p>A sent heartbeat does not mean the device is online. Device status is confirmed by a separate query; whether this prevents long sleeps still needs extended testing.</p></div></section></div>
  ${fnPanel()}<section class="surface"><div class="section-heading"><h2>Connection help</h2></div><div class="help-steps"><div><span>01</span><h3>Plug in the receiver</h3><p>Connect the AU05 USB receiver to this Mac.</p></div><div><span>02</span><h3>Turn on the Vibe Key</h3><p>If the device is off, hold the power button to turn it on, then click "Reload".</p></div><div><span>03</span><h3>Start mapping</h3><p>Pick a control, assign a key code, then apply the changes to the device.</p></div></div><p class="help-footnote">If you see "permission denied", check Input Monitoring under macOS Privacy &amp; Security; if you see "device busy", check for other capture or device tools. Molanzi shows the actual error.</p></section>
  <section class="surface roadmap"><span class="panel-eyebrow">BUILT TO GROW</span><h2>More than remapping.</h2><p>Molanzi is a lightweight device workspace. It currently supports key mapping and background keepalive; lighting, device settings and more workflows will follow as the protocol is verified.</p></section>`;
}
function testerPage() {
  return `<section class="surface tester"><div class="section-heading"><div><span class="panel-eyebrow">KEY TESTER</span><h2>See every input.</h2></div><span class="subtle-tag">Browser input test</span></div><p class="body-copy">Tests the keyboard events this page receives, from the Vibe Key and any other keyboard. It cannot tell input sources apart, and macOS may intercept some system shortcuts.</p><div class="test-stage ${state.testing ? "listening" : ""}" tabindex="0" id="test-stage" aria-label="Key test area"><span class="test-icon">${icon("test")}</span><strong>${state.testing ? "Waiting for a key…" : "Ready to try it?"}</strong><p>${state.testing ? "Keep this page focused · Esc ends the test" : "Once started, press the three keys in turn, then press and twist the knob."}</p><div id="pressed-keys" aria-live="polite"></div></div><div class="tester-actions"><button class="button primary" data-action="toggle-test">${state.testing ? "End test" : "Start test"}${icon("arrow")}</button><button class="button secondary" data-action="clear-test">Clear history</button><span class="muted">With the bridge off, macOS ignores 0x01; Mac Fn usually produces no keydown event in the page.</span></div><div class="test-history"><div class="section-heading"><h3>Recent input</h3><span class="muted">Up to 20 entries, this page only</span></div><div id="test-events">${eventsMarkup()}</div></div></section>`;
}
function eventsMarkup() {
  return state.events.length
    ? state.events
        .map(
          (e) =>
            `<div class="event-row"><span class="status-dot on"></span><strong>${escapeHTML(e.label)}</strong><code>${escapeHTML(e.code)}</code><span>${e.time}</span></div>`,
        )
        .join("")
    : '<p class="muted">No input received yet.</p>';
}
function bindEvents() {
  document.querySelectorAll("[data-page]").forEach(
    (el) =>
      (el.onclick = () => {
        state.page = el.dataset.page;
        stopTesting();
        render();
      }),
  );
  document.querySelectorAll("[data-control]").forEach(
    (el) =>
      (el.onclick = () => {
        state.selected = Number(el.dataset.control);
        render();
      }),
  );
  document.querySelectorAll("[data-category]").forEach((el) => {
    el.onclick = () => {
      state.category = el.dataset.category;
      state.search = "";
      render();
    };
    el.onkeydown = (event) => {
      if (
        ![
          "ArrowLeft",
          "ArrowRight",
          "ArrowUp",
          "ArrowDown",
          "Home",
          "End",
        ].includes(event.key)
      )
        return;
      event.preventDefault();
      const currentTab = CATEGORIES.findIndex(
        ([id]) => id === el.dataset.category,
      );
      const nextTab =
        event.key === "Home"
          ? 0
          : event.key === "End"
            ? CATEGORIES.length - 1
            : (currentTab +
                (["ArrowRight", "ArrowDown"].includes(event.key) ? 1 : -1) +
                CATEGORIES.length) %
              CATEGORIES.length;
      state.category = CATEGORIES[nextTab][0];
      state.search = "";
      render();
      document.querySelector(`[data-category="${state.category}"]`).focus();
    };
  });
  bindKeycaps();
  const search = document.querySelector("#key-search");
  if (search)
    search.oninput = () => {
      state.search = search.value;
      document.querySelector("#key-grid").innerHTML = keyGrid();
      bindKeycaps();
    };
  document.querySelectorAll("[data-action]").forEach(
    (el) =>
      (el.onclick = (event) => {
        event.preventDefault();
        actions[el.dataset.action]?.();
      }),
  );
  document.querySelectorAll("[data-load-profile]").forEach(
    (el) =>
      (el.onclick = async () => {
        if (
          state.draft.size &&
          !(await confirmAction(
            "Replace the current draft?",
            "You have unapplied changes; loading the profile replaces them.",
          ))
        )
          return;
        loadProfile(state.profiles[Number(el.dataset.loadProfile)]);
      }),
  );
  document.querySelectorAll("[data-delete-profile]").forEach(
    (el) =>
      (el.onclick = async () => {
        const i = Number(el.dataset.deleteProfile);
        if (
          !(await confirmAction(
            "Delete this local profile?",
            `"${state.profiles[i].name}" will be removed from this browser. The device mapping is not affected.`,
          ))
        )
          return;
        state.profiles.splice(i, 1);
        persistProfiles();
        render();
      }),
  );
  const save = document.querySelector("#save-profile-form");
  if (save)
    save.onsubmit = (event) => {
      event.preventDefault();
      if (!usable() || state.busy) return;
      const name = document.querySelector("#profile-name").value.trim();
      if (!name) return;
      try {
        if (state.profiles.length >= 30)
          throw new Error("You can save up to 30 profiles. Delete one you no longer need first.");
        state.profiles.push(profileData(name));
        if (persistProfiles()) toast("Profile saved to this browser.");
        render();
      } catch (error) {
        toast(error.message, true);
      }
    };
}
function bindKeycaps() {
  document
    .querySelectorAll("[data-code]")
    .forEach(
      (el) =>
        (el.onclick = () => assign(state.selected, Number(el.dataset.code))),
    );
}
function stopTesting() {
  state.testing = false;
  state.pressed.clear();
}
const actions = {
  home: () => {
    state.page = "keymap";
    stopTesting();
    render();
  },
  connect: () =>
    operate(async () => {
      acceptDevice(await api("connect", {}), true);
      if (!usable())
        throw new Error(
          state.device.error || "The device is not ready yet; see Device & connection.",
        );
      toast(
        state.device.demo
          ? "Demo device connected; no real hardware is accessed."
          : "Device connected; all six control mappings read.",
      );
    }, "connection"),
  refresh: async () => {
    if (
      state.draft.size &&
      !(await confirmAction(
        "Reload the device?",
        "This discards the unapplied draft and reads the actual mapping from the device.",
      ))
    )
      return;
    return operate(async () => {
      acceptDevice(await api("refresh", {}));
      toast("Device mapping reloaded.");
    }, "connection");
  },
  disconnect: async () => {
    if (
      state.draft.size &&
      !(await confirmAction(
        "Disconnect the device?",
        "The unapplied draft will be discarded and background keepalive will stop.",
      ))
    )
      return;
    return operate(async () => {
      acceptDevice(await api("disconnect", {}));
      toast("Device disconnected; background keepalive stopped.");
    });
  },
  discard: () => {
    state.draft.clear();
    render();
  },
  apply: () =>
    operate(async () => {
      if (!usable() || !state.draft.size || state.needsRefresh) return;
      const changes = [...state.draft].map(([index, code]) => ({
        index,
        code,
      }));
      const expected = state.baseline
        .filter((k) => state.draft.has(k.index))
        .map(({ index, entries }) => ({ index, entries }));
      try {
        acceptDevice(await api("apply", { changes, expected }));
        toast(
          state.device.demo
            ? "Demo mapping updated."
            : "Written to the device and verified by reading back each control.",
        );
      } catch (error) {
        if (error.state?.online === true && error.state?.keys?.length === 6) {
          acceptDevice(error.state, true);
          error.message += ` The actual mapping was read back; ${state.draft.size} remaining change${state.draft.size === 1 ? " is" : "s are"} kept in the draft.`;
        } else state.needsRefresh = true;
        throw error;
      }
    }),
  defaults: async () => {
    if (
      state.draft.size &&
      !(await confirmAction(
        "Replace the current draft?",
        "The current draft will be replaced by the factory mapping. Nothing is written to the device yet.",
      ))
    )
      return;
    loadProfile({
      version: 1,
      device: "AU05",
      keys: DEFAULT_CODES.map((code, index) => ({ index, code })),
    });
  },
  export: () => {
    try {
      const blob = new Blob([JSON.stringify(profileData(), null, 2) + "\n"], {
        type: "application/json",
      });
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement("a");
      anchor.href = url;
      anchor.download = "molanzi-au05.json";
      anchor.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
      toast("Current mapping exported (including the unapplied draft).");
    } catch (error) {
      toast(error.message, true);
    }
  },
  import: () => {
    if (usable() && !state.busy) document.querySelector("#import-file").click();
  },
  "toggle-fn": () => operate(async () => {
    state.device = await api("fn", {enabled: !state.device?.fnBridge?.enabled});
    const fn = state.device.fnBridge;
    toast(fn.enabled ? fn.active ? "Mac Fn bridge on." : "Fn switch saved; check the device status and permission prompts." : "Mac Fn bridge off; the device mapping is unchanged.");
  }),
  "fn-permissions": () => operate(async () => {
    state.device = await api("fn/permissions", {});
    toast("In System Settings, grant access to the terminal running Molanzi; restart the terminal and service if needed.");
  }),
  "toggle-test": () => {
    state.testing = !state.testing;
    state.pressed.clear();
    render();
    if (state.testing) document.querySelector("#test-stage").focus();
  },
  "clear-test": () => {
    state.events = [];
    state.pressed.clear();
    render();
    if (state.testing) document.querySelector("#test-stage").focus();
  },
};
document.querySelector("#import-file").onchange = async (event) => {
  const file = event.target.files[0];
  event.target.value = "";
  if (!file) return;
  try {
    if (file.size > 32 * 1024) throw new Error("The profile file is too large; it must be under 32 KB.");
    const profile = JSON.parse(await file.text());
    parseProfile(profile);
    if (
      state.draft.size &&
      !(await confirmAction(
        "Replace the current draft?",
        "Importing the file replaces unapplied changes. Nothing is written to the device yet.",
      ))
    )
      return;
    loadProfile(profile);
  } catch (error) {
    toast(`Import failed: ${error.message}`, true);
  }
};
window.addEventListener("beforeunload", (event) => {
  if (state.draft.size) {
    event.preventDefault();
    event.returnValue = "";
  }
});
window.addEventListener("blur", () => {
  state.pressed.clear();
  const el = document.querySelector("#pressed-keys");
  if (el) el.textContent = "";
});
window.addEventListener("keydown", (event) => {
  if (!state.testing) {
    if (
      event.key === "/" &&
      state.page === "keymap" &&
      !["INPUT", "TEXTAREA"].includes(document.activeElement.tagName) &&
      !document.querySelector("dialog[open]")
    ) {
      event.preventDefault();
      document.querySelector("#key-search")?.focus();
    }
    return;
  }
  if (event.key === "Escape") {
    stopTesting();
    render();
    return;
  }
  // Keep Tab for keyboard navigation; other keys are captured only while the test area has focus.
  if (document.activeElement?.id !== "test-stage" || event.key === "Tab")
    return;
  event.preventDefault();
  if (event.repeat) return;
  const modifiers = [
    event.ctrlKey && "Ctrl",
    event.altKey && "Option",
    event.shiftKey && "Shift",
    event.metaKey && "Command",
  ].filter(Boolean);
  const label = [...modifiers, event.key === " " ? "Space" : event.key].join(
    " + ",
  );
  state.pressed.add(event.code);
  state.events.unshift({
    label,
    code: event.code,
    time: new Date().toLocaleTimeString("zh-CN", { hour12: false }),
  });
  state.events = state.events.slice(0, 20);
  document.querySelector("#pressed-keys").textContent = label;
  document.querySelector("#test-events").innerHTML = eventsMarkup();
});
window.addEventListener("keyup", (event) => {
  state.pressed.delete(event.code);
  if (!state.pressed.size) {
    const el = document.querySelector("#pressed-keys");
    if (el) el.textContent = "";
  }
});

render();
const initialGeneration = state.generation;
try {
  const initialState = await api("state");
  if (!state.busy && state.generation === initialGeneration) {
    acceptDevice(initialState);
    render();
  }
} catch {
  if (!state.busy && state.generation === initialGeneration) {
    state.error = "Cannot reach the local service. Run python3 molanzi.py, then reopen this page.";
    state.errorSource = "network";
    render();
  }
}
setInterval(async () => {
  if (state.busy || document.hidden) return;
  const generation = state.generation;
  try {
    const device = await api("state");
    if (state.busy || state.generation !== generation) return;
    const clearConnectionError =
      state.errorSource === "network" ||
      (state.errorSource === "connection" && device.online === true);
    if (clearConnectionError) {
      state.error = "";
      state.errorSource = null;
    }
    const statusChanged =
      device.connected !== state.device?.connected ||
      device.online !== state.device?.online ||
      device.error !== state.device?.error ||
      JSON.stringify(device.fnBridge) !== JSON.stringify(state.device?.fnBridge);
    state.device = device;
    const keysChanged =
      !state.draft.size &&
      device.online === true &&
      JSON.stringify(state.baseline) !== JSON.stringify(device.keys);
    if (keysChanged) state.baseline = structuredClone(device.keys || []);
    // Re-render only when the mapping changes, and restore search focus and caret, so background polling never interrupts editing.
    if (
      (state.page === "device" ||
        statusChanged ||
        keysChanged ||
        clearConnectionError) &&
      !document.querySelector("dialog[open]")
    ) {
      const input =
        document.activeElement?.id === "key-search"
          ? document.activeElement
          : null;
      const selection = input
        ? [input.selectionStart, input.selectionEnd]
        : null;
      render();
      if (selection && state.page === "keymap") {
        const search = document.querySelector("#key-search");
        search.focus();
        search.setSelectionRange(...selection);
      }
    }
  } catch {
    if (state.busy || state.generation !== generation) return;
    const changed = state.device?.connected || !state.error;
    if (state.device)
      state.device = { ...state.device, connected: false, online: null };
    state.error = "Lost connection to the local service. Check the terminal running Molanzi.";
    state.errorSource = "network";
    if (changed && !document.querySelector("dialog[open]")) render();
  }
}, 3000);
