// Logs: the attached app's OSLog (and stdout when SimTool launched it),
// captured by the server and drained incrementally by cursor — and, switched
// to SimTool, SimTool's own log: what the server did and what failed inside
// it, apart from the app's lines. The levels and the filter work on either.

const LOGS_MAX = 3000;
const LOGS_FILTER_FIELDS = ["message", "subsystem", "category", "process", "level"];
const logs = {
  entries: [],
  cursor: null,
  captureStarted: false,
  dropped: 0,
  muted: 0,            // lines the server's mutes kept out of the capture
  mutes: [],           // those mutes, as the server last said them
  levels: Object.assign({ Debug: true, Info: true, Default: true, Error: true, Fault: true }, stored("logs.levels", {})),
  follow: true,
  unseen: 0,
  cleared: 0,          // sequence below which lines are cleared from view
  selected: null,
  status: "",
  source: stored("logs.source", "app") === "simtool" ? "simtool" : "app"   // app | simtool
};
// SimTool's own lines, numbered by the server apart from the app's.
const ownLogs = { entries: [], cursor: null, dropped: 0, cleared: 0 };
const OWN_LOGS_MAX = 2000;
const ownSource = () => logs.source === "simtool";

const logsFilter = createFilter("logs", {
  placeholder: "Filter messages — subsystem:, category:, process:",
  fields: LOGS_FILTER_FIELDS,
  onChange: () => renderLogs()
});

const logsLevels = el("div", { class: "levels", role: "group", "aria-label": "Levels" });
const logsFollow = el("button", { class: "toggle toggle-sm", type: "button", "aria-pressed": "true", "data-tip": "Keep the newest line in view", html: icon("follow") + '<span class="toggle-label">Follow</span>' });
const logsClear = el("button", { class: "tb-btn", type: "button", "aria-label": "Clear the list", "data-tip": "Clear the list", html: icon("trash") });
const logsNew = el("button", { class: "newlines", type: "button", hidden: true });

const logsSources = segmented("Whose log", [["app", "App"], ["simtool", "SimTool"]], () => logs.source, (source) => setLogsSource(source));
logsSources.classList.add("keep");
const logsView = buildListPanel("logs", {
  listLabel: "Log lines",
  toolbar: [logsSources, logsFilter.field, logsLevels, el("span", { class: "ptool-spacer" }), logsFilter.help, logsFollow, logsClear]
});
// The status line is drawn again with every line; its button for the lines not
// captured stays the same element, so a click lands and its menu has an anchor.
const logsGuideText = el("span", { class: "guide-part" });
const logsMutedButton = el("button", { type: "button", hidden: true, title: "Lines the capture does not keep — capture them again, or copy the rules for the config" });
const logsGuideLive = el("span", { class: "guide-part" });
logsView.guide.append(logsGuideText, logsMutedButton, logsGuideLive);

logsView.listWrap.append(logsNew);

// Columns a person moves, sizes, shows and hides; the layout is kept (see createColumnHeader).
const logsHeader = createColumnHeader({
  className: "log-grid",
  spec: LOG_COLUMNS,
  storeKey: "logs.columns",
  classes: { subsystem: "c-opt", category: "c-opt", process: "c-opt" },
  onLayout: () => logsList.invalidate()
});

