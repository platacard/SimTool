// The Device tab: how this viewer is sent the screen (Stream), then the
// simulator's settings and debug switches as the device reports them — appearance, text size, accessibility, orientation, the render
// server's debug colours, slow animations, Face ID or Touch ID, the status
// bar, the location — with the controls that change them, the actions
// Simulator.app kept in its menus (a memory warning, a push), the camera and
// the network conditions SimTool gives the apps it launches, and the app under test: its card, its
// permissions, the keychain. A change goes to POST /api/v1/device (a turn to
// /api/v1/input, the camera to /api/v1/camera) and lands in Activity like any
// other action; the tab reads the device again after it, while it is open,
// and when Activity says something else changed a setting.

const deviceSettings = { data: null, error: "", loaded: false, loading: null };
// Activity kinds that change what this tab shows.
const DEVICE_SETTING_KINDS = new Set(["appearance", "text-size", "contrast", "debug", "biometrics", "status-bar", "location", "accessibility", "rotate", "permission", "install", "keychain", "camera", "network-condition"]);
// The camera: its source, the apps that have it, the Mac's cameras.
const camera = { data: null, error: "" };
// The network the apps SimTool launches are held to, and the apps that have it.
const networkCondition = { data: null, error: "", choosingCustom: false };   // choosingCustom: Custom… picked, its numbers not applied yet
// Network Link Conditioner's profiles, as the server names them.
const NETWORK_PROFILES = [["off", "Off — the network as it is"], ["3g", "3G"], ["dsl", "DSL"], ["edge", "Edge"], ["lte", "LTE"], ["very-bad", "Very Bad Network"], ["wifi", "Wi-Fi"], ["loss-100", "100% Loss"], ["custom", "Custom…"]];
const AX_SWITCHES = [
  ["reduce-motion", "reduceMotion", "Reduce Motion", "Apps replace zooms and slides with fades"],
  ["reduce-transparency", "reduceTransparency", "Reduce Transparency", "Blurs and translucent materials turn opaque"],
  ["button-shapes", "buttonShapes", "Button Shapes", "Text buttons are underlined"],
  ["voiceover", "voiceOver", "VoiceOver", "The screen reader: a tap selects, a double-tap activates — the first time, iOS shows its gestures sheet"]
];
const COLOR_FILTERS = [["none", "None"], ["grayscale", "Grayscale"], ["protanopia", "Red/Green — protanopia"], ["deuteranopia", "Green/Red — deuteranopia"], ["tritanopia", "Blue/Yellow — tritanopia"]];
const ORIENTATIONS = [["portrait", "Portrait"], ["landscape-left", "Landscape left"], ["landscape-right", "Landscape right"], ["upside-down", "Upside down"]];
const PERMISSIONS = [
  ["notifications", "Notifications"], ["location", "Location"], ["camera", "Camera"], ["microphone", "Microphone"], ["photos", "Photos"],
  ["photos-add", "Add to Photos"], ["contacts", "Contacts"], ["calendar", "Calendars"], ["reminders", "Reminders"], ["motion", "Motion & Fitness"],
  ["media-library", "Media & Apple Music"], ["siri", "Siri"], ["speech", "Speech Recognition"], ["faceid", "Face ID"],
  ["user-tracking", "Tracking (ATT)"], ["pasteboard", "Paste from Other Apps"]
];
const appCard = { data: null, error: "", shown: "" };
const APP_HELP =
  "<p>The app the server watches (<code>--app</code>): its version, process, and its bundle and data container — <b>Reveal</b> shows one in the Finder, <b>Copy</b> its path.</p>" +
  "<p>Drop an <b>.app</b> or an <b>.ipa</b> on the screen to install a build; images and videos dropped there go to Photos.</p>";
// The sections a person unfolded, by name; every section starts folded.
const deviceSections = stored("device.sections", {});
const DEBUG_OPTIONS = [
  ["slow-animations", "Slow Animations", "Every app's animations run ten times slower"],
  ["color-blended", "Color Blended Layers", "Green where layers are opaque, red where they blend"],
  ["color-copies", "Color Copied Images", "Cyan where Core Animation copies an image it cannot use as is"],
  ["color-misaligned", "Color Misaligned Images", "Magenta on images off the pixel grid, yellow on scaled ones"],
  ["color-offscreen", "Color Off-screen Rendered", "Yellow where a layer is rendered off-screen first"]
];
const TEXT_SIZES = [
  ["extra-small", "XS"], ["small", "S"], ["medium", "M"], ["large", "L — default"], ["extra-large", "XL"],
  ["extra-extra-large", "XXL"], ["extra-extra-extra-large", "XXXL"], ["accessibility-medium", "AX1"],
  ["accessibility-large", "AX2"], ["accessibility-extra-large", "AX3"], ["accessibility-extra-extra-large", "AX4"],
  ["accessibility-extra-extra-extra-large", "AX5"]
];

async function loadDeviceSettings() {
  // A physical device has its orientation here; the rest is a simulator's.
  if (deviceInfo.physical) {
    deviceSettings.loaded = true;
    deviceSettings.error = "";
    syncDeviceSettings();
    return;
  }
  loadAppCard();
  loadCamera();
  if (deviceSettings.loading) return deviceSettings.loading;
  deviceSettings.loading = (async () => {
    try {
      deviceSettings.data = await apiJSON("api/v1/device");
      deviceSettings.error = "";
    } catch (error) {
      deviceSettings.error = error.message || String(error);
    } finally {
      deviceSettings.loaded = true;
      deviceSettings.loading = null;
      syncDeviceSettings();
    }
  })();
  return deviceSettings.loading;
}

// Changes the device; a person's change during someone else's run asks first.
async function postDevice(payload, label) {
  if (!manualInputAllowed(() => postDevice(payload, label))) return false;
  try {
    await api("api/v1/device", { method: "POST", body: JSON.stringify(payload), headers: { "X-SimTool-Source": "viewer" } });
    toast(label);
    return true;
  } catch (error) {
    fail(label + " failed", error);
    return false;
  } finally {
    loadDeviceSettings();
  }
}

