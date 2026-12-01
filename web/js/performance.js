// Performance: what a physical device does over minutes — frame rate, GPU, CPU,
// the app's energy impact and memory — read by the server once a second from
// the device's Instruments hub once a person starts sampling, until they pause
// it. Polling this tab reads nothing by itself: it shows what was read.

const PERF_WINDOWS = [[300, "5 min"], [900, "15 min"], [1800, "30 min"]];
// What the viewer itself costs the device: its Instruments hub answering this tab, and the screen
// encoded for the viewer's picture (avconferenced also runs FaceTime's video, when a call is on).
const PERF_OWN_COST = {
  DTServiceHub: ["measurement", "The device's Instruments hub, working for this tab"],
  sysmond: ["measurement", "The device's system monitor, sampling for this tab"],
  avconferenced: ["video", "Encodes the device's screen for the viewer's picture"]
};
const PERF_PAD = { left: 40, right: 8, top: 6 };
const PERF_PLOT_HEIGHT = 96;
const PERF_AXIS_HEIGHT = 18;

const perf = {
  data: null,                              // the last response, without its samples
  held: { samples: [], marks: [], seq: 0 },
  offset: 0,                               // the server's clock minus the browser's, seconds
  window: (() => { const value = stored("perf.window", 300); return PERF_WINDOWS.some(([seconds]) => seconds === value) ? value : 300; })(),
  hover: null,                             // the time a pointer or the arrow keys point at
  frozenEnd: null,                         // the window's end while a pointer is on the charts
  epoch: 0,                                // a clear starts a new one; an answer of the old is dropped
  colors: null,
  picturePaused: false,                    // the device's picture is paused, as the server says
  pictureBusy: false,                      // a pause or a resume is on its way
  recording: null                          // { id, name, startedAt } while the server records
};

const perfPanel = $("panel-performance");

const perfStatus = el("span", { class: "perf-status small", role: "status" });
const perfWindowControl = segmented("Time window", PERF_WINDOWS.map(([seconds, label]) => [String(seconds), label]), () => String(perf.window), (value) => {
  perf.window = Number(value);
  store("perf.window", perf.window);
  renderPerformance();
});
const perfExport = el("button", { class: "btn btn-sm", type: "button", "data-tip": "Save every sample as a CSV file", html: icon("download") + "Export CSV" });
const perfClear = el("button", { class: "tb-btn", type: "button", "aria-label": "Clear the samples and marks", "data-tip": "Clear the samples and marks", html: icon("trash") });
const PERF_PICTURE_TIP = "Pause the picture: the device stops capturing and encoding its screen — which takes its camera and microphone from apps and costs it about three quarters of a core. Every viewer keeps the last frame; touches still reach the device.";
// Under the device, right of the keyboard: a physical device's only (viewer.css hides it for a simulator).
const perfPicture = $("pictureButton");
const PERF_START_TIP = "Start reading the device, once a second, until you pause it — this tab open or not. Reading costs the device a few percent of a core.";
const perfSampling = el("button", { class: "btn btn-sm", type: "button", "data-tip": PERF_START_TIP, html: icon("play") + "Start" });

const perfBanners = el("div", { class: "perf-banners" });
const perfEmpty = el("div", { class: "empty", hidden: true });
const perfReadout = el("div", { class: "perf-readout", "aria-live": "off" });

// What each chart shows. Colours are tokens (viewer.css), resolved for the canvas at draw time.
const PERF_CHARTS = [
  { id: "fps", title: "Frames per second", what: "Frames Core Animation put on screen, whole device", min: 0, max: () => 120, ticks: [0, 30, 60, 90, 120],
    series: [{ name: "fps", color: "--perf-fps", pick: PERF_PICK.fps, fmt: (v) => fixed(v, 0) }] },
  { id: "gpu", title: "GPU utilization %", what: "GPU utilization, device and renderer", min: 0, max: () => 100, ticks: [0, 50, 100],
    series: [{ name: "device", color: "--perf-gpu", pick: PERF_PICK.gpu, fmt: (v) => fixed(v, 0) + "%" },
             { name: "renderer", color: "--perf-gpu2", pick: PERF_PICK.gpuRenderer, fmt: (v) => fixed(v, 0) + "%", quiet: true }] },
  { id: "cpu", title: "CPU % of the device", what: "CPU use of the whole device and of the app, as a share of all cores", min: 0, max: () => 100, ticks: [0, 50, 100],
    series: [{ name: "device", color: "--perf-cpu", pick: PERF_PICK.cpuDevice, fmt: (v) => fixed(v, 0) + "%" },
             { name: "app", color: "--perf-cpu-app", pick: PERF_PICK.cpuApp, fmt: (v) => fixed(v, 1) + "%" }] },
  { id: "energy", title: "App energy impact", what: "The app's energy impact, stacked by cpu, gpu, display, networking and other", min: 0, stacked: true,
    series: [{ name: "cpu", color: "--perf-e-cpu", pick: (s) => perfEnergy(s).cpu }, { name: "gpu", color: "--perf-e-gpu", pick: (s) => perfEnergy(s).gpu },
             { name: "display", color: "--perf-e-display", pick: (s) => perfEnergy(s).display }, { name: "networking", color: "--perf-e-net", pick: (s) => perfEnergy(s).networking },
             { name: "other", color: "--perf-e-other", pick: (s) => perfEnergy(s).other }] },
  { id: "memory", title: "App memory (MB)", what: "The app's memory in megabytes", min: 0, auto: true,
    series: [{ name: "memory", color: "--perf-mem", pick: PERF_PICK.memory, fmt: (v) => fixed(v, 0) + " MB" }] }
];

