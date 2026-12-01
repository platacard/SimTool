// Performance recordings: a snapshot of the device's performance, saved by the server in
// the project, and two of them compared later — a screen with an effect on and off.
// The Live view (performance.js) records; the Recordings view lists, opens and compares.
// Nothing here polls: the list is fetched when the view opens and after a save or a delete.

const PERF_SOURCE = { "X-SimTool-Source": "viewer" };
const PERF_RECORDINGS_URL = "api/v1/performance/recordings";

const perfRec = {
  view: stored("perf.view", "live") === "recordings" ? "recordings" : "live",
  mode: "list",          // list | open | compare
  list: null,            // the recordings, newest first; null before the first answer
  error: "",
  picked: [],            // ids picked for comparison, oldest pick first
  openId: null,
  openData: null,        // { rec, samples, marks, span } — samples on the recording's own time axis
  cmp: null,             // { a, b } of the same shape
  swapped: false,
  loading: false,        // a recording is on its way
  busy: false,           // a record or a stop is on its way
  hover: null,           // seconds since the recording's start that a pointer or the arrows point at
  token: 0               // a newer open or compare drops the answer of an older
};

function perfIsLive() {
  return perfRec.view === "live";
}

// ---- The toolbar: Live | Recordings, Record / Stop ----

const perfViewControl = segmented("Performance view", [["live", "Live"], ["recordings", "Recordings"]], () => perfRec.view, (value) => setPerfView(value));
const perfRecordButton = el("button", { class: "btn btn-sm", type: "button" });
const perfRecordInput = el("input", { type: "text", maxlength: "60", "aria-label": "Recording name", autocomplete: "off", spellcheck: "false" });
const perfRecordForm = el("form", { class: "perf-mark-form", hidden: true }, perfRecordInput,
  el("button", { class: "btn btn-sm btn-primary", type: "submit", text: "Start" }),
  el("button", { class: "tb-btn", type: "button", "aria-label": "Cancel the recording", html: icon("close"), onclick: () => closePerfRecordForm(true) }));
perfToolTop.append(perfViewControl, perfRecordButton, perfRecordForm);

function perfRecordingElapsed() {
  return perf.recording ? Date.now() / 1000 + perf.offset - perf.recording.startedAt : 0;
}

function renderPerfRecordControls() {
  const physical = (!perf.data || perf.data.supported !== false) && deviceInfo.physical;
  const recording = perf.recording;
  if (recording && !perfRecordForm.hidden) closePerfRecordForm(false);
  perfRecordButton.hidden = !physical || !perfRecordForm.hidden;
  perfRecordButton.disabled = perfRec.busy;
  perfRecordButton.classList.toggle("btn-danger", !!recording);
  if (recording) {
    perfRecordButton.innerHTML = '<i class="perf-rec-dot"></i>Stop · <span class="perf-rec-time">' + perfElapsed(perfRecordingElapsed()) + "</span>";
    perfRecordButton.dataset.tip = "Stop and save “" + recording.name + "”";
    perfRecordButton.setAttribute("aria-label", "Stop recording “" + recording.name + "”");
  } else {
    perfRecordButton.innerHTML = icon("record") + "Record";
    perfRecordButton.dataset.tip = "Record the device's performance until you stop, to compare it with another recording later";
    perfRecordButton.removeAttribute("aria-label");
  }
}

setInterval(() => {
  const time = perf.recording && !document.hidden ? perfRecordButton.querySelector(".perf-rec-time") : null;
  if (time) time.textContent = perfElapsed(perfRecordingElapsed());
}, 1000);

function openPerfRecordForm() {
  perfRecordInput.value = perfRecordingName(perfRec.list);
  perfRecordForm.hidden = false;
  renderPerfRecordControls();
  perfRecordInput.focus();
  perfRecordInput.select();
  if (!perfRec.list) loadPerfRecordings();
}

function closePerfRecordForm(refocus) {
  perfRecordForm.hidden = true;
  renderPerfRecordControls();
  if (refocus) perfRecordButton.focus();
}