// What Activity brings: a setting changed by an agent, a test or another viewer.
function deviceActivitySeen(entries) {
  // The network chip shows on every tab; an app launched takes the conditions on (or not).
  const done = entries.filter((entry) => entry.status !== "running");
  if (done.some((entry) => entry.kind === "network-condition")) loadNetworkCondition();
  else if (done.some((entry) => entry.kind === "launch" || entry.kind === "terminate")) setTimeout(loadNetworkCondition, 2500);
  if (!activeTab("device")) return;
  if (done.some((entry) => DEVICE_SETTING_KINDS.has(entry.kind))) loadDeviceSettings();
  // An app that starts or ends takes the camera with it.
  else if (done.some((entry) => entry.kind === "launch" || entry.kind === "terminate")) loadCamera();
}

function setDebugOption(option, enabled) {
  const title = (DEBUG_OPTIONS.find(([name]) => name === option) || [option, option])[1];
  return postDevice({ action: "debug", option, enabled }, title + (enabled ? " on" : " off"));
}

function setAppearance(value) { return postDevice({ action: "appearance", value }, (value === "dark" ? "Dark" : "Light") + " appearance"); }
function setTextSize(value) { return postDevice({ action: "content-size", value }, value === "increment" ? "Larger text" : value === "decrement" ? "Smaller text" : "Text size " + textSizeName(value)); }
function setContrast(enabled) { return postDevice({ action: "increase-contrast", enabled }, "Increase Contrast " + (enabled ? "on" : "off")); }
function simulateMemoryWarning() { return postDevice({ action: "memory-warning" }, "Memory warning sent"); }
function biometrics(value) {
  const sensor = biometryName();
  const words = { enroll: sensor + " enrolled", unenroll: sensor + " unenrolled", match: "Matching " + biometryThing(), nomatch: "Non-matching " + biometryThing() };
  return postDevice({ action: "biometrics", value }, words[value]);
}
function statusBarPreset(value) {
  return value === "clear" ? postDevice({ action: "status-bar", value: "clear" }, "Status bar overrides cleared")
    : postDevice({ action: "status-bar", statusBar: { time: "9:41", dataNetwork: "wifi", wifiMode: "active", wifiBars: 3, batteryState: "charged", batteryLevel: 100 } }, "Status bar set to 9:41");
}
function clearLocation() { return postDevice({ action: "location", value: "clear" }, "Location cleared"); }

function setAccessibility(option, value, label) { return postDevice({ action: "accessibility", option, value }, label); }

function rotateDevice(name) {
  if (screenState.foldable) { toast("A foldable turns its picture as it folds — pick a pose instead", { error: true }); return; }
  const label = name === "left" || name === "right" ? "Rotate " + name : "Rotate to " + ((ORIENTATIONS.find(([value]) => value === name) || [name, name])[1]).toLowerCase();
  deviceAction(label, { action: "rotate", name }, label).then(() => loadDeviceSettings());
}

// A permission's choice as the select offers it: what the app reads.
function setPermission(permission, choice) {
  const app = deviceInfo.app;
  if (!app) { toast("No app attached — start the server with --app <bundle-id>", { error: true }); return; }
  const value = { granted: "grant", denied: "deny", always: "always", "not-determined": "reset" }[choice];
  const title = (PERMISSIONS.find(([name]) => name === permission) || [permission, permission])[1];
  const run = () => postDevice({ action: "permission", option: permission, value, bundleId: app }, title + ": " + choice.replace("-", " ")).then(() => loadAppCard());
  if (permission !== "notifications") { run(); return; }
  // SpringBoard reads notification permission only as it starts.
  confirmDestructive("Respring the simulator?", "SpringBoard reads notification permission only as it starts, so the simulator resprings — the screen goes dark for a few seconds and running apps end.", "Respring").then((yes) => { if (yes) run(); else syncAppCard(true); });
}

async function loadAppCard() {
  if (!deviceInfo.app) { appCard.data = null; appCard.error = ""; syncAppCard(); return; }
  try {
    appCard.data = await apiJSON("api/v1/app?bundleId=" + encodeURIComponent(deviceInfo.app));
    appCard.error = "";
  } catch (error) {
    appCard.error = error.message || String(error);
  }
  syncAppCard();
}

async function revealApp(what) {
  try {
    const result = await apiJSON("api/v1/app/reveal", { method: "POST", body: JSON.stringify({ bundleId: deviceInfo.app, what }) });
    toast("Shown in the Finder: " + result.stdout.split("/").slice(-2).join("/"));
  } catch (error) {
    fail("Reveal in Finder failed", error);
  }
}

function resetKeychain() {
  confirmDestructive("Reset the keychain?", "Every password, key and certificate on this simulator is deleted, for every app.", "Reset").then((yes) => {
    if (yes) postDevice({ action: "keychain", value: "reset" }, "Keychain reset");
  });
}

async function loadCamera() {
  try {
    camera.data = await apiJSON("api/v1/camera");
    camera.error = "";
  } catch (error) {
    camera.error = error.message || String(error);
  }
  syncCamera();
}

// Sets the camera's picture: a file, the Mac's camera, or nothing.
async function changeCamera(label, path, options) {
  if (!manualInputAllowed(() => changeCamera(label, path, options))) return;
  try {
    const headers = { "X-SimTool-Source": "viewer", ...(options.headers || {}) };
    camera.data = await apiJSON(path, { ...options, headers });
    camera.error = "";
    toast(label + (camera.data.source !== "none" && !camera.data.apps.length && deviceInfo.app ? " — relaunch " + deviceInfo.app + " to give it the camera" : ""));
  } catch (error) {
    fail(label + " failed", error);
  }
  syncCamera();
}