const perfChartsBox = el("div", { class: "perf-charts", hidden: true });
for (const chart of PERF_CHARTS) {
  chart.legend = el("span", { class: "perf-legend" });
  chart.canvas = el("canvas", { class: "perf-canvas", tabindex: "0", role: "img" });
  chart.node = el("section", { class: "perf-chart", "aria-label": chart.title }, el("div", { class: "perf-chart-head" }, el("h3", { text: chart.title }), chart.legend), chart.canvas);
  chart.legend.innerHTML = chart.series.map((s) => '<span><i style="background:var(' + s.color + ')"></i>' + escapeHTML(s.name) + "</span>").join("");
  perfChartsBox.append(chart.node);
}
const perfSummaryBox = el("div", { class: "perf-summary-box" });
const perfProcessesBox = el("div", { class: "perf-procs-box" });
const perfNote = el("p", { class: "perf-note", hidden: true, text: "Click a chart to mark that moment; click a mark to delete it. Watching costs the device too: DTServiceHub and sysmond are its Instruments hub working for this tab, and avconferenced encodes the screen the viewer shows. Compare runs made the same way." });

// The controls of the live view sit in one wrapper, so the Recordings view hides them together.
// Two rows: what is going on, the view and Record above; what the live view does below — the window,
// how the device is read, marks — with saving and clearing at its end.
const perfToolTop = el("div", { class: "perf-tool-row" }, perfStatus);
const perfLiveControls = el("div", { class: "perf-tool-row perf-live-controls" }, perfSampling,
  el("span", { class: "ptool-spacer" }), perfExport, perfClear);
const perfTool = el("div", { class: "ptool perf-tool" }, perfToolTop, perfLiveControls);
// The window the charts span, right under the last of them.
const perfWindowRow = el("div", { class: "perf-window-row" }, perfWindowControl);
const perfLiveBody = el("div", { class: "perf-body" }, perfBanners, perfEmpty, perfReadout, perfChartsBox, perfWindowRow, perfSummaryBox, perfProcessesBox, perfNote);

perfPanel.append(perfTool, perfLiveBody);

function fixed(value, digits) {
  return value == null || !isFinite(value) ? "–" : value.toFixed(digits);
}

// ---- Marks, export, clear ----

perfExport.addEventListener("click", () => {
  if (!perf.held.samples.length) return;
  const blob = new Blob([perfCSV(perf.held.samples, perf.held.marks)], { type: "text/csv" });
  const url = URL.createObjectURL(blob);
  const name = "simtool-performance-" + new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19) + ".csv";
  saveFile(url, name);
  setTimeout(() => URL.revokeObjectURL(url), 1000);
  toast("Saved " + name, { icon: "download" });
});

perfClear.addEventListener("click", async () => {
  try {
    await apiJSON("api/v1/performance", { method: "DELETE" });
    resetPerformance(true);
    renderPerformance();
    toast("Performance samples cleared");
  } catch (error) { fail("Could not clear the samples", error); }
});

// ---- The device's picture, paused while measuring ----

// The server's word on it — the `device` topic, a Performance answer — for every viewer, not only
// the one that paused it: the screen keeps its last frame, dimmed, and says why.
function applyPicturePaused(paused) {
  perf.picturePaused = paused === true;
  if (perf.picturePaused) app.dataset.picturePaused = "true"; else delete app.dataset.picturePaused;
  $("pictureNote").hidden = !perf.picturePaused;
  renderPerfPicture();
}

function renderPerfPicture() {
  const physical = !perf.data || perf.data.supported !== false;
  perfPicture.hidden = !physical || !deviceInfo.physical;
  perfPicture.disabled = perf.pictureBusy;
  perfPicture.setAttribute("aria-pressed", perf.picturePaused ? "true" : "false");
  perfPicture.innerHTML = icon(perf.picturePaused ? "play" : "pause");
  perfPicture.setAttribute("aria-label", perf.picturePaused ? "Resume the picture" : "Pause the picture");
  perfPicture.dataset.tip = perf.picturePaused ? "Resume the picture" : PERF_PICTURE_TIP;
}

async function setPicturePaused(paused) {
  if (perf.pictureBusy) return;
  perf.pictureBusy = true;
  renderPerfPicture();
  try {
    const answer = await apiJSON("api/v1/performance/picture", { method: "POST", body: JSON.stringify({ paused }), headers: { "X-SimTool-Source": "viewer" } });
    applyPicturePaused(answer.paused);
    toast(answer.paused ? "Picture paused: the device does not encode its screen" : "Picture on again", { icon: answer.paused ? "pause" : "play" });
    poller.poke("performance");
  } catch (error) {
    fail(paused ? "Could not pause the picture" : "Could not turn the picture on", error);
  } finally {
    perf.pictureBusy = false;
    renderPerfPicture();
  }
}

perfPicture.addEventListener("click", () => setPicturePaused(!perf.picturePaused));

// ---- Sampling: nothing reads the device until a person starts it ----

function renderPerfSampling() {
  const on = !!(perf.data && perf.data.sampling);
  perfSampling.hidden = !deviceInfo.physical || !!(perf.data && perf.data.supported === false);
  perfSampling.disabled = !!perf.samplingBusy;
  perfSampling.innerHTML = on ? icon("pause") + "Pause" : icon("play") + "Start";
  perfSampling.dataset.tip = on ? "Pause reading the device" : PERF_START_TIP;
  perfSampling.setAttribute("aria-label", on ? "Pause sampling" : "Start sampling");
}