perfRecordButton.addEventListener("click", () => (perf.recording ? stopPerfRecording() : openPerfRecordForm()));
perfRecordInput.addEventListener("keydown", (event) => { if (event.key === "Escape") { event.stopPropagation(); closePerfRecordForm(true); } });
perfRecordForm.addEventListener("submit", (event) => {
  event.preventDefault();
  const name = perfRecordInput.value.trim() || perfRecordingName(perfRec.list);
  closePerfRecordForm(true);
  startPerfRecording(name);
});

async function startPerfRecording(name) {
  if (perfRec.busy) return;
  perfRec.busy = true;
  renderPerfRecordControls();
  try {
    const answer = await apiJSON("api/v1/performance/recording", { method: "POST", body: JSON.stringify({ name }), headers: PERF_SOURCE });
    perf.recording = answer.recording || null;
    if (perf.recording) toast("Recording “" + perf.recording.name + "”", { icon: "record" });
  } catch (error) {
    fail("Could not start the recording", error);
    if (perfIsLive()) poller.poke("performance");
  } finally {
    perfRec.busy = false;
    renderPerformance();
  }
}

async function stopPerfRecording() {
  if (perfRec.busy) return;
  perfRec.busy = true;
  renderPerfRecordControls();
  try {
    const answer = await apiJSON("api/v1/performance/recording/stop", { method: "POST", headers: PERF_SOURCE });
    perf.recording = null;
    const saved = answer.recording;
    if (saved) {
      perfRec.list = [saved].concat((perfRec.list || []).filter((other) => other.id !== saved.id));
      toast("Saved “" + saved.name + "”", { icon: "download" });
    }
    loadPerfRecordings();
  } catch (error) {
    fail("Could not stop the recording", error);
    if (perfIsLive()) poller.poke("performance");
  } finally {
    perfRec.busy = false;
    renderPerformance();
  }
}

// ---- Which view is shown ----

function setPerfView(view) {
  perfRec.view = view === "recordings" ? "recordings" : "live";
  store("perf.view", perfRec.view);
  perf.hover = null;
  perf.frozenEnd = null;
  perfRec.hover = null;
  applyPerfView();
  renderPerformance();
  perfShowTab();
}

function applyPerfView() {
  const live = perfIsLive();
  perfLiveBody.hidden = !live;
  perfRecBody.hidden = live;
  perfLiveControls.hidden = !live;
  perfViewControl.sync();
}

// The tab came into view: Live reads the device, Recordings read the project's list.
function perfShowTab() {
  if (perfIsLive()) { poller.poke("performance"); return; }
  renderPerfRecordings();
  loadPerfRecordings();
}

function perfHideTab() {
  perfRec.hover = null;
}

// ---- The list ----

async function loadPerfRecordings() {
  try {
    const answer = await apiJSON(PERF_RECORDINGS_URL);
    perfRec.list = Array.isArray(answer.recordings) ? answer.recordings : [];
    perfRec.error = "";
    const ids = new Set(perfRec.list.map((recording) => recording.id));
    perfRec.picked = perfRec.picked.filter((id) => ids.has(id));
    if (perfRec.mode === "open" && !ids.has(perfRec.openId)) perfRec.mode = "list";
    if (perfRec.mode === "compare" && !(perfRec.cmp && ids.has(perfRec.cmp.a.rec.id) && ids.has(perfRec.cmp.b.rec.id))) perfRec.mode = "list";
  } catch (error) {
    perfRec.error = error && error.message ? error.message : String(error);
  }
  renderPerfRecordings();
}

const perfRecBar = el("div", { class: "perf-rec-bar" });
const perfRecItems = el("div", { class: "perf-rec-items", role: "list", "aria-label": "Recordings" });
const perfRecListBox = el("div", { class: "perf-rec-listbox" }, perfRecBar, perfRecItems);

const perfRecHead = el("div", { class: "perf-rec-head" });
const perfRecNotes = el("div", { class: "perf-rec-notes" });
const perfRecTables = el("div", { class: "perf-rec-tables" });
const perfRecReadout = el("div", { class: "perf-readout", "aria-live": "off" });
const perfRecChartsOpen = el("div", { class: "perf-charts" });
const perfRecChartsCmp = el("div", { class: "perf-charts" });
const perfRecDetail = el("div", { class: "perf-rec-detail", hidden: true }, perfRecHead, perfRecNotes, perfRecTables, perfRecReadout, perfRecChartsOpen, perfRecChartsCmp);
const perfRecBody = el("div", { class: "perf-body perf-rec-body", hidden: true }, perfRecListBox, perfRecDetail);
perfPanel.append(perfRecBody);