// The two logs number their lines apart: a row's key says whose it is.
const logKey = (entry) => (entry.source === "simtool" ? "s" : "") + entry.sequence;
const logsList = createList(logsView.list, {
  header: logsHeader.element,
  key: logKey,
  version: (entry) => (logsFilter.text || "") + "|" + (entry.launchId === newestLaunchId() ? 1 : 0),
  rowClass: (entry) => "log-grid" + (isLogError(entry) ? " lvl-err" : "") + (entry.source === "simtool" ? " own-line" : "") + (!reviewActive() && entry.launchId != null && entry.launchId !== newestLaunchId() ? " retired" : ""),
  group: (entry) => !reviewActive() && entry.launchId != null ? String(entry.launchId) : null,
  defaultCollapsed: launchFoldedByDefault,
  renderGroup: (id, items, collapsed) => launchGroupHTML(id, items, collapsed, "line", [{ count: items.filter(isLogError).length, tone: "err", one: "error", many: "errors" }]),
  render: renderLogRow,
  empty: () => logsEmpty(),
  onSelect: (key, entry) => { logs.selected = entry; renderLogDetail(); },
  exists: (key) => logRows().some((entry) => logKey(entry) === key),
  onMenu: (key, entry, x, y, row) => openMenu(x, y, logRowMenu(entry, row), row),
  onGroupMenu: (id, x, y, button) => openMenu(x, y, launchGroupMenu("logs", id), button),
  follow: () => logs.follow
});
logsHeader.attach(logsView.list);

function markMatches(text, query) {
  const escaped = escapeHTML(text);
  if (!query) return escaped;
  const needle = escapeHTML(query).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return escaped.replace(new RegExp(needle, "gi"), (match) => "<mark>" + match + "</mark>");
}

// Each column's cell, drawn in the order the header shows.
const LOG_CELLS = {
  time: (entry) => '<span class="cell time" title="' + escapeHTML(entry.timestamp || "") + '">' + escapeHTML(formatClock(entry.timestamp, true)) + "</span>",
  level: (entry, level) => '<span class="cell"><span class="lv lv-' + level.toLowerCase() + '">' + level + "</span></span>",
  subsystem: (entry) => '<span class="cell ss c-opt" translate="no" title="' + escapeHTML([entry.subsystem, entry.category].filter(Boolean).join(" · ")) + '">' + escapeHTML(entry.subsystem || entry.process || (entry.source === "stdout" ? "stdout" : "—")) + "</span>",
  category: (entry) => '<span class="cell ss c-opt" translate="no">' + escapeHTML(entry.category || "—") + "</span>",
  process: (entry) => '<span class="cell ss c-opt" translate="no">' + escapeHTML(entry.process || (entry.source === "stdout" ? "stdout" : "—")) + "</span>",
  message: (entry, level, query) => '<span class="cell msg" translate="no">' + markMatches(String(entry.message || "").replace(/\s*\n\s*/g, " ⏎ "), query.field && query.field !== "message" ? "" : query.term) + "</span>"
};

function renderLogRow(entry, row) {
  const level = logLevel(entry);
  const query = parseFieldTerm(logsFilter.text, LOGS_FILTER_FIELDS);
  row.innerHTML = logsHeader.columns.map((column) => LOG_CELLS[column.key](entry, level, query)).join("");
}

function logsEmpty() {
  if (ownSource()) {
    if (ownLogs.entries.length && ownLogs.entries.every((entry) => entry.sequence < ownLogs.cleared)) return el("div", { class: "empty", html: "<b>Cleared</b>New lines appear here as SimTool logs them." });
    if (ownLogs.entries.length) return el("div", { class: "empty", html: "<b>No line matches</b>The levels and the filter above hide all " + formatCount(ownLogs.entries.length) + "." });
    return el("div", { class: "empty", html: "<b>Nothing from SimTool yet</b>What the server does and what fails inside it — the simulator going off and on, an app relaunched, a viewer falling behind, a request it could not answer — appears here, apart from the app's lines." });
  }
  if (reviewActive()) return reviewEmpty("logs");
  if (!inspector.attachedApp && inspector.configKnown) return noAppPanel("logs");
  if (logs.entries.length && logs.entries.every((entry) => entry.sequence < logs.cleared)) return el("div", { class: "empty", html: "<b>Cleared</b>New lines appear here as the app logs them." });
  if (logs.entries.length) {
    const node = el("div", { class: "empty", html: "<b>No line matches</b>The levels and the filter above hide all " + formatCount(logs.entries.length) + ". " });
    node.append(el("button", { class: "btn btn-sm", type: "button", text: "Show all lines", onclick: () => {
      for (const level of LOG_LEVELS) logs.levels[level] = true;
      store("logs.levels", logs.levels);
      logsFilter.clear();
    } }));
    return node;
  }
  return el("div", { class: "empty", html: "<b>Waiting for log lines</b>" + escapeHTML(logs.status || "Capturing " + inspector.attachedApp + "'s OSLog.") });
}