perfSampling.addEventListener("click", async () => {
  if (perf.samplingBusy) return;
  const on = !(perf.data && perf.data.sampling);
  perf.samplingBusy = true;
  renderPerfSampling();
  try {
    const answer = await apiJSON("api/v1/performance/sampling", { method: "POST", body: JSON.stringify({ on }), headers: { "X-SimTool-Source": "viewer" } });
    if (perf.data) perf.data = { ...perf.data, sampling: answer.on };
    poller.poke("performance");
  } catch (error) {
    fail(on ? "Could not start sampling" : "Could not pause sampling", error);
  } finally {
    perf.samplingBusy = false;
    renderPerformance();
  }
});
$("pictureResume").addEventListener("click", () => setPicturePaused(false));

// ---- Polling ----

// Everything numbered by a server that was replaced is stale; `keepData` keeps the status line.
function resetPerformance(keepData) {
  perf.epoch += 1;
  perf.held = { samples: [], marks: [], seq: 0 };
  perf.hover = null;
  perf.frozenEnd = null;
  if (!keepData) perf.data = null;
}

async function pollPerformance() {
  const epoch = perf.epoch;
  const data = await apiJSON("api/v1/performance" + (perf.held.seq > 0 ? "?after=" + perf.held.seq : ""));
  if (epoch !== perf.epoch) return;
  applyPerformance(data);
}

function applyPerformance(data) {
  const { samples, marks, ...meta } = data;
  perf.data = meta;
  perf.recording = data.recording && data.recording.id ? data.recording : null;
  if (typeof data.picturePaused === "boolean" && data.picturePaused !== perf.picturePaused) applyPicturePaused(data.picturePaused);
  if (data.supported === false) {
    perf.held = { samples: [], marks: [], seq: 0 };
  } else {
    const merged = perfMerge(perf.held, data);
    perf.held = { samples: merged.samples, marks: merged.marks, seq: merged.seq };
    const newest = Array.isArray(samples) && samples.length ? samples[samples.length - 1] : null;
    if (newest) perf.offset = newest.time - Date.now() / 1000;
  }
  renderPerformance();
}

tabHandlers.performance = {
  show() { renderPerformance(); perfShowTab(); },
  hide() { perf.hover = null; perf.frozenEnd = null; perfHideTab(); }
};

// ---- Drawing ----

const PERF_TOKENS = ["--perf-cmp-a", "--perf-cmp-b", "--perf-fps", "--perf-gpu", "--perf-gpu2", "--perf-cpu", "--perf-cpu-app", "--perf-mem", "--perf-e-cpu", "--perf-e-gpu", "--perf-e-display", "--perf-e-net", "--perf-e-other", "--perf-mark", "--perf-grid", "--ink2", "--ink3", "--ink1"];

// The tokens as colours a canvas takes: a probe element resolves light-dark() for the theme in force.
function perfColors() {
  if (perf.colors) return perf.colors;
  const probe = el("span", { "aria-hidden": "true" });
  probe.style.display = "none";
  perfPanel.append(probe);
  const colors = {};
  for (const token of PERF_TOKENS) {
    probe.style.color = "var(" + token + ")";
    colors[token] = getComputedStyle(probe).color;
  }
  probe.remove();
  perf.colors = colors;
  return colors;
}

function restylePerformance() {
  perf.colors = null;
  if (activeTab("performance")) { drawPerfCharts(); drawPerfRecordingCharts(); }
}

function perfDomainNow() {
  if (perf.frozenEnd != null) return { start: perf.frozenEnd - perf.window, end: perf.frozenEnd };
  return perfDomain(Date.now(), perf.offset, perf.window);
}

// Where the time axis ticks fall: a round step giving 4–8 lines in the window.
function perfTimeTicks(domain) {
  const steps = [10, 30, 60, 120, 300, 600, 900];
  const step = steps.find((candidate) => (domain.end - domain.start) / candidate <= 8) || 900;
  const ticks = [];
  for (let t = Math.ceil((domain.start - perf.offset) / step) * step + perf.offset; t <= domain.end; t += step) ticks.push(t);
  return { ticks, step };
}

function perfClock(t, step) {
  const date = new Date((t - perf.offset) * 1000);
  const two = (n) => String(n).padStart(2, "0");
  return two(date.getHours()) + ":" + two(date.getMinutes()) + (step < 60 ? ":" + two(date.getSeconds()) : "");
}

// The top of a chart's scale, from what is in the window.
function perfScaleMax(chart, samples) {
  if (chart.max) return chart.max();
  if (chart.stacked) return perfNiceMax(perfRobustMax(samples.map(PERF_PICK.energy), 1.5, 10));
  const values = samples.map(chart.series[0].pick);
  const real = values.filter((v) => v != null);
  return perfNiceMax(real.length ? Math.max.apply(null, real) * 1.1 : 1);
}

function drawPerfCharts() {
  if (perfChartsBox.hidden || perfLiveBody.hidden || !perfPanel.offsetParent) return;
  const colors = perfColors();
  const domain = perfDomainNow();
  const samples = perfInWindow(perf.held.samples, domain);
  const maxGap = perfMaxGap(perf.data && perf.data.intervalSeconds);
  const timeTicks = perfTimeTicks(domain);
  const marks = perf.held.marks.filter((mark) => mark.time >= domain.start && mark.time <= domain.end);
  PERF_CHARTS.forEach((chart, index) => drawPerfChart(chart, { colors, domain, samples, maxGap, timeTicks, marks, first: index === 0, last: index === PERF_CHARTS.length - 1 }));
}