function setCameraFile(file) {
  if (!file) return;
  changeCamera("Camera: " + file.name, "api/v1/camera", { method: "POST", body: file, headers: { "Content-Type": file.type || "application/octet-stream", "X-SimTool-Filename": encodeURIComponent(file.name) } });
}

function useMacCamera(id) {
  toast("Starting the Mac's camera — macOS may ask to allow it");
  changeCamera("Camera: the Mac's camera", "api/v1/camera/webcam", { method: "POST", body: JSON.stringify(id ? { camera: id } : {}) });
}

function cameraOff() { changeCamera("Camera off", "api/v1/camera", { method: "DELETE" }); }

async function loadNetworkCondition() {
  try {
    networkCondition.data = await apiJSON("api/v1/network/condition");
    networkCondition.error = "";
  } catch (error) {
    networkCondition.error = error.message || String(error);
  }
  syncNetworkCondition();
}

// Sets the network the apps are held to (`body`), or turns it off (null);
// `relaunch` launches the app again when it does not have it yet.
async function changeNetworkCondition(body, label) {
  if (!manualInputAllowed(() => changeNetworkCondition(body, label))) return;
  try {
    const headers = { "X-SimTool-Source": "viewer" };
    networkCondition.data = await apiJSON("api/v1/network/condition", body ? { method: "POST", body: JSON.stringify(body), headers } : { method: "DELETE", headers });
    networkCondition.error = "";
    const data = networkCondition.data, app = deviceInfo.app;
    const missing = data.condition && app && !data.apps.some((client) => client.bundleId === app);
    toast(label + (missing ? " — relaunch " + app + " to hold it to it" : ""));
  } catch (error) {
    fail(label + " failed", error);
  }
  syncNetworkCondition();
}

function applyNetworkProfile(profile, relaunch) {
  if (profile !== "custom") networkCondition.choosingCustom = false;
  if (profile === "off") return changeNetworkCondition(null, "Network: as it is");
  if (profile === "custom") { networkCustom.hidden = false; return; }
  const name = (NETWORK_PROFILES.find(([value]) => value === profile) || [profile, profile])[1];
  return changeNetworkCondition(relaunch ? { profile, relaunch: true } : { profile }, "Network: " + name);
}

function applyCustomNetwork(relaunch) {
  const number = (input) => input.value.trim() === "" ? undefined : Number(input.value);
  const body = { profile: "custom", downKbps: number(networkDown), upKbps: number(networkUp), delayMs: number(networkDelay), loss: number(networkLoss) };
  if ([body.downKbps, body.upKbps, body.delayMs, body.loss].some((value) => value !== undefined && (!isFinite(value) || value < 0))) { toast("Numbers of zero or more", { error: true }); return; }
  if (relaunch) body.relaunch = true;
  changeNetworkCondition(body, "Network: custom");
}

function cameraSummary(data) {
  if (!data || data.source === "none") return "Off";
  if (data.source === "webcam") return "Shows the Mac's " + (data.name || "camera");
  return "Shows " + (data.name || "a file") + (data.source === "video" ? ", in a loop" : "");
}

function textSizeName(value) { const size = TEXT_SIZES.find(([name]) => name === value); return size ? size[1].split(" ")[0] : value; }
function biometryName() { const kind = deviceSettings.data && deviceSettings.data.biometrics && deviceSettings.data.biometrics.kind; return kind === "touch" ? "Touch ID" : "Face ID"; }
function biometryThing() { return biometryName() === "Touch ID" ? "finger" : "face"; }

// ---- The panel: built once, synced with each reading ----

function switchButton(label, description, onToggle) {
  const button = el("button", { class: "sw", type: "button", role: "switch", "aria-checked": "false", "aria-label": label, title: description || label });
  button.addEventListener("click", () => onToggle(button.getAttribute("aria-checked") !== "true"));
  return button;
}

function settingRow(name, control, note) {
  return el("div", { class: "dev-row" }, el("span", { class: "dev-name", text: name }), note || null, control);
}

function field(label, control) {
  return el("label", { class: "field" }, el("span", { text: label }), control);
}

function select(options, label) {
  const node = el("select", { class: "input", "aria-label": label });
  for (const [value, text] of options) node.append(el("option", { value, text }));
  return node;
}

// A section that folds; it starts folded and stays as a person leaves it.
// `title` is its heading's words, or the heading itself when they change.
function devSection(name, title, ...children) {
  const heading = typeof title === "string" ? el("h3", { text: title }) : title;
  return el("details", { class: "dev-sec", "data-sec": name, open: deviceSections[name] === true }, el("summary", {}, heading), ...children);
}

// A section's explanation behind a ? in its heading — the filters' help
// button and popover. A click on it shows or hides the popover and never
// folds or unfolds the section.
function helpButton(id, label, html) {
  const button = el("button", { class: "tb-btn dev-help", type: "button", id, "aria-label": label, "aria-expanded": "false", "aria-haspopup": "dialog", "data-tip": label, html: icon("help") });
  button.addEventListener("click", (event) => {
    event.preventDefault();
    event.stopPropagation();
    if (!$("popover").hidden && $("popover").dataset.anchor === id) closePopover();
    else openPopover(button, html);
  });
  return button;
}

function devSectionWithHelp(name, title, help, ...children) {
  const section = devSection(name, title, ...children);
  section.querySelector("summary").append(help);
  return section;
}

// Unfolds a section, for a command that leads into it.
function openDeviceSection(name) {
  const section = deviceBody.querySelector('details.dev-sec[data-sec="' + name + '"]');
  if (section) section.open = true;
  return section;
}