function perfStat(recording, key, stat) {
  const stats = recording.summary && recording.summary[key];
  return stats ? perfNumber(stats[stat]) : null;
}

function perfRecordingBadges(recording) {
  const badges = [];
  if (recording.device && recording.device.transport === "wired") badges.push(["cable", "Recorded over cable: the device was charging"]);
  if (recording.picturePaused) badges.push(["picture off", "The device's picture was paused while recording"]);
  return badges.map(([text, title]) => '<span class="perf-rec-badge" title="' + escapeHTML(title) + '">' + text + "</span>").join("");
}

function perfRecordingDevice(recording) {
  const device = recording.device || {};
  return [device.name || device.model, device.osVersion].filter(Boolean).join(" · ");
}

function perfRecordingRowHTML(recording) {
  const id = escapeHTML(recording.id);
  const name = escapeHTML(recording.name || recording.id);
  const meta = [formatDayTime(recording.startedAt * 1000), perfElapsed(perfRecordingSeconds(recording))];
  const device = perfRecordingDevice(recording);
  const number = (label, key, digits, suffix) => {
    const value = perfStat(recording, key, "avg");
    return value == null ? "" : "<span>" + label + " <b>" + fixed(value, digits) + (suffix || "") + "</b></span>";
  };
  const button = (act, text, label) => '<button type="button" class="btn btn-sm' + (act === "delete" ? " btn-danger" : "") + '" data-act="' + act + '" data-id="' + id + '" aria-label="' + escapeHTML(label + " “" + (recording.name || recording.id) + "”") + '">' + text + "</button>";
  return '<div class="perf-rec-row" role="listitem" data-id="' + id + '">' +
    '<input type="checkbox" class="perf-rec-pick" data-act="pick" data-id="' + id + '" aria-label="Compare “' + name + '”">' +
    '<div class="perf-rec-main"><b class="perf-rec-name">' + name + "</b>" +
    '<div class="perf-rec-meta">' + escapeHTML(meta.join(" · ")) + (device ? " · " + escapeHTML(device) : "") + (recording.app ? ' · <span translate="no">' + escapeHTML(recording.app) + "</span>" : "") + " " + perfRecordingBadges(recording) + "</div></div>" +
    '<div class="perf-rec-nums">' + number("fps", "fps", 0) + number("GPU", "gpu", 0, "%") + number("CPU", "cpu", 0, "%") + number("energy", "appEnergy", 1) + "</div>" +
    '<div class="perf-rec-actions">' + button("open", "Open", "Open") + button("download", "Download JSON", "Download JSON of") + button("delete", "Delete", "Delete") + "</div></div>";
}

function renderPerfRecordings() {
  const list = perfRec.mode === "list";
  perfRecListBox.hidden = !list;
  perfRecDetail.hidden = list;
  if (list) renderPerfRecList(); else renderPerfRecDetail();
}

function renderPerfRecList() {
  if (perfRec.list == null) {
    perfRecBar.innerHTML = "";
    perfRecItems.innerHTML = perfRec.error
      ? '<div class="callout err">' + icon("warn") + "<div>Could not load the recordings: " + escapeHTML(perfRec.error) + ' <button type="button" class="btn btn-sm" data-act="reload">Retry</button></div></div>'
      : '<p class="muted small">Loading the recordings…</p>';
    return;
  }
  if (!perfRec.list.length) {
    perfRecBar.innerHTML = "";
    perfRecItems.innerHTML = '<div class="empty">No recordings yet — Record on the Live view while the device runs what you want to measure.</div>';
    return;
  }
  perfRecItems.innerHTML = (perfRec.error ? '<div class="callout err">' + icon("warn") + "<div>Could not refresh the list: " + escapeHTML(perfRec.error) + "</div></div>" : "") + perfRec.list.map(perfRecordingRowHTML).join("");
  syncPerfPicks();
}