// One button per level, made once: polling updates their counts in place, so
// focus stays on the one a person is about to press.
const logsLevelButtons = new Map();
for (const level of LOG_LEVELS) {
  const count = el("span", { class: "count" });
  const button = el("button", { type: "button", "data-level": level },
    level === "Error" || level === "Fault" ? el("span", { class: "dot dot-err" }) : null, level + " ", count);
  button.addEventListener("click", () => {
    logs.levels[level] = logs.levels[level] === false;
    store("logs.levels", logs.levels);
    renderLogs();
  });
  logsLevels.append(button);
  logsLevelButtons.set(level, { button, count });
}

function renderLevels() {
  const counts = {};
  for (const entry of logRows()) {
    const level = logLevel(entry);
    counts[level] = (counts[level] || 0) + 1;
  }
  for (const [level, { button, count }] of logsLevelButtons) {
    const shown = logs.levels[level] !== false;
    button.setAttribute("aria-pressed", String(shown));
    button.title = (shown ? "Hide " : "Show ") + level + " lines";
    count.textContent = formatCount(counts[level] || 0);
  }
}

// The lines the list is about: the live ones not cleared, or the reviewed run's in its window.
// SimTool's own lines are this server's: a reviewed run shows those of its window it still holds.
function logRows() {
  if (ownSource()) {
    const live = ownLogs.entries.filter((entry) => entry.sequence >= ownLogs.cleared);
    return reviewActive() && review.window ? live.filter((entry) => inWindow("logs", entry, review.window)) : live;
  }
  return reviewActive() ? reviewRows("logs", logs.entries) : logs.entries.filter((entry) => entry.sequence >= logs.cleared);
}

function setLogsSource(source) {
  if (logs.source === source) return;
  logs.source = source;
  store("logs.source", source);
  logsList.select(null);
  logs.unseen = 0;
  logsNew.hidden = true;
  logsList.invalidate();
  renderLogs();
  if (logs.follow) logsList.scrollToEnd();
}

// The SimTool button carries a dot while its log holds errors.
function renderLogsSources() {
  logsSources.sync();
  const button = logsSources.querySelector('[data-value="simtool"]');
  const errors = ownLogs.entries.filter((entry) => entry.sequence >= ownLogs.cleared && isLogError(entry)).length;
  const html = "SimTool" + (errors ? ' <span class="dot dot-err" aria-hidden="true"></span>' : "");
  if (button.innerHTML !== html) button.innerHTML = html;
  button.title = errors ? plural(errors, "error", "errors") + " in SimTool's own log" : "SimTool's own log";
}

function logsVisible() {
  const parsed = parseFieldTerm(logsFilter.text, LOGS_FILTER_FIELDS);
  const chips = logsFilter.chips;
  return logRows().filter((entry) => {
    if (logs.levels[logLevel(entry)] === false) return false;
    if (!parsed.term && !chips.length) return true;
    const fields = logFields(entry);
    const hay = [fields.message, fields.subsystem, fields.category, fields.process, fields.level].join(" ");
    return matchesFilters(hay, chips, parsed.term, fields, parsed.field);
  });
}