const devicePanel = $("panel-device");
const deviceRead = el("span", { class: "muted" });
const deviceRefresh = el("button", { class: "tb-btn", type: "button", "aria-label": "Read the settings from the device again", "data-tip": "Read the settings from the device again", html: icon("relaunch") });
deviceRefresh.addEventListener("click", () => loadDeviceSettings());
const deviceProblem = el("div", { class: "callout warn", hidden: true });
const devicePhysical = el("div", { class: "callout", hidden: true });
devicePhysical.innerHTML = "<span>A physical device, driven through AXe: typing, keys, the Home, Lock and Siri buttons, turning it, the accessibility tree and a screenshot when asked. Its screen is not shown here. Settings, the camera, network conditions, apps, logs, recordings and test runs are a simulator's.</span>";

const appearanceSeg = segmented("Appearance", [["light", "Light"], ["dark", "Dark"]], () => deviceSettings.data && deviceSettings.data.appearance, setAppearance);
const textSizeSelect = select(TEXT_SIZES, "Text size");
textSizeSelect.addEventListener("change", () => setTextSize(textSizeSelect.value));
const textSmaller = el("button", { class: "btn btn-sm", type: "button", "aria-label": "Smaller text", "data-tip": "Smaller text", text: "A−" });
const textLarger = el("button", { class: "btn btn-sm", type: "button", "aria-label": "Larger text", "data-tip": "Larger text", text: "A+" });
textSmaller.addEventListener("click", () => setTextSize("decrement"));
textLarger.addEventListener("click", () => setTextSize("increment"));
const contrastSwitch = switchButton("Increase Contrast", "Increase Contrast", setContrast);

const axSwitches = {};
for (const [option, key, title, description] of AX_SWITCHES) axSwitches[key] = switchButton(title, description, (on) => setAccessibility(option, on ? "on" : "off", title + (on ? " on" : " off")));
const colorFilterSelect = select(COLOR_FILTERS, "Color filter");
colorFilterSelect.addEventListener("change", () => setAccessibility("color-filter", colorFilterSelect.value, "Color filter: " + colorFilterSelect.selectedOptions[0].textContent));
const glassSeg = segmented("Liquid Glass", [["clear", "Clear"], ["tinted", "Tinted"]], () => deviceSettings.data && deviceSettings.data.accessibility && deviceSettings.data.accessibility.liquidGlass, (value) => setAccessibility("liquid-glass", value, "Liquid Glass " + value));
const glassRow = settingRow("Liquid Glass", glassSeg);
const orientationSeg = segmented("Orientation", ORIENTATIONS, () => deviceSettings.data && deviceSettings.data.orientation, rotateDevice);

const appBody = el("div", { class: "dev-app" });
const permissionRows = el("div", { class: "dev-perms", role: "group", "aria-label": "Permissions" });
const keychainReset = el("button", { class: "btn btn-sm btn-danger", type: "button", text: "Reset the keychain" });
keychainReset.addEventListener("click", resetKeychain);

const cameraNow = el("div", { class: "dev-row" });
const cameraApps = el("div", { class: "dev-now" });
const cameraFile = el("input", { type: "file", accept: "image/*,video/mp4,video/quicktime,.mov,.mp4,.m4v,.heic", hidden: true });
cameraFile.addEventListener("change", () => { const file = cameraFile.files && cameraFile.files[0]; cameraFile.value = ""; setCameraFile(file); });
const cameraPick = el("button", { class: "btn btn-sm", type: "button", text: "Image or video…", title: "The camera shows an image, or a video in a loop — a QR code, a document, a face" });
cameraPick.addEventListener("click", () => cameraFile.click());
const cameraMac = select([], "Mac camera");
const cameraWebcam = el("button", { class: "btn btn-sm", type: "button", text: "Use the Mac's camera", title: "The server captures the Mac's camera; macOS asks once" });
cameraWebcam.addEventListener("click", () => useMacCamera(cameraMac.value));
const cameraOffButton = el("button", { class: "btn btn-sm", type: "button", text: "Turn off" });
cameraOffButton.addEventListener("click", cameraOff);
const cameraRelaunch = el("button", { class: "btn btn-sm btn-primary", type: "button", text: "Relaunch the app" });
const cameraHelp = helpButton("help-camera", "About the camera",
  "<p>The simulator has no camera. <b>The apps SimTool launches</b> get a back and a front one showing an image, a video in a loop or the Mac's camera — previews, video frames, photos and QR or barcode scanning see it.</p>" +
  "<p>The image picker's camera is never live: it hands the app the current picture, as if the photo were taken.</p>" +
  "<p>A new picture reaches running apps at once; an app launched while the camera was off gets it at its next launch through SimTool — <b>Relaunch the app</b>.</p>");
cameraRelaunch.addEventListener("click", () => relaunchApp());

const networkNow = el("div", { class: "dev-row" });
const networkApps = el("div", { class: "dev-now" });
const networkProfile = select(NETWORK_PROFILES, "Network profile");
// The numbers are Custom's alone: another profile puts them away at once.
networkProfile.addEventListener("change", () => {
  networkCondition.choosingCustom = networkProfile.value === "custom";
  networkCustom.hidden = !networkCondition.choosingCustom;
  applyNetworkProfile(networkProfile.value);
});
const networkDown = el("input", { class: "input", type: "number", min: "0", placeholder: "no limit", "aria-label": "Download, kbps" });
const networkUp = el("input", { class: "input", type: "number", min: "0", placeholder: "no limit", "aria-label": "Upload, kbps" });
const networkDelay = el("input", { class: "input", type: "number", min: "0", placeholder: "0", "aria-label": "Delay each way, ms" });
const networkLoss = el("input", { class: "input", type: "number", min: "0", max: "100", placeholder: "0", "aria-label": "Packet loss, %" });
const networkApply = el("button", { class: "btn btn-sm", type: "button", text: "Apply" });
networkApply.addEventListener("click", () => { networkCondition.choosingCustom = false; applyCustomNetwork(false); });
const networkCustom = el("div", { class: "dev-grid", hidden: true },
  field("Down, kbps", networkDown), field("Up, kbps", networkUp), field("Delay, ms", networkDelay), field("Loss, %", networkLoss),
  el("div", { class: "dev-actions" }, networkApply));