function drawPerfChart(chart, view) {
  const { colors, domain, samples, maxGap, timeTicks, marks } = view;
  // Live charts follow the pointer in `perf`; a recording's charts bring their own. `view.data`
  // gives every series its own samples (A and B of a comparison) by the series' `data` name.
  const hover = view.hover === undefined ? perf.hover : view.hover;
  const seriesSamples = (series) => (view.data ? view.data[series.data] || [] : samples);
  const canvas = chart.canvas;
  const width = Math.max(canvas.clientWidth || canvas.parentElement.clientWidth, 120);
  const height = PERF_PLOT_HEIGHT + PERF_PAD.top + (view.last ? PERF_AXIS_HEIGHT : 4);
  const dpr = window.devicePixelRatio || 1;
  if (canvas.width !== Math.round(width * dpr) || canvas.height !== Math.round(height * dpr)) {
    canvas.width = Math.round(width * dpr);
    canvas.height = Math.round(height * dpr);
    canvas.style.height = height + "px";
  }
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, width, height);
  const plot = { x0: PERF_PAD.left, x1: width - PERF_PAD.right, y0: PERF_PAD.top, y1: PERF_PAD.top + PERF_PLOT_HEIGHT };
  const x = (t) => plot.x0 + ((t - domain.start) / (domain.end - domain.start)) * (plot.x1 - plot.x0);
  const top = perfScaleMax(chart, view.scaleSamples || samples);
  const y = (v) => plot.y1 - (Math.min(Math.max(v, chart.min), top) - chart.min) / (top - chart.min) * (plot.y1 - plot.y0);
  ctx.font = "10px " + getComputedStyle(document.body).fontFamily;

  // Grid and axes.
  ctx.lineWidth = 1;
  ctx.strokeStyle = colors["--perf-grid"];
  ctx.fillStyle = colors["--ink3"];
  ctx.textBaseline = "middle";
  ctx.textAlign = "right";
  const yTicks = chart.ticks || [0, top / 2, top];
  for (const tick of yTicks) {
    const py = Math.round(y(tick)) + .5;
    ctx.beginPath(); ctx.moveTo(plot.x0, py); ctx.lineTo(plot.x1, py); ctx.stroke();
    ctx.fillText(chart.auto || chart.stacked ? perfAxisNumber(tick) : String(tick), plot.x0 - 5, py);
  }
  ctx.textAlign = "center";
  ctx.textBaseline = "top";
  for (const t of timeTicks.ticks) {
    const px = Math.round(x(t)) + .5;
    ctx.beginPath(); ctx.moveTo(px, plot.y0); ctx.lineTo(px, plot.y1); ctx.stroke();
    if (view.last) ctx.fillText(timeTicks.label ? timeTicks.label(t) : perfClock(t, timeTicks.step), px, plot.y1 + 5);
  }

  ctx.save();
  ctx.beginPath(); ctx.rect(plot.x0, plot.y0 - 1, plot.x1 - plot.x0, plot.y1 - plot.y0 + 2); ctx.clip();
  if (chart.stacked) drawPerfStack(ctx, chart, samples, maxGap, colors, x, y, top);
  else for (const series of chart.series) drawPerfLine(ctx, series, seriesSamples(series), maxGap, colors, x, y);
  ctx.restore();

  // Marks: a dashed line on every chart, the label on the first.
  ctx.lineWidth = 1;
  ctx.setLineDash([3, 3]);
  let lastLabelEnd = -Infinity;
  ctx.textAlign = "left";
  ctx.textBaseline = "top";
  for (const mark of marks) {
    ctx.strokeStyle = colors[mark.color || "--perf-mark"];
    ctx.fillStyle = colors[mark.color || "--perf-mark"];
    const px = Math.round(x(mark.time)) + .5;
    ctx.beginPath(); ctx.moveTo(px, plot.y0); ctx.lineTo(px, plot.y1); ctx.stroke();
    if (view.first && px > lastLabelEnd) {
      const label = String(mark.label || "");
      ctx.setLineDash([]);
      const width = ctx.measureText(label).width;
      const roomLeft = px - 3 - Math.max(plot.x0, lastLabelEnd);
      // A mark near the right edge — the newest, usually — says its name to the left of its line.
      if (width > plot.x1 - px - 4 && width <= roomLeft) {
        ctx.textAlign = "right";
        ctx.fillText(label, px - 3, plot.y0 + 1);
        ctx.textAlign = "left";
        lastLabelEnd = px + 6;
      } else {
        const room = plot.x1 - px - 4;
        let text = label;
        while (text.length > 1 && ctx.measureText(text).width > room) text = text.slice(0, -1);
        if (text.length < label.length && text.length > 1) text = text.slice(0, -1) + "…";
        if (room > 14) { ctx.fillText(text, px + 3, plot.y0 + 1); lastLabelEnd = px + 3 + ctx.measureText(text).width + 6; }
      }
      ctx.setLineDash([3, 3]);
    }
  }
  ctx.setLineDash([]);

  // The crosshair, and a dot where each line has a value.
  if (hover != null && hover >= domain.start && hover <= domain.end) {
    const near = perfNearest(view.data ? seriesSamples(chart.series[0]) : samples, hover, maxGap);
    const px = Math.round(x(near && !view.data ? near.time : hover)) + .5;
    ctx.strokeStyle = colors["--ink3"];
    ctx.beginPath(); ctx.moveTo(px, plot.y0); ctx.lineTo(px, plot.y1); ctx.stroke();
    if (!chart.stacked) {
      for (const series of chart.series) {
        const at = view.data ? perfNearest(seriesSamples(series), hover, maxGap) : near;
        const v = at ? series.pick(at) : null;
        if (v == null) continue;
        ctx.fillStyle = colors[series.color];
        ctx.beginPath(); ctx.arc(px, y(v), 2.5, 0, Math.PI * 2); ctx.fill();
      }
    }
  }
  canvas.perfPlot = plot;
  canvas.perfDomain = domain;
  canvas.setAttribute("aria-label", view.label ? view.label(chart) : perfChartLabel(chart, samples));
}

