// Start-up: read /config, start the screen, open the inspector's event stream
// and schedule the polls that stand in for it. A server that restarts under the
// page is a new instance: its logs and state restart their numbering, so the
// page resets its cursors instead of skipping new entries — whichever of
// /config and the stream's snapshot tells it first.

let serverInstance = null;

const poller = createPoller((healthy, error) => {
  if (!healthy && screenState.connection === "live") setMessage("The server did not answer: " + (error && error.message ? error.message : "request failed"), "err");
});

// The app the server serves: what the inspector is attached to, named once in
// the status bar. Answers whether it changed.
function attachApp(app) {
  const changed = inspector.attachedApp !== app;
  deviceInfo.app = app;
  inspector.attachedApp = app;
  $("sbApp").title = app ? "App under test" : "Start the server with --app <bundle-id>";
  $("sbApp").textContent = app || "No app attached";
  return changed;
}

// Another app took the server's: a build installed from a URL and launched.
// Its logs are captured from now on, and the panels speak of it.
function applyAppTopic(payload) {
  if (!payload || !attachApp(payload.app || "")) return;
  logs.captureStarted = false;
  ensureLogsCapture().catch(() => renderLogs());
  renderNetwork();
  renderLogs();
  renderState();
  if (activeTab("device")) loadDeviceSettings();
}

function applyConfig(config) {
  deviceInfo.name = config.device || "";
  deviceInfo.udid = config.udid || "";
  deviceInfo.runtime = config.runtime || "";
  // A physical iPhone or iPad, driven through AXe: what only a simulator does is put away.
  deviceInfo.physical = config.physical === true;
  deviceInfo.model = config.model || "";
  if (deviceInfo.physical) app.dataset.physical = "true"; else delete app.dataset.physical;
  attachApp(config.logApp || "");
  inspector.configKnown = true;
  tests.sessionsPath = config.testSessionsPath || "";
  // What a viewer's stream is encoded at unless it chose its own (Device tab, Stream).
  screenState.streamDefaults = (config.stream && config.stream.defaults) || null;
  if (typeof renderStreamSettings === "function") renderStreamSettings();
  showPace(screenState.pace);
  document.title = (deviceInfo.name ? deviceInfo.name + " — " : "") + "SimTool";
  // The device and the app are named once, in the status bar.
  const model = deviceInfo.physical && deviceInfo.model !== deviceInfo.name ? deviceInfo.model : "";
  $("sbDevice").textContent = [deviceInfo.name, model, runtimeName(config.runtime), deviceInfo.physical ? "physical device" : ""].filter(Boolean).join(" · ");
  $("sbUdid").textContent = deviceInfo.udid ? deviceInfo.udid.slice(0, 4) + "…" + deviceInfo.udid.slice(-4) : "";
  $("sbUdid").dataset.tip = deviceInfo.physical ? "Copy the device UDID" : "Copy the simulator UDID";
  $("sbServer").textContent = location.host;
  $("sbVersion").textContent = config.version ? "simtool " + config.version : "";
  applyDisplays(config.displays, config.activeDisplay);
  applyFold(config.fold);
  applyView3D(config.view3d);
  if (config.power) applyPower(config.power);
  applyNetwork(config.network);
  // Annotations are kept per simulator.
  loadNotes(deviceInfo.udid);
  // A viewer that left a foldable in 3D finds it in 3D again.
  if (screenState.foldable && !screenState.view3d && stored("view3d", "0") === "1") setView3D(true);
  // A Device tab open before the config came drew no app: it reads it now.
  if (activeTab("device")) loadDeviceSettings();
}

// A new server: everything numbered by the old one is stale.
function forgetServer() {
  resetNetwork();
  resetLogs();
  resetState();
  resetActivity();
  resetPerformance();
  applyRecordingTopic({});
  ax.tree = null;
  networkLastPayload = "";
  testsLastSessions = "";
  testsLastDefinitions = "";
  setMessage("The server restarted — lists were reloaded");
}

async function bootstrap() {
  const config = await apiJSON("config");
  const instance = config.instanceId || null;
  if (serverInstance && instance && instance !== serverInstance) forgetServer();
  serverInstance = instance;
  applyConfig(config);
  renderNetwork();
  renderLogs();
  renderState();
  ensureLogsCapture().catch(() => renderLogs());
}

// The screen's size in points, for the pointer readout and the rulers; the
// Accessibility tab refines it with the full tree.
async function loadScreenPoints() {
  if (screenState.points || screenState.display) return;
  try {
    const flat = await apiJSON("api/v1/ax/tree?format=flat");
    const root = (flat.nodes || []).find((node) => node.depth === 0 && Array.isArray(node.frame));
    if (root) {
      screenState.points = { x: root.frame[0], y: root.frame[1], width: root.frame[2], height: root.frame[3] };
      updateReadoutSize();
    }
  } catch (_) { /* no AXe: the readout stays in pixels */ }
}

const ACTIVE_MS = 1500;
const BACKGROUND_MS = 6000;
const activeTab = (tab) => inspector.open && inspector.tab === tab;

// Polls stand in for the event stream only while it is down.
const polling = () => inspectorEvents.polling;
poller.add("network", () => (activeTab("network") ? ACTIVE_MS : BACKGROUND_MS), loadNetwork, polling);
poller.add("logs", () => (activeTab("logs") ? ACTIVE_MS : BACKGROUND_MS), pollLogs, () => polling() && !!inspector.attachedApp);
poller.add("simtoolLogs", () => (activeTab("logs") ? ACTIVE_MS : BACKGROUND_MS), pollSimtoolLogs, polling);
poller.add("state", () => (activeTab("state") ? 1000 : BACKGROUND_MS), pollState, polling);
poller.add("tests", () => (activeTab("tests") ? ACTIVE_MS : BACKGROUND_MS), loadTests, polling);
// The tree is not on the stream: it is read when the screen changed — for the
// Accessibility tab, and for annotations while annotating.
poller.add("ax", AX_CHECK_MS, loadAx, () => (activeTab("ax") || annotateActive()) && app.dataset.mode !== "replay" && axTreeStale());
// Every tab needs it — the marks on the screen and who drives the device — so
// while the stream is down it is polled quickly.
poller.add("activity", 500, pollActivity, polling);
// A recording in progress shows in every viewer; without the stream it is asked for.
poller.add("recording", 2000, loadRecording, polling);
// Performance: the device is read only while someone looks — the server stops about 20 s after the last request.
poller.add("performance", 1000, pollPerformance, () => activeTab("performance") && perfIsLive());
// The process list, while it is open.
poller.add("processes", 2000, loadProcesses, () => procs.open);

onReconnect(async () => {
  try { await bootstrap(); } catch (_) {}
  // A server that came back may be one that streams, where the last one did not.
  startInspectorEvents();
  for (const name of ["network", "logs", "simtoolLogs", "state", "tests", "activity"]) refreshInspector(name);
});

onConnection((state) => {
  // The guide lines say whether the lists are live.
  renderNetwork();
  if (inspector.tab === "logs") renderLogs();
});

$("themeButton").addEventListener("click", toggleTheme);
renderTheme();
setInspectorOpen(inspector.open);
setTab(inspector.tab);
updateKeyboardIndicator();
renderCapture();
startInspectorEvents();
runStream();
bootstrap().catch((error) => setMessage("Could not read the server's configuration: " + error.message, "err")).then(loadScreenPoints);