// Ticks and the compare bar follow the picks in place, so a checkbox keeps its focus.
function syncPerfPicks() {
  for (const box of perfRecItems.querySelectorAll(".perf-rec-pick")) box.checked = perfRec.picked.includes(box.dataset.id);
  const byId = (id) => (perfRec.list || []).find((recording) => recording.id === id);
  const count = perfRec.picked.length;
  if (!perfRec.list || !perfRec.list.length) { perfRecBar.innerHTML = ""; return; }
  if (count === 2) {
    const [a, b] = perfCompareOrder(byId(perfRec.picked[0]), byId(perfRec.picked[1]));
    perfRecBar.innerHTML = '<button type="button" class="btn btn-sm btn-primary" data-act="compare">Compare</button><span class="muted small">A <b>' + escapeHTML(a.name) + "</b> (older) with B <b>" + escapeHTML(b.name) + "</b> (newer)</span>";
  } else {
    perfRecBar.innerHTML = '<span class="muted small">' + (count === 1 ? "Pick one more recording to compare it with." : "Tick two recordings to compare them.") + "</span>";
  }
}

perfRecBody.addEventListener("change", (event) => {
  const box = event.target.closest && event.target.closest('[data-act="pick"]');
  if (!box) return;
  perfRec.picked = perfPickTwo(perfRec.picked, box.dataset.id);
  syncPerfPicks();
});

perfRecBody.addEventListener("click", (event) => {
  const target = event.target.closest && event.target.closest("[data-act]");
  if (!target || target.dataset.act === "pick") return;
  const id = target.dataset.id;
  switch (target.dataset.act) {
    case "open": openPerfRecording(id); break;
    case "download": downloadPerfRecording(id); break;
    case "delete": deletePerfRecording(id); break;
    case "compare": comparePerfRecordings(); break;
    case "swap": perfRec.swapped = !perfRec.swapped; perfRec.hover = null; renderPerfRecDetail(); break;
    case "reload": loadPerfRecordings(); break;
    case "back": perfRec.mode = "list"; perfRec.hover = null; renderPerfRecordings(); break;
  }
});

// ---- Open, download, delete ----

const perfFullCache = new Map();

async function perfFullRecording(id) {
  if (perfFullCache.has(id)) return perfFullCache.get(id);
  const rec = await apiJSON(PERF_RECORDINGS_URL + "/" + encodeURIComponent(id));
  perfFullCache.set(id, rec);
  return rec;
}

// A recording ready to draw: samples and marks on its own clock, which begins at its start.
function perfRecordingData(rec) {
  const samples = perfRelativeSamples(rec.samples, rec.startedAt);
  const last = samples.length ? samples[samples.length - 1].time : 0;
  return { rec, samples, marks: perfRelativeMarks(rec.marks, rec.startedAt), span: Math.max(perfRecordingSeconds(rec), last, 1) };
}

async function openPerfRecording(id) {
  const token = ++perfRec.token;
  perfRec.mode = "open";
  perfRec.openId = id;
  perfRec.openData = null;
  perfRec.loading = true;
  perfRec.hover = null;
  renderPerfRecordings();
  try {
    const rec = await perfFullRecording(id);
    if (token !== perfRec.token) return;
    perfRec.openData = perfRecordingData(rec);
  } catch (error) {
    if (token !== perfRec.token) return;
    fail("Could not open the recording", error);
    perfRec.mode = "list";
  }
  perfRec.loading = false;
  renderPerfRecordings();
}

async function comparePerfRecordings() {
  if (perfRec.picked.length !== 2) return;
  const token = ++perfRec.token;
  const ids = perfRec.picked.slice();
  perfRec.mode = "compare";
  perfRec.cmp = null;
  perfRec.swapped = false;
  perfRec.loading = true;
  perfRec.hover = null;
  renderPerfRecordings();
  try {
    const [first, second] = await Promise.all(ids.map(perfFullRecording));
    if (token !== perfRec.token) return;
    const [a, b] = perfCompareOrder(first, second);
    perfRec.cmp = { a: perfRecordingData(a), b: perfRecordingData(b) };
  } catch (error) {
    if (token !== perfRec.token) return;
    fail("Could not open the recordings", error);
    perfRec.mode = "list";
  }
  perfRec.loading = false;
  renderPerfRecordings();
}