const networkRelaunch = el("button", { class: "btn btn-sm btn-primary", type: "button", text: "Relaunch the app to apply" });
networkRelaunch.addEventListener("click", () => {
  const condition = networkCondition.data && networkCondition.data.condition;
  if (!condition) return;
  if (condition.profile === "custom" || condition.profile.endsWith("+")) changeNetworkCondition({ profile: "custom", downKbps: condition.downKbps, upKbps: condition.upKbps, downDelayMs: condition.downDelayMs, upDelayMs: condition.upDelayMs, downLoss: condition.downLoss, upLoss: condition.upLoss, relaunch: true }, "Network: " + condition.title);
  else applyNetworkProfile(condition.profile, true);
});
const networkOff = el("button", { class: "btn btn-sm", type: "button", text: "Turn off" });
networkOff.addEventListener("click", () => applyNetworkProfile("off"));
// What the conditions are and whom they reach: behind a ?, so the section shows the state alone.
const NETWORK_HELP =
  "<p><b>Network Link Conditioner's profiles</b> for the app: the delay each way, the bandwidth, lost packets — at 100% loss nothing gets through, and connections fail after a minute as TCP would. Custom… takes your own numbers.</p>" +
  "<p><b>Only the apps SimTool launches on this simulator</b> — not the Mac, other simulators or this one's system services; SimTool's own loggers keep reporting.</p>" +
  "<p>An app launched while the conditions were off gets them at its next launch through SimTool — <b>Relaunch the app to apply</b>. From then on every change, Off included, reaches it at once.</p>";
const networkHelp = helpButton("help-network-conditions", "About network conditions", NETWORK_HELP);

const debugSwitches = {};
for (const [option, title, description] of DEBUG_OPTIONS) debugSwitches[option] = switchButton(title, description, (on) => setDebugOption(option, on));
const memoryButton = el("button", { class: "btn btn-sm", type: "button", text: "Simulate memory warning", title: "Every app gets didReceiveMemoryWarning, as on a device short of memory" });
memoryButton.addEventListener("click", simulateMemoryWarning);

const biometryTitle = el("h3", { text: "Face ID" });
const enrolledSwitch = switchButton("Enrolled", "Whether a face or a finger is enrolled — what canEvaluatePolicy reads", (on) => biometrics(on ? "enroll" : "unenroll"));
const matchButton = el("button", { class: "btn btn-sm", type: "button", text: "Matching face" });
const noMatchButton = el("button", { class: "btn btn-sm", type: "button", text: "Non-matching face" });
matchButton.addEventListener("click", () => biometrics("match"));
noMatchButton.addEventListener("click", () => biometrics("nomatch"));

const statusNow = el("span", { class: "dev-now" });
const statusTime = el("input", { class: "input", type: "text", placeholder: "9:41", "aria-label": "Time" });
const statusBattery = el("input", { class: "input", type: "number", min: "0", max: "100", placeholder: "100", "aria-label": "Battery level" });
const statusBatteryState = select([["", "—"], ["charging", "Charging"], ["charged", "Charged"], ["discharging", "Discharging"]], "Battery state");
const statusNetwork = select([["", "—"], ["wifi", "Wi-Fi"], ["hide", "Hidden"], ["3g", "3G"], ["4g", "4G"], ["lte", "LTE"], ["lte-a", "LTE-A"], ["lte+", "LTE+"], ["5g", "5G"], ["5g+", "5G+"], ["5g-uwb", "5G UWB"], ["5g-uc", "5G UC"]], "Data network");
const statusWifi = select([["", "—"], ["0", "0"], ["1", "1"], ["2", "2"], ["3", "3"]], "Wi-Fi bars");
const statusCell = select([["", "—"], ["0", "0"], ["1", "1"], ["2", "2"], ["3", "3"], ["4", "4"]], "Cellular bars");
const statusOperator = el("input", { class: "input", type: "text", placeholder: "Carrier", "aria-label": "Operator name" });
const statusApply = el("button", { class: "btn btn-sm btn-primary", type: "button", text: "Override" });
const statusClean = el("button", { class: "btn btn-sm", type: "button", text: "9:41 for screenshots", title: "9:41, full Wi-Fi, a charged battery" });
const statusClear = el("button", { class: "btn btn-sm", type: "button", text: "Clear overrides" });
statusApply.addEventListener("click", () => {
  const bar = {};
  if (statusTime.value.trim()) bar.time = statusTime.value.trim();
  if (statusBattery.value !== "") bar.batteryLevel = Number(statusBattery.value);
  if (statusBatteryState.value) bar.batteryState = statusBatteryState.value;
  if (statusNetwork.value) bar.dataNetwork = statusNetwork.value;
  if (statusWifi.value) bar.wifiBars = Number(statusWifi.value);
  if (statusCell.value) bar.cellularBars = Number(statusCell.value);
  if (statusOperator.value) bar.operatorName = statusOperator.value;
  if (!Object.keys(bar).length) { toast("Fill in a field to override", { error: true }); return; }
  postDevice({ action: "status-bar", statusBar: bar }, "Status bar overridden");
});
statusClean.addEventListener("click", () => statusBarPreset("clean"));
statusClear.addEventListener("click", () => statusBarPreset("clear"));