function perfAxisNumber(value) {
  if (value >= 100 || Number.isInteger(value)) return String(Math.round(value));
  return value.toFixed(1);
}

function drawPerfLine(ctx, series, samples, maxGap, colors, x, y) {
  ctx.strokeStyle = colors[series.color];
  ctx.fillStyle = colors[series.color];
  ctx.lineWidth = series.quiet ? 1 : 1.5;
  ctx.globalAlpha = series.quiet ? .75 : 1;
  ctx.lineJoin = "round";
  ctx.setLineDash(series.dash ? [6, 4] : []);
  for (const run of perfSegments(samples, series.pick, maxGap)) {
    if (run.length === 1) { ctx.beginPath(); ctx.arc(x(run[0].t), y(run[0].v), 1.5, 0, Math.PI * 2); ctx.fill(); continue; }
    ctx.beginPath();
    run.forEach((point, i) => (i ? ctx.lineTo(x(point.t), y(point.v)) : ctx.moveTo(x(point.t), y(point.v))));
    ctx.stroke();
  }
  ctx.setLineDash([]);
  ctx.globalAlpha = 1;
}

// Layers on top of each other, per run without a hole; what goes past the scale is cut,
// and a short tick at the top says so.
function drawPerfStack(ctx, chart, samples, maxGap, colors, x, y, top) {
  for (const run of perfSegments(samples, PERF_PICK.energy, maxGap)) {
    const below = run.map(() => 0);
    for (const series of chart.series) {
      const upper = run.map((point, i) => below[i] + (series.pick(point.sample) || 0));
      ctx.fillStyle = colors[series.color];
      ctx.globalAlpha = .88;
      if (run.length === 1) {
        const px = x(run[0].t);
        ctx.fillRect(px - 1, y(upper[0]), 2, y(below[0]) - y(upper[0]));
      } else {
        ctx.beginPath();
        run.forEach((point, i) => (i ? ctx.lineTo(x(point.t), y(upper[i])) : ctx.moveTo(x(point.t), y(upper[i]))));
        for (let i = run.length - 1; i >= 0; i--) ctx.lineTo(x(run[i].t), y(below[i]));
        ctx.closePath();
        ctx.fill();
      }
      ctx.globalAlpha = 1;
      for (let i = 0; i < run.length; i++) below[i] = upper[i];
    }
    ctx.strokeStyle = colors["--ink2"];
    ctx.lineWidth = 1;
    for (const point of run) {
      if (point.v > top) { ctx.beginPath(); ctx.moveTo(x(point.t), y(top)); ctx.lineTo(x(point.t), y(top) + 4); ctx.stroke(); }
    }
  }
}

function perfChartLabel(chart, samples) {
  const seconds = perf.window / 60;
  const last = samples.length ? samples[samples.length - 1] : null;
  const latest = last ? chart.series.map((s) => (chart.stacked ? null : s.pick(last) == null ? null : s.name + " " + s.fmt(s.pick(last)))).filter(Boolean).join(", ") : "";
  const total = chart.stacked && last && PERF_PICK.energy(last) != null ? "total " + fixed(PERF_PICK.energy(last), 1) : "";
  return chart.what + ", the last " + seconds + " minutes." + (latest || total ? " Latest: " + (latest || total) + "." : " No data yet.");
}

// ---- The text around the charts ----

// Every field, always: a value that is missing reads "–", so the line keeps its shape as the pointer
// moves over the charts — a line that grew and shrank moved the charts under the pointer.
function perfReadoutHTML(sample, label, when) {
  const part = (name, text) => "<span>" + name + " <b>" + escapeHTML(text == null ? "–" : text) + "</b></span>";
  if (!sample) {
    return "<span>" + escapeHTML(label) + " <b>" + escapeHTML(when != null ? when : "–") + "</b></span>" +
      ["fps", "GPU", "CPU", "energy", "memory"].map((name) => part(name, null)).join("");
  }
  const energy = perfEnergy(sample);
  const energyText = energy.total == null ? null : fixed(energy.total, 1) +
    " (cpu " + fixed(energy.cpu, 1) + ", gpu " + fixed(energy.gpu, 1) + ", display " + fixed(energy.display, 1) + ", net " + fixed(energy.networking, 1) + ", other " + fixed(energy.other, 1) + ")";
  const fps = PERF_PICK.fps(sample), gpu = PERF_PICK.gpu(sample), renderer = PERF_PICK.gpuRenderer(sample);
  return "<span>" + escapeHTML(label) + " <b>" + escapeHTML(when != null ? when : perfClock(sample.time, 1)) + "</b></span>" +
    part("fps", fps == null ? null : fixed(fps, 0)) +
    part("GPU", gpu == null ? null : fixed(gpu, 0) + "%" + (renderer == null ? "" : " (renderer " + fixed(renderer, 0) + "%)")) +
    part("CPU", PERF_PICK.cpuDevice(sample) == null ? null : fixed(PERF_PICK.cpuDevice(sample), 0) + "%" + (PERF_PICK.cpuApp(sample) == null ? "" : " (app " + fixed(PERF_PICK.cpuApp(sample), 1) + "%)")) +
    part("energy", energyText) +
    part("memory", PERF_PICK.memory(sample) == null ? null : fixed(PERF_PICK.memory(sample), 0) + " MB");
}