async function downloadPerfRecording(id) {
  try {
    const rec = await perfFullRecording(id);
    const url = URL.createObjectURL(new Blob([JSON.stringify(rec, null, 2)], { type: "application/json" }));
    const name = perfRecordingFileName(rec);
    saveFile(url, name);
    setTimeout(() => URL.revokeObjectURL(url), 1000);
    toast("Saved " + name, { icon: "download" });
  } catch (error) { fail("Could not download the recording", error); }
}

async function deletePerfRecording(id) {
  const recording = (perfRec.list || []).find((other) => other.id === id) || (perfRec.openData && perfRec.openData.rec.id === id ? perfRec.openData.rec : null);
  const name = recording ? recording.name : id;
  if (!(await confirmDestructive("Delete this recording?", "“" + name + "” is deleted from this project's performance recordings, for everyone using it.", "Delete"))) return;
  try {
    await apiJSON(PERF_RECORDINGS_URL + "/" + encodeURIComponent(id), { method: "DELETE", headers: PERF_SOURCE });
    perfFullCache.delete(id);
    perfRec.picked = perfRec.picked.filter((other) => other !== id);
    if (perfRec.list) perfRec.list = perfRec.list.filter((other) => other.id !== id);
    if (perfRec.mode !== "list") perfRec.mode = "list";
    toast("Deleted “" + name + "”", { icon: "trash" });
    renderPerfRecordings();
    loadPerfRecordings();
  } catch (error) { fail("Could not delete the recording", error); }
}

// ---- Tables ----

const PERF_STAT_ROWS = [["Frames per second", "fps", 1], ["GPU %", "gpu", 1], ["Device CPU %", "cpu", 1], ["App CPU %", "appCPU", 1], ["App energy impact", "appEnergy", 1], ["App memory MB", "appMemoryMB", 0]];

function perfStatsTableHTML(summary, caption) {
  const cols = ["avg", "p5", "p50", "p95", "min", "max"];
  return '<table class="perf-summary"><caption>' + escapeHTML(caption) + '</caption><thead><tr><th scope="col">Metric</th>' + cols.map((c) => '<th scope="col">' + c + "</th>").join("") + "</tr></thead><tbody>" +
    PERF_STAT_ROWS.map(([label, key, digits]) => {
      const stats = summary && summary[key];
      return '<tr><th scope="row">' + escapeHTML(label) + "</th>" + (stats ? cols.map((c) => "<td>" + fixed(perfNumber(stats[c]), digits) + "</td>").join("") : '<td colspan="6" class="muted">no data</td>') + "</tr>";
    }).join("") + "</tbody></table>";
}

function perfSegmentsTableHTML(rec) {
  const segments = rec.segments || [];
  if (segments.length < 2) return "";
  const avg = (segment, key, digits) => "<td>" + fixed(segment.summary && segment.summary[key] ? perfNumber(segment.summary[key].avg) : null, digits) + "</td>";
  return '<table class="perf-summary"><caption>Segments (split at each mark)</caption><thead><tr><th scope="col">Segment</th><th scope="col">from</th><th scope="col">length</th><th scope="col">fps</th><th scope="col">GPU %</th><th scope="col">CPU %</th><th scope="col">energy</th></tr></thead><tbody>' +
    segments.map((segment) => "<tr><th scope=\"row\">" + escapeHTML(segment.label) + "</th><td>+" + perfElapsed(segment.start - rec.startedAt) + "</td><td>" + perfElapsed(segment.end - segment.start) + "</td>" +
      avg(segment, "fps", 1) + avg(segment, "gpu", 1) + avg(segment, "cpu", 1) + avg(segment, "appEnergy", 1) + "</tr>").join("") + "</tbody></table>";
}

const PERF_VERDICT_WORDS = { good: "better", bad: "worse", neutral: "about the same" };