const locationNow = el("span", { class: "dev-now" });
const locationPoint = el("input", { class: "input", type: "text", placeholder: "37.3349, -122.0090", "aria-label": "Latitude, longitude" });
const locationSet = el("button", { class: "btn btn-sm btn-primary", type: "button", text: "Set" });
const locationRoute = el("textarea", { class: "input", rows: "3", placeholder: "One latitude, longitude per line — two or more", "aria-label": "Route" });
const locationSpeed = el("input", { class: "input", type: "number", min: "0.1", step: "any", placeholder: "20", "aria-label": "Speed, metres per second" });
const locationStart = el("button", { class: "btn btn-sm", type: "button", text: "Start the route" });
const locationClear = el("button", { class: "btn btn-sm", type: "button", text: "Clear" });
locationSet.addEventListener("click", () => {
  const point = parseCoordinate(locationPoint.value);
  if (!point) { toast("A location is latitude, longitude — like 37.3349, -122.0090", { error: true }); return; }
  postDevice({ action: "location", location: { waypoints: [point] } }, "Location set");
});
locationStart.addEventListener("click", () => {
  const points = locationRoute.value.split("\n").map((line) => line.trim()).filter(Boolean).map(parseCoordinate);
  if (points.length < 2 || points.some((point) => !point)) { toast("A route is two or more lines of latitude, longitude", { error: true }); return; }
  const location = { waypoints: points };
  if (locationSpeed.value) location.speed = Number(locationSpeed.value);
  postDevice({ action: "location", location }, "Route started");
});
locationClear.addEventListener("click", clearLocation);

const pushApp = el("input", { class: "input", type: "text", "aria-label": "App bundle identifier" });
const pushPayload = el("textarea", { class: "input", rows: "5", spellcheck: "false", "aria-label": "Payload JSON" });
pushPayload.value = JSON.stringify({ aps: { alert: { title: "SimTool", body: "A push from the viewer" }, sound: "default" } }, null, 2);
const pushSend = el("button", { class: "btn btn-sm btn-primary", type: "button", text: "Send" });
pushSend.addEventListener("click", () => {
  let payload;
  try { payload = JSON.parse(pushPayload.value); } catch (error) { toast("The payload is not JSON: " + error.message, { error: true }); return; }
  const bundleId = pushApp.value.trim() || deviceInfo.app;
  if (!bundleId) { toast("Name the app to push to", { error: true }); return; }
  postDevice({ action: "push", bundleId, payload }, "Push sent to " + bundleId);
});

// ---- Stream: what this viewer is sent ----
// The frame rate, bitrate and picture size this viewer's stream is encoded
// at, each the server's (`serve --stream-…`) unless chosen here; kept in this
// browser (`streamChoice`). A choice starts a new stream at once.

const STREAM_CHOICES = {
  fps: { values: [60, 30, 20, 15, 10, 5], text: (value) => value + " fps", server: (d) => d.fps + " fps" },
  kbps: { values: [20000, 12000, 8000, 6000, 4000, 3000, 2000, 1000, 500], text: bitrateText, server: (d) => bitrateText(Math.round(d.bitrate / 1000)) },
  px: { values: [2560, 1920, 1600, 1280, 960, 720, 480], text: (value) => value + " px", server: (d) => d.maxDimension + " px" }
};

function streamSelect(key, label) {
  const node = el("select", { class: "input", "aria-label": label });
  node.addEventListener("change", () => chooseStreamSetting(key, node.value === "" ? null : Number(node.value)));
  return node;
}
const streamSelects = { fps: streamSelect("fps", "Frame rate"), kbps: streamSelect("kbps", "Bitrate"), px: streamSelect("px", "Picture, longest side") };

function renderStreamSettings() {
  const defaults = screenState.streamDefaults;
  for (const [key, choice] of Object.entries(STREAM_CHOICES)) {
    const node = streamSelects[key];
    const chosen = streamChoice[key];
    node.innerHTML = "";
    node.append(el("option", { value: "", text: "Server" + (defaults ? " — " + choice.server(defaults) : "") }));
    const values = Number.isFinite(chosen) && !choice.values.includes(chosen) ? [...choice.values, chosen] : choice.values;
    for (const value of values) node.append(el("option", { value: String(value), text: choice.text(value) }));
    node.value = Number.isFinite(chosen) ? String(chosen) : "";
  }
}
renderStreamSettings();

const deviceBody = el("div", { class: "dev-body" },
  devicePhysical,
  deviceProblem,
  devSection("stream", "Stream",
    settingRow("Frame rate", streamSelects.fps),
    settingRow("Bitrate", streamSelects.kbps),
    settingRow("Picture", streamSelects.px),
    el("div", { class: "dev-now", text: "How this viewer is sent the screen, kept in this browser. A connection that cannot carry it gets fewer frames, each of them fresh — the picture stays as set." })),
  devSection("appearance", "Appearance and text",
    settingRow("Appearance", appearanceSeg),
    settingRow("Text size", el("span", { class: "dev-inline" }, textSmaller, textSizeSelect, textLarger)),
    settingRow("Increase Contrast", contrastSwitch)),
  devSection("accessibility", "Accessibility",
    ...AX_SWITCHES.map(([, key, title]) => settingRow(title, axSwitches[key])),
    settingRow("Color filter", colorFilterSelect),
    el("div", { class: "dev-now", text: "Apps read the filter; the simulator's screen shows none." }),
    glassRow),
  devSection("orientation", "Orientation",
    el("div", { class: "dev-row" }, orientationSeg)),
  devSection("rendering", "Rendering",
    ...DEBUG_OPTIONS.map(([option, title]) => settingRow(title, debugSwitches[option])),
    el("div", { class: "dev-actions" }, memoryButton)),
  devSection("biometrics", biometryTitle,
    settingRow("Enrolled", enrolledSwitch),
    el("div", { class: "dev-actions" }, matchButton, noMatchButton)),
  devSection("status-bar", "Status bar",
    el("div", { class: "dev-row" }, statusNow),
    el("div", { class: "dev-grid" },
      field("Time", statusTime), field("Battery %", statusBattery), field("Battery", statusBatteryState),
      field("Data network", statusNetwork), field("Wi-Fi bars", statusWifi), field("Cellular bars", statusCell), field("Operator", statusOperator)),
    el("div", { class: "dev-actions" }, statusApply, statusClean, statusClear)),
  devSection("location", "Location",
    el("div", { class: "dev-row" }, locationNow),
    el("div", { class: "dev-inline" }, locationPoint, locationSet),
    field("Route", locationRoute),
    el("div", { class: "dev-actions" }, field("Speed, m/s", locationSpeed), locationStart, locationClear)),
  devSectionWithHelp("network", "Network conditions", networkHelp,
    networkNow,
    networkApps,
    settingRow("Profile", networkProfile),
    networkCustom,
    el("div", { class: "dev-actions" }, networkRelaunch, networkOff)),
  devSectionWithHelp("camera", "Camera", cameraHelp,
    cameraNow,
    cameraApps,
    el("div", { class: "dev-actions" }, cameraPick, cameraOffButton, cameraRelaunch, cameraFile),
    el("div", { class: "dev-inline" }, cameraMac, cameraWebcam)),
  devSection("push", "Push notification",
    field("App", pushApp),
    field("Payload", pushPayload),
    el("div", { class: "dev-actions" }, pushSend)),
  devSectionWithHelp("app", "App", helpButton("help-app", "About the app", APP_HELP), appBody),
  devSection("permissions", "Permissions", permissionRows),
  devSection("keychain", "Keychain",
    el("div", { class: "dev-actions" }, keychainReset))
);
devicePanel.append(el("div", { class: "ptool" }, deviceRead, el("span", { class: "ptool-spacer" }), deviceRefresh), deviceBody);
deviceBody.addEventListener("toggle", (event) => {
  const section = event.target;
  if (!section.matches || !section.matches("details.dev-sec")) return;
  deviceSections[section.dataset.sec] = section.open;
  store("device.sections", deviceSections);
}, true);