let logsLastFilter = "";
function renderLogs() {
  const filterKey = logsFilter.text + "|" + JSON.stringify(logsFilter.chips) + "|" + JSON.stringify(logs.levels);
  if (filterKey !== logsLastFilter) { logsLastFilter = filterKey; logsList.invalidate(); }
  const rows = logsVisible();
  // Group by launch rather than arrival order: crash summaries are ingested
  // during the next launch and would otherwise split their launch in two.
  rows.sort((a, b) => ((a.launchId ?? -1) - (b.launchId ?? -1)) || (a.sequence - b.sequence));
  logsList.update(rows);
  renderLevels();
  const all = logRows();
  const errors = all.filter(isLogError).length;
  setCount("logs", all.length, errors);
  renderLogsSources();
  const times = rows.length ? [rows[0].timestamp, rows[rows.length - 1].timestamp] : null;
  const own = ownSource();
  logsGuideText.innerHTML = guideHTML([
    times ? "<b>" + escapeHTML(formatClock(times[0], true)) + " → " + escapeHTML(formatClock(times[1], true)) + "</b>" : "",
    formatCount(rows.length) + " shown",
    own ? (ownLogs.entries.length >= OWN_LOGS_MAX ? "newest " + formatCount(OWN_LOGS_MAX) + " kept" : "")
      : !reviewActive() && logs.entries.length >= LOGS_MAX ? "newest " + formatCount(LOGS_MAX) + " kept" : "",
    !own && !reviewActive() && logs.dropped ? '<span title="The capture fell behind and skipped lines">' + plural(logs.dropped, "line dropped by the capture", "lines dropped by the capture") + "</span>" : ""
  ]);
  logsMutedButton.hidden = own || reviewActive() || !(logs.muted || logs.mutes.length);
  logsMutedButton.textContent = plural(logs.muted, "line not captured", "lines not captured");
  logsGuideLive.innerHTML = guideHTML([own ? "SimTool's own log" : inspector.attachedApp ? escapeHTML(inspector.attachedApp) : ""], liveTag(logs.follow ? "following" : "capturing"));
}

// Follow keeps the newest line in view while the list sits at its end. Scrolling
// up to read turns it off — new lines then wait under a "N new lines" button —
// and scrolling back to the end turns it on again, as in Console.app.
function setLogsFollow(on) {
  if (logs.follow === on) return;
  logs.follow = on;
  logsFollow.setAttribute("aria-pressed", String(on));
  if (on) { logs.unseen = 0; logsNew.hidden = true; }
  renderLogs();
}
logsFollow.addEventListener("click", () => {
  setLogsFollow(!logs.follow);
  if (logs.follow) logsList.scrollToEnd();
});
logsView.list.addEventListener("scroll", () => {
  const atBottom = logsList.atBottom();
  if (atBottom) { logs.unseen = 0; logsNew.hidden = true; }
  // Only a person scrolls the list away from its end; renders keep the position.
  if (atBottom !== logs.follow && logsView.list.scrollHeight > logsView.list.clientHeight) setLogsFollow(atBottom);
}, { passive: true });
logsNew.addEventListener("click", () => { logsList.scrollToEnd(); setLogsFollow(true); });
logsClear.addEventListener("click", () => {
  const shown = ownSource() ? ownLogs : logs;
  const previous = shown.cleared;
  const last = shown.entries[shown.entries.length - 1];
  shown.cleared = last ? last.sequence + 1 : 0;
  logsList.select(null);
  renderLogs();
  toast("Log list cleared", { icon: "trash", duration: 5000, action: { label: "Undo", run: () => { shown.cleared = previous; renderLogs(); } } });
});