function renderPerfReadout() {
  const domain = perfDomainNow();
  const samples = perfInWindow(perf.held.samples, domain);
  const maxGap = perfMaxGap(perf.data && perf.data.intervalSeconds);
  if (perf.hover != null) perfReadout.innerHTML = perfReadoutHTML(perfNearest(samples, perf.hover, maxGap), "At", perfClock(perf.hover, 1));
  else perfReadout.innerHTML = perfReadoutHTML(samples.length ? samples[samples.length - 1] : null, "Latest");
  holdPerfReadoutHeight();
}

// A readout only grows while the panel keeps its width: numbers of another length wrap it otherwise.
function holdPerfReadoutHeight(node) {
  node = node || perfReadout;
  const width = node.clientWidth;
  if (!width) return;
  if (String(width) !== node.dataset.heldWidth) { node.dataset.heldWidth = String(width); node.style.minHeight = ""; }
  const height = node.offsetHeight;
  if (height > (parseFloat(node.style.minHeight) || 0)) node.style.minHeight = height + "px";
}

function perfSummaryHTML(samples) {
  const summary = perfSummary(samples);
  const rows = [["Frames per second", "fps", 0], ["GPU %", "gpu", 0], ["Device CPU %", "cpuDevice", 0], ["App CPU %", "cpuApp", 1], ["App energy impact", "energy", 1]];
  return '<table class="perf-summary"><caption>Visible window</caption><thead><tr><th scope="col">Metric</th><th scope="col">avg</th><th scope="col">p95</th><th scope="col">max</th></tr></thead><tbody>' +
    rows.map(([label, key, digits]) => {
      const row = summary[key];
      return "<tr><th scope=\"row\">" + escapeHTML(label) + "</th>" + (row ? [row.avg, row.p95, row.max].map((v) => "<td>" + fixed(v, digits) + "</td>").join("") : '<td colspan="3" class="muted">no data</td>') + "</tr>";
    }).join("") + "</tbody></table>";
}

function perfProcessesHTML(sample) {
  if (!sample) return "";
  const rows = [];
  const cell = (v, digits) => "<td>" + fixed(v, digits) + "</td>";
  if (sample.app) {
    const a = sample.app;
    rows.push('<tr class="own"><td translate="no">' + escapeHTML(a.name || a.bundleId || "App") + '</td><td>' + escapeHTML(a.pid == null ? "–" : a.pid) + "</td>" + cell(a.cpu, 1) + cell(a.memory == null ? null : a.memory / 1048576, 0) + cell(a.power, 1) + "</tr>");
  }
  for (const p of sample.processes || []) {
    const own = PERF_OWN_COST[p.name];
    const tag = own ? '<span class="tag" title="' + escapeHTML(own[1]) + '">' + escapeHTML(own[0]) + "</span>" : "";
    rows.push('<tr><td translate="no">' + escapeHTML(p.name || "?") + tag + "</td><td>" + escapeHTML(p.pid == null ? "–" : p.pid) + "</td>" + cell(p.cpu, 1) + cell(p.memory == null ? null : p.memory / 1048576, 0) + cell(p.power, 1) + "</tr>");
  }
  if (!rows.length) return "";
  return '<table class="perf-procs"><caption>Busiest processes</caption><thead><tr><th scope="col">Process</th><th scope="col">pid</th><th scope="col" title="Percent of one core">CPU %</th><th scope="col" title="Memory footprint">MB</th><th scope="col" title="The device&rsquo;s power score for the process, in its own relative units">Power</th></tr></thead><tbody>' + rows.join("") + "</tbody></table>";
}