function parseCoordinate(text) {
  const parts = String(text).split(",").map((part) => Number(part.trim()));
  if (parts.length !== 2 || parts.some((part) => !isFinite(part)) || Math.abs(parts[0]) > 90 || Math.abs(parts[1]) > 180) return null;
  return { latitude: parts[0], longitude: parts[1] };
}

function setSwitch(button, on) {
  button.setAttribute("aria-checked", String(!!on));
  button.disabled = on == null;
}

// Each control shows the device's answer; what it would not tell stays blank
// and the callout says why.
function syncDeviceSettings() {
  const data = deviceSettings.data || {};
  devicePhysical.hidden = !deviceInfo.physical;
  deviceRead.textContent = deviceInfo.physical ? "A physical device" : deviceSettings.error ? "Could not read the device" : deviceSettings.loaded ? "As the device reports it" : "Reading the device…";
  const problems = Object.entries(data.unavailable || {}).map(([name, reason]) => name + ": " + reason);
  if (deviceSettings.error) problems.unshift(deviceSettings.error);
  deviceProblem.hidden = !problems.length;
  deviceProblem.innerHTML = icon("warn") + "<span>" + problems.map(escapeHTML).join("<br>") + "</span>";
  appearanceSeg.sync();
  const ax = data.accessibility || {};
  for (const [, key] of AX_SWITCHES) setSwitch(axSwitches[key], data.accessibility ? ax[key] : null);
  colorFilterSelect.disabled = !ax.colorFilter;
  if (ax.colorFilter) colorFilterSelect.value = ax.colorFilter;
  glassRow.hidden = !ax.liquidGlass;
  glassSeg.sync();
  orientationSeg.sync();
  for (const button of orientationSeg.children) button.disabled = !!screenState.foldable;
  if (data.contentSize && TEXT_SIZES.some(([name]) => name === data.contentSize)) textSizeSelect.value = data.contentSize;
  setSwitch(contrastSwitch, data.increaseContrast);
  for (const [option] of DEBUG_OPTIONS) setSwitch(debugSwitches[option], data.debug ? data.debug[option] : null);
  const bio = data.biometrics;
  biometryTitle.textContent = bio && !bio.kind ? "Biometrics — this device has no sensor" : biometryName();
  setSwitch(enrolledSwitch, bio ? bio.enrolled : null);
  matchButton.textContent = "Matching " + biometryThing();
  noMatchButton.textContent = "Non-matching " + biometryThing();
  matchButton.title = noMatchButton.title = "Answers the " + biometryName() + " prompt the app has up";
  statusNow.textContent = data.statusBar ? "Now: " + statusBarSummary(data.statusBar) : "";
  locationNow.textContent = data.location ? "Set by SimTool " + formatAgo(data.location.setAt) + ": " + locationSummary(data.location) : "No location set by SimTool — simctl cannot read one back";
  pushApp.placeholder = deviceInfo.app || "com.example.app";
}

// The app card and its permissions, redrawn only when what the server says changed.
function syncAppCard(force) {
  const shown = JSON.stringify([deviceInfo.app, appCard.data, appCard.error]);
  if (!force && shown === appCard.shown) return;
  appCard.shown = shown;
  appBody.innerHTML = "";
  permissionRows.innerHTML = "";
  const info = appCard.data;
  if (!deviceInfo.app) {
    appBody.append(el("div", { class: "dev-now", text: "No app attached — start the server with --app <bundle-id>. Drop an .app or an .ipa on the screen to install one." }));
    permissionRows.append(el("div", { class: "dev-now", text: "Permissions belong to an app: attach one." }));
    return;
  }
  if (appCard.error) appBody.append(el("div", { class: "callout warn", html: icon("warn") + "<span>" + escapeHTML(appCard.error) + "</span>" }));
  if (!info) return;
  if (!info.installed) {
    appBody.append(el("div", { class: "dev-now", text: deviceInfo.app + " is not installed on this simulator. Drop its .app or .ipa on the screen to install it." }));
    return;
  }
  const path = (value, what) => value ? el("span", { class: "dev-path" }, el("span", { class: "mono", title: value, text: value }),
    // The Finder is the Mac's: over the network the server does not open it.
    remote.overNetwork ? null : el("button", { class: "btn btn-sm", type: "button", text: "Reveal", title: "Show it in the Finder", onclick: () => revealApp(what) }),
    el("button", { class: "btn btn-sm", type: "button", text: "Copy", onclick: () => copyText(value, "Path copied") })) : el("span", { text: "—" });
  const rows = [
    ["App", (info.name ? info.name + " — " : "") + info.bundleId],
    ["Version", [info.version, info.build ? "(" + info.build + ")" : ""].filter(Boolean).join(" ") || "—"],
    ["Minimum iOS", info.minimumOS || "—"],
    ["Process", info.pid ? "pid " + info.pid : "not running"]
  ];
  const list = el("dl", { class: "kv" });
  for (const [name, value] of rows) list.append(el("dt", { text: name }), el("dd", { text: value }));
  list.append(el("dt", { text: "Bundle" }), el("dd", {}, path(info.bundlePath, "bundle")), el("dt", { text: "Data" }), el("dd", {}, path(info.dataContainer, "data")));
  appBody.append(list);
  const states = info.permissions || {};
  for (const [name, title] of PERMISSIONS) {
    const state = states[name] || "not-determined";
    const options = [["not-determined", "Not asked"], ["granted", name === "location" ? "While using" : "Granted"], ["denied", "Denied"]];
    if (name === "location") options.push(["always", "Always"]);
    if (!options.some(([value]) => value === state)) options.push([state, state.replace("-", " ")]);
    const choice = select(options, title);
    choice.value = state;
    choice.addEventListener("change", () => setPermission(name, choice.value));
    permissionRows.append(settingRow(title, choice));
  }
}