function logRowMenu(entry, row) {
  const selection = selectionInside(logsView.list).replace(/\s+/g, " ").trim();
  const items = [
    { icon: "copy", label: "Copy line", run: () => copyText(logLine(entry), "Line copied") },
    { icon: "copy", label: "Copy message", run: () => copyText(entry.message || "", "Message copied") }
  ];
  if (selection) {
    const short = selection.length > 40 ? selection.slice(0, 39) + "…" : selection;
    items.push("-",
      { icon: "copy", label: "Copy selection", run: () => copyText(selection, "Selection copied") },
      { icon: "filter", label: "Show only “" + short + "”", run: () => logsFilter.addChip("include", selection) },
      { icon: "close", label: "Hide “" + short + "”", run: () => logsFilter.addChip("exclude", selection) });
  } else if (entry.subsystem) {
    items.push("-",
      { icon: "filter", label: "Show only " + entry.subsystem, run: () => logsFilter.addChip("include", entry.subsystem.toLowerCase(), "subsystem") },
      { icon: "close", label: "Hide " + entry.subsystem, run: () => logsFilter.addChip("exclude", entry.subsystem.toLowerCase(), "subsystem") });
  }
  // Hiding keeps the lines; not capturing them leaves the buffers to the rest.
  if (!ownSource() && !reviewActive() && entry.source !== "simtool") {
    const mutes = [];
    if (selection) mutes.push({ contains: selection });
    if (entry.category) mutes.push({ subsystem: entry.subsystem || undefined, category: entry.category });
    if (entry.subsystem) mutes.push({ subsystem: entry.subsystem });
    if (mutes.length) {
      items.push("-");
      for (const rule of mutes) items.push({ icon: "stop", label: "Don't capture " + (rule.contains ? "lines with " : "") + logMuteLabel(rule), run: () => muteLogs(rule) });
    }
  }
  return items;
}

// ---- Lines the capture does not keep ----

// Stops capturing lines like `rule`: the server leaves them out as they come
// and lets go of the ones it holds, so the buffers keep the rest.
async function muteLogs(rule) {
  try {
    const mute = await apiJSON("api/v1/logs/mutes", { method: "POST", body: JSON.stringify(rule), headers: { "X-SimTool-Source": "viewer" } });
    if (!logs.mutes.some((known) => known.id === mute.id)) logs.mutes.push(mute);
    forgetMutedLines([mute]);
    toast("Lines like these are no longer captured", { icon: "stop", duration: 6000, action: { label: "Capture again", run: () => unmuteLogs(mute) } });
  } catch (error) {
    toast("Could not stop capturing them: " + error.message, { error: true });
  }
}

async function unmuteLogs(mute) {
  try {
    const payload = await apiJSON("api/v1/logs/mutes/" + encodeURIComponent(mute.id), { method: "DELETE", headers: { "X-SimTool-Source": "viewer" } });
    logs.mutes = payload.mutes;
    logs.muted = payload.mutedCount;
    renderLogs();
    toast("Captured again from now on", { icon: "play" });
  } catch (error) {
    toast("Could not capture them again: " + error.message, { error: true });
  }
}

// The lines a mute covers leave the list: the server no longer has them either.
function forgetMutedLines(mutes) {
  if (!mutes.length) return;
  const muted = (entry) => mutes.some((mute) => logMuteMatches(mute, entry));
  const before = logs.entries.length;
  logs.entries = logs.entries.filter((entry) => !muted(entry));
  if (logs.selected && muted(logs.selected)) logsList.select(null);
  // The new lines waiting below were mostly the ones that went.
  logs.unseen = Math.max(0, logs.unseen - (before - logs.entries.length));
  if (!logs.unseen) logsNew.hidden = true;
  else logsNew.innerHTML = icon("follow", "ic-sm") + plural(logs.unseen, "new line", "new lines");
  renderSoon(renderLogs);
}