function renderPerformance() {
  const data = perf.data;
  const supported = !data || data.supported !== false;
  const hasSamples = perf.held.samples.length > 0;
  perfStatus.textContent = perfIsLive() ? perfRecordingStatus(perf.recording, perfStatusText(data))
    : perf.recording ? "Recording “" + perf.recording.name + "”" : "Saved recordings";
  perfStatus.title = perfStatus.textContent;
  for (const control of [perfExport, perfClear]) control.disabled = !supported;
  perfExport.disabled = !supported || !hasSamples;
  perfWindowControl.sync();

  perfBanners.innerHTML = "";
  if (supported && data && data.device && data.device.transport === "wired") {
    perfBanners.append(el("div", { class: "callout warn", html: icon("warn") + "<div>Connected by cable: the device charges, and charging heats it — measure heat over Wi‑Fi.</div>" }));
  }
  renderPerfSampling();
  if (supported && perf.picturePaused) {
    perfBanners.append(el("div", { class: "callout course", html: icon("pause") + "<div>Picture paused: the device does not capture or encode its screen, so the charts show it without the viewer's video. Every viewer keeps the last frame; touches still reach the device.</div>" }));
  }
  renderPerfPicture();
  renderPerfRecordControls();
  if (supported && data && data.state === "unavailable" && data.message && !hasSamples) perfStatus.classList.add("err"); else perfStatus.classList.remove("err");

  perfEmpty.hidden = true;
  if (!supported) {
    perfEmpty.hidden = false;
    perfEmpty.innerHTML = "<b>Performance reads a physical device</b>" + escapeHTML(data.message || "Stream an iPhone or iPad to see its frame rate, GPU, CPU and the app's energy impact over time.");
  } else if (!hasSamples) {
    perfEmpty.hidden = false;
    const paused = !!data && !data.sampling && !data.recording && (data.state === "idle" || !data.state);
    const waiting = !data || data.state === "starting" || data.state === "running" || data.state === "retrying";
    perfEmpty.innerHTML = paused ? "<b>Sampling is paused</b>Press Start to read the device once a second — until you pause it, this tab open or not."
      : waiting ? "<b>Waiting for the first sample…</b>" + escapeHTML(data && data.state === "retrying" && data.message ? data.message : "The device is read once a second.")
      : "<b>No samples</b>" + escapeHTML(data.message || "The device's performance cannot be read.");
  }
  const show = supported && hasSamples;
  perfChartsBox.hidden = !show;
  perfWindowRow.hidden = !show;
  perfNote.hidden = !show;
  perfReadout.hidden = !show;
  if (!show) { perfSummaryBox.innerHTML = ""; perfProcessesBox.innerHTML = ""; return; }

  const domain = perfDomainNow();
  const windowed = perfInWindow(perf.held.samples, domain);
  perfSummaryBox.innerHTML = perfSummaryHTML(windowed);
  const newest = perf.held.samples[perf.held.samples.length - 1];
  perfProcessesBox.innerHTML = perfProcessesHTML(newest);
  renderPerfReadout();
  drawPerfCharts();
}

// ---- Hover and keys ----

function perfTimeAt(canvas, event) {
  const plot = canvas.perfPlot, domain = canvas.perfDomain;
  if (!plot || !domain) return null;
  const rect = canvas.getBoundingClientRect();
  const px = event.clientX - rect.left;
  if (px < plot.x0 || px > plot.x1) return null;
  return domain.start + ((px - plot.x0) / (plot.x1 - plot.x0)) * (domain.end - domain.start);
}

function perfHoverTo(t, frozenEnd) {
  perf.hover = t;
  perf.frozenEnd = t == null ? null : frozenEnd;
  renderPerfReadout();
  drawPerfCharts();
}

// The charts share one time axis: the pointer anywhere over them — a chart, or a title between two —
// points at a time; only leaving them all lets it go.
perfChartsBox.addEventListener("pointermove", (event) => {
  const canvas = (PERF_CHARTS.find((chart) => chart.canvas.perfPlot) || PERF_CHARTS[0]).canvas;
  const t = perfTimeAt(canvas, event);
  if (t == null && perf.hover == null) return;
  perfHoverTo(t, t == null ? null : perf.frozenEnd != null ? perf.frozenEnd : perfDomainNow().end);
});
perfChartsBox.addEventListener("pointerleave", () => perfHoverTo(null, null));

// ---- Marks, set and deleted on the charts themselves ----

// A click on a chart marks that moment — named in place; a click on a mark offers to delete it.
const perfMarkPop = el("div", { class: "perf-mark-pop", role: "dialog", "aria-label": "Mark", hidden: true });
perfChartsBox.append(perfMarkPop);
const PERF_MARK_REACH = 6;

// The mark whose line is within reach of `px` on a chart drawn over `canvas`, nearest first.
function perfMarkAt(canvas, px) {
  const plot = canvas.perfPlot, domain = canvas.perfDomain;
  if (!plot || !domain) return null;
  const x = (t) => plot.x0 + ((t - domain.start) / (domain.end - domain.start)) * (plot.x1 - plot.x0);
  let best = null;
  for (const mark of perf.held.marks) {
    if (mark.time < domain.start || mark.time > domain.end) continue;
    const distance = Math.abs(x(mark.time) - px);
    if (distance <= PERF_MARK_REACH && (!best || distance < best.distance)) best = { mark, distance };
  }
  return best && best.mark;
}

function closePerfMarkPop(refocus) {
  if (perfMarkPop.hidden) return;
  perfMarkPop.hidden = true;
  perfMarkPop.innerHTML = "";
  if (refocus && perfMarkPop.opener && perfMarkPop.opener.focus) perfMarkPop.opener.focus();
}

function placePerfMarkPop(clientX, clientY) {
  const box = perfChartsBox.getBoundingClientRect();
  perfMarkPop.hidden = false;
  const width = perfMarkPop.offsetWidth, height = perfMarkPop.offsetHeight;
  perfMarkPop.style.left = Math.max(0, Math.min(clientX - box.left + 8, box.width - width)) + "px";
  perfMarkPop.style.top = Math.max(0, Math.min(clientY - box.top + 8, box.height - height)) + "px";
}