function perfCompareTableHTML(rows, caption, names) {
  const cell = (row) => {
    const change = row.change;
    if (!change) return '<td colspan="2" class="muted">–</td>';
    const word = '<span class="sr-only"> (' + PERF_VERDICT_WORDS[change.verdict] + ")</span>";
    const cls = "perf-" + change.verdict;
    return '<td class="' + cls + '">' + perfSigned(change.delta, row.digits) + word + '</td><td class="' + cls + '">' + (change.pct == null ? "–" : perfSigned(change.pct, 0) + "%") + "</td>";
  };
  return '<table class="perf-summary perf-compare"><caption>' + escapeHTML(caption) + '</caption><thead><tr><th scope="col">Metric</th><th scope="col" title="' + escapeHTML(names[0]) + '">A</th><th scope="col" title="' + escapeHTML(names[1]) + '">B</th><th scope="col" title="B minus A">Δ</th><th scope="col" title="Change of B against A">Δ%</th></tr></thead><tbody>' +
    rows.map((row) => '<tr><th scope="row">' + escapeHTML(row.label) + ' <span class="muted">' + row.unit + "</span></th><td>" + fixed(row.a, row.digits) + "</td><td>" + fixed(row.b, row.digits) + "</td>" + cell(row) + "</tr>").join("") + "</tbody></table>";
}

// ---- The detail: one recording, or two ----

function perfRecordingTitleHTML(rec, tag) {
  const device = perfRecordingDevice(rec);
  return (tag ? '<span class="perf-rec-tag perf-rec-tag-' + tag.toLowerCase() + '">' + tag + "</span> " : "") + "<b>" + escapeHTML(rec.name) + '</b> <span class="muted small">' +
    escapeHTML([formatDayTime(rec.startedAt * 1000), perfElapsed(perfRecordingSeconds(rec)), device].filter(Boolean).join(" · ")) + (rec.app ? ' · <span translate="no">' + escapeHTML(rec.app) + "</span>" : "") + "</span> " + perfRecordingBadges(rec);
}

function renderPerfRecDetail() {
  const open = perfRec.mode === "open";
  const data = open ? perfRec.openData : perfRec.cmp;
  const back = '<button type="button" class="btn btn-sm" data-act="back" aria-label="Back to the recordings">' + icon("chev-r", "perf-back-ic") + "Recordings</button>";
  perfRecChartsOpen.hidden = !open;
  perfRecChartsCmp.hidden = open;
  if (!data) {
    perfRecHead.innerHTML = back + '<span class="muted small">Loading…</span>';
    perfRecNotes.innerHTML = perfRecTables.innerHTML = perfRecReadout.innerHTML = "";
    perfRecReadout.hidden = true;
    perfRecChartsOpen.hidden = perfRecChartsCmp.hidden = true;
    return;
  }
  perfRecReadout.hidden = false;
  if (open) {
    const rec = data.rec;
    perfRecHead.innerHTML = back + '<div class="perf-rec-title">' + perfRecordingTitleHTML(rec) + "</div>" +
      '<button type="button" class="btn btn-sm" data-act="download" data-id="' + escapeHTML(rec.id) + '">Download JSON</button>' +
      '<button type="button" class="btn btn-sm btn-danger" data-act="delete" data-id="' + escapeHTML(rec.id) + '">Delete</button>';
    perfRecNotes.innerHTML = rec.device && rec.device.transport === "wired" ? '<div class="callout warn">' + icon("warn") + "<div>Recorded over cable: the device was charging, and charging heats it — measure heat over Wi‑Fi.</div></div>" : "";
    perfRecTables.innerHTML = perfStatsTableHTML(rec.summary, "Whole recording") + perfSegmentsTableHTML(rec);
    perfRecChartsOpen.append(...perfOpenCharts().map((chart) => chart.node));
  } else {
    const [a, b] = perfRec.swapped ? [data.b, data.a] : [data.a, data.b];
    perfRec.pair = { a, b };
    perfRecHead.innerHTML = back + '<div class="perf-rec-title">' + perfRecordingTitleHTML(a.rec, "A") + '</div><div class="perf-rec-title">' + perfRecordingTitleHTML(b.rec, "B") + "</div>" +
      '<button type="button" class="btn btn-sm" data-act="swap" aria-label="Swap A and B">Swap A and B</button>';
    perfRecNotes.innerHTML = perfCompareNotes(a.rec, b.rec).map((note) => '<div class="callout warn">' + icon("warn") + "<div>" + escapeHTML(note) + "</div></div>").join("");
    perfRecTables.innerHTML = perfCompareHTML(a.rec, b.rec);
    perfRecChartsCmp.append(...perfCompareCharts().map((chart) => chart.node));
    for (const chart of perfCompareCharts()) {
      chart.legend.innerHTML = '<span><i style="background:var(--perf-cmp-a)"></i>A · ' + escapeHTML(a.rec.name) + '</span><span><i class="dash" style="--c:var(--perf-cmp-b)"></i>B · ' + escapeHTML(b.rec.name) + "</span>";
    }
  }
  renderPerfRecReadout();
  drawPerfRecordingCharts();
}