// The mutes, each with what it kept out: one set here is taken back from the
// menu; the config's stay while the config has them.
async function openLogMutesMenu(button) {
  let payload;
  try {
    payload = await apiJSON("api/v1/logs/mutes");
  } catch (error) {
    toast("Could not read the mutes: " + error.message, { error: true });
    return;
  }
  logs.mutes = payload.mutes;
  logs.muted = payload.mutedCount;
  renderLogs();
  // The count goes first: a long rule is cut at the menu's edge.
  const items = [{ caption: "Not captured — pick one to capture it again" }];
  for (const mute of payload.mutes) {
    const label = formatCount(mute.mutedCount) + " · " + logMuteLabel(mute);
    items.push(mute.source === "config"
      ? { icon: "note", label: label + " (in the config)", disabled: true }
      : { icon: "play", label, run: () => unmuteLogs(mute) });
  }
  if (payload.mutes.length) {
    items.push("-", { icon: "copy", label: "Copy as config", run: () => copyText(logMutesYaml(payload.mutes), "Copied — paste it into .simtool/config.local.yml") });
  }
  openMenuAt(button, items);
}

logsMutedButton.addEventListener("click", () => openLogMutesMenu(logsMutedButton));

function renderLogDetail() {
  const entry = logs.selected;
  showDetail(logsView.panel, !!entry);
  if (!entry) return;
  const level = logLevel(entry);
  logsView.detail.innerHTML =
    '<div class="dhead"><span class="lv lv-' + level.toLowerCase() + '">' + level + "</span>" +
      '<span class="dtitle" translate="no">' + escapeHTML([entry.subsystem, entry.category].filter(Boolean).join(" · ") || entry.process || "(no subsystem)") + "</span>" +
      '<div class="dactions"><button class="btn btn-sm" type="button" data-act="copy">' + icon("copy", "ic-sm") + "Copy message</button>" +
      '<button class="tb-btn" type="button" data-act="close" aria-label="Close the details">' + icon("close") + "</button></div></div>" +
    '<div class="dmeta"><span>' + escapeHTML(formatClock(entry.timestamp, true)) + " local</span>" +
      (entry.process ? "<span>" + escapeHTML(entry.process) + "</span>" : "") +
      "<span>" + escapeHTML(entry.source === "stdout" ? "stdout" : entry.source === "simtool" ? "SimTool" : "OSLog") + "</span>" +
      (entry.launchId != null && launchesById[entry.launchId] ? "<span>pid " + escapeHTML(launchesById[entry.launchId].pid) + "</span>" : "") + "</div>" +
    '<div class="dbody"><pre class="code" translate="no">' + escapeHTML(entry.message || "") + "</pre></div>";
}

logsView.detail.addEventListener("click", (event) => {
  const action = event.target.closest("[data-act]");
  if (!action || !logs.selected) return;
  if (action.dataset.act === "copy") copyText(logs.selected.message || "", "Message copied");
  if (action.dataset.act === "close") { logsList.select(null); logsList.focus(); }
});

// ---- Capture, and lines pushed or polled ----

async function startLogsCapture() {
  const app = inspector.attachedApp;
  // Capture only ever starts scoped to an app: an unscoped capture streams OSLog
  // for the whole simulator, which drowns the viewer in unrelated system noise.
  if (!app) return;
  try {
    await api("api/v1/logs/capture", { method: "POST", body: JSON.stringify({ app }) });
    logs.captureStarted = true;
    logs.status = "Capturing " + app + "'s OSLog.";
  } catch (error) {
    logs.status = "Log capture failed: " + error.message;
    throw error;
  }
}

// The server captures once a viewer asks, and a restarted server must be asked
// again; the stream and the poll share one request in flight.
let logsCaptureRequest = null;
function ensureLogsCapture() {
  // A physical device's logs are not captured: simctl reads a simulator's.
  if (logs.captureStarted || !inspector.attachedApp || deviceInfo.physical) return Promise.resolve();
  if (!logsCaptureRequest) logsCaptureRequest = startLogsCapture().finally(() => { logsCaptureRequest = null; });
  return logsCaptureRequest;
}