function openPerfNewMark(t, clientX, clientY, opener) {
  const input = el("input", { type: "text", maxlength: "60", "aria-label": "Mark name", autocomplete: "off", spellcheck: "false",
    value: perfDefaultMarkLabel(perf.held.marks) });
  const form = el("form", { class: "perf-mark-pop-form" }, input,
    el("button", { class: "btn btn-sm btn-primary", type: "submit", text: "Add" }),
    el("button", { class: "tb-btn", type: "button", "aria-label": "Cancel", html: icon("close"), onclick: () => closePerfMarkPop(true) }));
  perfMarkPop.innerHTML = "";
  perfMarkPop.append(el("div", { class: "perf-mark-pop-head", text: "Mark at " + perfClock(t, 1) }), form);
  perfMarkPop.opener = opener;
  placePerfMarkPop(clientX, clientY);
  input.focus();
  input.select();
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const label = input.value.trim() || perfDefaultMarkLabel(perf.held.marks);
    const epoch = perf.epoch;
    closePerfMarkPop(true);
    try {
      const answer = await apiJSON("api/v1/performance/marks", { method: "POST", body: JSON.stringify({ label, time: t }), headers: { "X-SimTool-Source": "viewer" } });
      if (epoch !== perf.epoch || !answer.mark) return;
      perf.held = { ...perf.held, marks: perf.held.marks.filter((mark) => mark.id !== answer.mark.id).concat(answer.mark).sort((a, b) => a.time - b.time) };
      renderPerformance();
    } catch (error) { fail("Could not add the mark", error); }
  });
}

function openPerfMarkActions(mark, clientX, clientY, opener) {
  const remove = el("button", { class: "btn btn-sm btn-danger", type: "button", html: icon("trash") + "Delete" });
  perfMarkPop.innerHTML = "";
  perfMarkPop.append(
    el("div", { class: "perf-mark-pop-head" }, el("b", { text: mark.label }), el("span", { text: " · " + perfClock(mark.time, 1) })),
    el("div", { class: "perf-mark-pop-form" }, remove,
      el("button", { class: "tb-btn", type: "button", "aria-label": "Close", html: icon("close"), onclick: () => closePerfMarkPop(true) })));
  perfMarkPop.opener = opener;
  placePerfMarkPop(clientX, clientY);
  remove.focus();
  remove.addEventListener("click", async () => {
    const epoch = perf.epoch;
    closePerfMarkPop(true);
    try {
      await apiJSON("api/v1/performance/marks/" + encodeURIComponent(mark.id), { method: "DELETE", headers: { "X-SimTool-Source": "viewer" } });
      if (epoch !== perf.epoch) return;
      perf.held = { ...perf.held, marks: perf.held.marks.filter((held) => held.id !== mark.id) };
      renderPerformance();
    } catch (error) { fail("Could not delete the mark", error); }
  });
}

perfChartsBox.addEventListener("click", (event) => {
  const canvas = event.target.closest && event.target.closest(".perf-canvas");
  if (!canvas || !perfChartsBox.contains(canvas)) return;
  const rect = canvas.getBoundingClientRect();
  const mark = perfMarkAt(canvas, event.clientX - rect.left);
  if (mark) { openPerfMarkActions(mark, event.clientX, event.clientY, canvas); return; }
  const t = perfTimeAt(canvas, event);
  if (t != null) openPerfNewMark(t, event.clientX, event.clientY, canvas);
});

// Over a mark the pointer says it can be clicked.
perfChartsBox.addEventListener("pointermove", (event) => {
  const canvas = event.target.closest && event.target.closest(".perf-canvas");
  if (!canvas) return;
  canvas.style.cursor = perfMarkAt(canvas, event.clientX - canvas.getBoundingClientRect().left) ? "pointer" : "";
});

perfMarkPop.addEventListener("keydown", (event) => { if (event.key === "Escape") { event.stopPropagation(); closePerfMarkPop(true); } });
document.addEventListener("mousedown", (event) => {
  if (!perfMarkPop.hidden && !perfMarkPop.contains(event.target) && !(event.target.closest && event.target.closest("#panel-performance .perf-canvas"))) closePerfMarkPop(false);
});

for (const chart of PERF_CHARTS) {
  chart.canvas.addEventListener("keydown", (event) => {
    if (event.key === "Escape") { perfHoverTo(null, null); return; }
    if (event.key === "Enter") {
      event.preventDefault();
      const domain = perfDomainNow();
      const samples = perfInWindow(perf.held.samples, domain);
      const t = perf.hover != null ? perf.hover : samples.length ? samples[samples.length - 1].time : null;
      if (t == null || !chart.canvas.perfPlot) return;
      const rect = chart.canvas.getBoundingClientRect(), plot = chart.canvas.perfPlot, d = chart.canvas.perfDomain;
      const px = plot.x0 + ((t - d.start) / (d.end - d.start)) * (plot.x1 - plot.x0);
      const mark = perfMarkAt(chart.canvas, px);
      if (mark) openPerfMarkActions(mark, rect.left + px, rect.top + 12, chart.canvas);
      else openPerfNewMark(t, rect.left + px, rect.top + 12, chart.canvas);
      return;
    }
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    event.preventDefault();
    const domain = perfDomainNow();
    const samples = perfInWindow(perf.held.samples, domain);
    if (!samples.length) return;
    let index = samples.length - 1;
    if (perf.hover != null) {
      const near = perfNearest(samples, perf.hover, Infinity);
      index = Math.min(samples.length - 1, Math.max(0, samples.indexOf(near) + (event.key === "ArrowRight" ? 1 : -1)));
    }
    perfHoverTo(samples[index].time, perf.frozenEnd != null ? perf.frozenEnd : domain.end);
  });
  chart.canvas.addEventListener("blur", () => { if (perf.hover != null && !chart.canvas.matches(":hover")) perfHoverTo(null, null); });
}

if (typeof ResizeObserver === "function") new ResizeObserver(() => drawPerfCharts()).observe(perfChartsBox);

// recordings.js, loaded next, draws the first picture: it adds the controls this file's render reads.