function perfCompareHTML(a, b) {
  const names = [a.name, b.name];
  let html = perfCompareTableHTML(perfCompareTable(a.summary, b.summary), "A against B — whole recordings", names);
  const match = perfMatchSegments(a.segments, b.segments);
  if (a.segments && b.segments && (a.segments.length > 1 || b.segments.length > 1)) {
    for (const pair of match.matched) html += perfCompareTableHTML(perfCompareTable(pair.a.summary, pair.b.summary, PERF_SEGMENT_ROWS), "Segment “" + pair.label + "”", names);
    const lonely = (side, segments) => (segments.length ? "<li>Only in " + side + ": " + segments.map((s) => "“" + escapeHTML(s.label) + "”").join(", ") + "</li>" : "");
    if (match.onlyA.length || match.onlyB.length) html += '<ul class="perf-rec-unmatched muted small">' + lonely("A", match.onlyA) + lonely("B", match.onlyB) + "</ul>";
  }
  return html;
}

// ---- Charts: the live charts' drawing over a recording's own clock ----

function perfRecChart(def, legendHTML) {
  const chart = Object.assign({}, def);
  chart.legend = el("span", { class: "perf-legend", html: legendHTML || "" });
  chart.canvas = el("canvas", { class: "perf-canvas", tabindex: "0", role: "img" });
  chart.node = el("section", { class: "perf-chart", "aria-label": chart.title }, el("div", { class: "perf-chart-head" }, el("h3", { text: chart.title }), chart.legend), chart.canvas);
  // The whole chart, its title too, points at a time: crossing from one chart to the next keeps it.
  chart.node.addEventListener("pointermove", (event) => setPerfRecHover(perfTimeAt(chart.canvas, event)));
  chart.node.addEventListener("pointerleave", () => setPerfRecHover(null));
  chart.canvas.addEventListener("keydown", (event) => {
    if (event.key === "Escape") { setPerfRecHover(null); return; }
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    event.preventDefault();
    const samples = perfRecPrimary();
    if (!samples.length) return;
    let index = 0;
    if (perfRec.hover != null) {
      const near = perfNearest(samples, perfRec.hover, Infinity);
      index = Math.min(samples.length - 1, Math.max(0, samples.indexOf(near) + (event.key === "ArrowRight" ? 1 : -1)));
    }
    setPerfRecHover(samples[index].time);
  });
  return chart;
}

let perfOpenChartSet = null, perfCompareChartSet = null;

function perfOpenCharts() {
  if (!perfOpenChartSet) perfOpenChartSet = PERF_CHARTS.map((def) => perfRecChart(def, def.series.map((s) => '<span><i style="background:var(' + s.color + ')"></i>' + escapeHTML(s.name) + "</span>").join("")));
  return perfOpenChartSet;
}