// The camera SimTool gives the apps it launches: what it shows, who has it.
function syncCamera() {
  const data = camera.data;
  cameraNow.textContent = camera.error ? "Could not read the camera: " + camera.error : cameraSummary(data);
  const on = !!data && data.source !== "none";
  const apps = (data && data.apps) || [];
  const holders = apps.map((client) => client.bundleId + (client.capturing ? " (capturing)" : "")).join(", ");
  // The state alone; what the camera is and does is behind the ? in the heading.
  cameraApps.hidden = !on && !apps.length;
  cameraApps.textContent = !on
    ? apps.length ? holders + (apps.length === 1 ? " sees" : " see") + " black until the camera shows something again." : ""
    : apps.length
      ? holders + (apps.length === 1 ? " has it." : " have it.")
      : "No app has it yet: an app gets the camera when SimTool launches it.";
  cameraRelaunch.hidden = !on || !deviceInfo.app || apps.some((client) => client.bundleId === deviceInfo.app);
  cameraOffButton.disabled = !on;
  const cameras = (data && data.macCameras) || [];
  const shown = JSON.stringify(cameras);
  if (cameraMac.dataset.shown !== shown) {
    cameraMac.dataset.shown = shown;
    cameraMac.innerHTML = "";
    for (const mac of cameras) cameraMac.append(el("option", { value: mac.id, text: mac.name }));
    if (!cameras.length) cameraMac.append(el("option", { value: "", text: "This Mac has no camera" }));
  }
  // The Mac's camera is the Mac's: over the network the server does not turn it on.
  cameraMac.disabled = cameraWebcam.disabled = !cameras.length || remote.overNetwork;
}

// The network the apps SimTool launches are held to: what, and who has it.
function syncNetworkCondition() {
  const data = networkCondition.data;
  const condition = data && data.condition;
  networkNow.textContent = networkCondition.error ? "Could not read the network conditions: " + networkCondition.error : condition ? condition.summary : "Off — the network as it is";
  const apps = (data && data.apps) || [];
  const holders = apps.map((client) => client.bundleId + " (" + plural(client.connections, "connection", "connections") + ")").join(", ");
  // The state alone; what it all means is behind the ? beside Profile.
  networkApps.hidden = !condition;
  networkApps.textContent = !condition ? ""
    : apps.length
      ? holders + (apps.length === 1 ? " is held to it — every change reaches it at once." : " are held to it — every change reaches them at once.")
      : "No app has it yet: an app gets it when SimTool launches it.";
  networkRelaunch.hidden = !condition || !deviceInfo.app || apps.some((client) => client.bundleId === deviceInfo.app);
  networkOff.disabled = !condition;
  const profile = !condition ? "off" : condition.profile === "custom" || condition.profile.endsWith("+") ? "custom" : condition.profile;
  // The select follows the server, except while a person is choosing in it or
  // filling in Custom's numbers.
  if (document.activeElement !== networkProfile) networkProfile.value = networkCondition.choosingCustom ? "custom" : profile;
  networkCustom.hidden = networkProfile.value !== "custom";
  if (condition && profile === "custom" && !networkCustom.contains(document.activeElement)) {
    networkDown.value = condition.downKbps || "";
    networkUp.value = condition.upKbps || "";
    networkDelay.value = condition.downDelayMs || "";
    networkLoss.value = condition.downLoss || "";
  }
  syncNetworkConditionChip(data);
}

function statusBarSummary(bar) {
  const parts = [];
  if (bar.time) parts.push(bar.time);
  if (bar.dataNetwork) parts.push(bar.dataNetwork);
  if (bar.wifiBars != null) parts.push("Wi-Fi " + bar.wifiBars + "/3");
  if (bar.cellularBars != null) parts.push("cell " + bar.cellularBars + "/4");
  if (bar.operatorName) parts.push(bar.operatorName);
  if (bar.batteryLevel != null) parts.push(bar.batteryLevel + "%" + (bar.batteryState ? " " + bar.batteryState : ""));
  return parts.length ? parts.join(" · ") : "no overrides";
}

function locationSummary(location) {
  const points = location.waypoints || [];
  if (points.length === 1) return points[0].latitude + ", " + points[0].longitude;
  return "a route of " + points.length + " points" + (location.speed ? " at " + location.speed + " m/s" : "");
}

tabHandlers.device = { show() { syncDeviceSettings(); syncCamera(); loadNetworkCondition(); loadDeviceSettings(); } };
syncDeviceSettings();
syncCamera();
loadNetworkCondition();