// Adds the lines after the cursor; returns how many were new.
function takeLogLines(entries) {
  const fresh = linesAfter(entries, logs.cursor);
  if (!fresh.length) return 0;
  logs.cursor = fresh[fresh.length - 1].sequence;
  // In place: on the stream lines come one at a time.
  logs.entries.push(...fresh);
  if (logs.entries.length > LOGS_MAX) logs.entries.splice(0, logs.entries.length - LOGS_MAX);
  if (!ownSource() && !(logs.follow && logsList.atBottom())) {
    logs.unseen += fresh.length;
    logsNew.hidden = false;
    logsNew.innerHTML = icon("follow", "ic-sm") + plural(logs.unseen, "new line", "new lines");
  }
  return fresh.length;
}

// `cleared`: a capture restarted with other settings emptied the server's lines.
function applyLogsTopic(payload, reset) {
  if (reset || payload.cleared) { logs.entries = []; logs.unseen = 0; logsNew.hidden = true; }
  if (reset) logs.cursor = null;
  if (payload.removedLaunch != null) logs.entries = logs.entries.filter((entry) => String(entry.launchId) !== String(payload.removedLaunch));
  if (payload.droppedCount != null) logs.dropped = payload.droppedCount;
  if (payload.mutedCount != null) logs.muted = payload.mutedCount;
  if (payload.mutes) { logs.mutes = payload.mutes; forgetMutedLines(payload.mutes); }
  if (payload.entries) takeLogLines(payload.entries);
  renderSoon(renderLogs);
}

async function pollLogs() {
  await ensureLogsCapture();
  if (!logs.captureStarted) return;
  await loadLaunches();
  const since = logs.cursor == null ? "" : "&since=" + logs.cursor;
  const payload = await apiJSON("api/v1/logs/capture?limit=500" + since);
  logs.dropped = payload.droppedCount || 0;
  logs.muted = payload.mutedCount || 0;
  const added = takeLogLines(payload.entries || []);
  if (payload.cursor != null) logs.cursor = Math.max(logs.cursor ?? -1, payload.cursor);
  if (added || inspector.tab === "logs") renderLogs();
}

tabHandlers.logs = { show() { renderLogs(); refreshInspector("logs"); refreshInspector("simtoolLogs"); ensureLogsCapture().catch(() => renderLogs()); } };

// SimTool's own lines after the cursor, from the stream or a poll.
function takeOwnLines(entries) {
  const fresh = linesAfter(entries, ownLogs.cursor);
  if (!fresh.length) return 0;
  ownLogs.cursor = fresh[fresh.length - 1].sequence;
  ownLogs.entries.push(...fresh);
  if (ownLogs.entries.length > OWN_LOGS_MAX) ownLogs.entries.splice(0, ownLogs.entries.length - OWN_LOGS_MAX);
  if (ownSource() && !(logs.follow && logsList.atBottom())) {
    logs.unseen += fresh.length;
    logsNew.hidden = false;
    logsNew.innerHTML = icon("follow", "ic-sm") + plural(logs.unseen, "new line", "new lines");
  }
  return fresh.length;
}

function applySimtoolLogsTopic(payload, reset) {
  if (reset) { ownLogs.entries = []; ownLogs.cursor = null; }
  if (payload.droppedCount != null) ownLogs.dropped = payload.droppedCount;
  if (payload.entries) takeOwnLines(payload.entries);
  renderSoon(renderLogs);
}

async function pollSimtoolLogs() {
  const since = ownLogs.cursor == null ? "" : "&since=" + ownLogs.cursor;
  const payload = await apiJSON("api/v1/logs/simtool?limit=500" + since);
  ownLogs.dropped = payload.droppedCount || 0;
  if (takeOwnLines(payload.entries || []) || (inspector.tab === "logs" && ownSource())) renderLogs();
}

function resetLogs() {
  logs.entries = [];
  logs.cursor = null;
  logs.captureStarted = false;
  logs.cleared = 0;
  ownLogs.entries = [];
  ownLogs.cursor = null;
  ownLogs.cleared = 0;
  logsList.select(null);
  renderLogs();
}