// One line per metric for A and for B: the device's own series, the energy as a total.
function perfCompareCharts() {
  if (!perfCompareChartSet) {
    perfCompareChartSet = PERF_CHARTS.map((def) => {
      const base = def.series[0];
      const pick = def.stacked ? PERF_PICK.energy : base.pick;
      const fmt = base.fmt || ((v) => fixed(v, 1));
      const series = [{ name: "A", data: "A", color: "--perf-cmp-a", pick, fmt }, { name: "B", data: "B", color: "--perf-cmp-b", pick, fmt, dash: true }];
      return perfRecChart(Object.assign({}, def, { stacked: false, auto: !!(def.stacked || def.auto), title: def.stacked ? "App energy impact (total)" : def.title, series }));
    });
  }
  return perfCompareChartSet;
}

// What the arrow keys walk over, and the readout's first row follows: the open recording, or A.
function perfRecPrimary() {
  if (perfRec.mode === "open") return perfRec.openData ? perfRec.openData.samples : [];
  return perfRec.pair ? perfRec.pair.a.samples : [];
}

function setPerfRecHover(t) {
  perfRec.hover = t;
  renderPerfRecReadout();
  drawPerfRecordingCharts();
}

function renderPerfRecReadout() {
  const at = perfRec.hover;
  const when = at == null ? null : "+" + perfElapsed(at);
  const read = (data, label) => {
    const near = at == null ? null : perfNearest(data.samples, at, perfMaxGap(data.rec.intervalSeconds));
    return perfReadoutHTML(near, label, when);
  };
  perfRecReadout.classList.toggle("multi", perfRec.mode === "compare");
  if (perfRec.mode === "open" && perfRec.openData) perfRecReadout.innerHTML = read(perfRec.openData, "At");
  else if (perfRec.mode === "compare" && perfRec.pair) {
    perfRecReadout.innerHTML = '<div class="perf-readout-row">' + read(perfRec.pair.a, "A") + '</div><div class="perf-readout-row">' + read(perfRec.pair.b, "B") + "</div>";
  } else perfRecReadout.innerHTML = "";
  holdPerfReadoutHeight(perfRecReadout);
}

function perfRecTicks(span) {
  const ticks = perfRelativeTicks(span);
  ticks.label = (t) => perfElapsed(t);
  return ticks;
}

function drawPerfRecordingCharts() {
  if (perfRecBody.hidden || perfRecDetail.hidden || !perfPanel.offsetParent) return;
  const colors = perfColors();
  if (perfRec.mode === "open" && perfRec.openData) {
    const { rec, samples, marks, span } = perfRec.openData;
    const charts = perfOpenCharts();
    const view = { colors, domain: { start: 0, end: span }, samples, maxGap: perfMaxGap(rec.intervalSeconds), timeTicks: perfRecTicks(span), marks, hover: perfRec.hover,
      label: (chart) => chart.what + ", over " + perfElapsed(span) + " of “" + rec.name + "”." };
    charts.forEach((chart, index) => drawPerfChart(chart, Object.assign({}, view, { first: index === 0, last: index === charts.length - 1 })));
  } else if (perfRec.mode === "compare" && perfRec.pair) {
    const { a, b } = perfRec.pair;
    const charts = perfCompareCharts();
    const span = Math.max(a.span, b.span);
    const marks = perfRelMarksOf(a, "--perf-cmp-a").concat(perfRelMarksOf(b, "--perf-cmp-b")).sort((m, n) => m.time - n.time);
    const view = { colors, domain: { start: 0, end: span }, samples: a.samples, data: { A: a.samples, B: b.samples }, scaleSamples: a.samples.concat(b.samples),
      maxGap: Math.max(perfMaxGap(a.rec.intervalSeconds), perfMaxGap(b.rec.intervalSeconds)), timeTicks: perfRecTicks(span), marks, hover: perfRec.hover,
      label: (chart) => chart.what + ", “" + a.rec.name + "” (A, solid) against “" + b.rec.name + "” (B, dashed), over " + perfElapsed(span) + "." };
    charts.forEach((chart, index) => drawPerfChart(chart, Object.assign({}, view, { first: index === 0, last: index === charts.length - 1 })));
  }
}

function perfRelMarksOf(data, color) {
  return data.marks.map((mark) => Object.assign({}, mark, { color }));
}

if (typeof ResizeObserver === "function") new ResizeObserver(() => drawPerfRecordingCharts()).observe(perfRecBody);

applyPerfView();
renderPerformance();
