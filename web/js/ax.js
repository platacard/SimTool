// Accessibility: the served AX tree, picking on the screen, and redlines —
// the picked element's frame with its distances to the screen edges and to the
// element under the pointer, in points: the same numbers a YAML step or
// the `input_tap` tool's `x`/`y` use — and a ruler that measures between any two
// points on the screen, its ends snapping to elements' edges and centres.
// The tab's other view lists the annotations made on the screen (annotate.js).

const ax = {
  tree: null,
  nodes: new Map(),        // key → node (with _key, _parent, _depth)
  expanded: new Set(),
  selected: null,
  hover: null,
  pick: stored("ax.pick", true),
  measure: stored("ax.measure", false),   // the ruler takes the screen instead of picking
  snap: stored("ax.snap", true),          // the ruler's ends snap to elements
  view: stored("ax.view", "tree") === "notes" ? "notes" : "tree",   // tree | notes
  hideEmpty: stored("ax.hideEmpty", true),
  updatedAt: 0,
  readAt: -Infinity,       // performance.now() when the last read began
  changeSeenAt: null,      // when a change since that read was first noticed
  error: ""
};

const axFilter = createFilter("ax", { placeholder: "Filter identifier, label, role", onChange: () => renderAx() });
const axPickButton = el("button", { class: "toggle toggle-sm", type: "button", "aria-pressed": String(ax.pick), "data-tip": "Pick an element on the screen", "data-key": "P", html: icon("pick") + '<span class="toggle-label">Pick</span>' });
const axMeasureButton = el("button", { class: "toggle toggle-sm", type: "button", "aria-pressed": String(ax.measure), "data-tip": "Measure between two points on the screen, in points", "data-key": "M", html: icon("ruler") + '<span class="toggle-label">Measure</span>' });
const axSnapButton = pillToggle("Snap", () => ax.snap, () => { ax.snap = !ax.snap; store("ax.snap", ax.snap); drawRedlines(); }, "Snap the ruler's ends to the edges and centres of elements — hold ⌥ to place an end freely");
axSnapButton.classList.add("keep");
axSnapButton.hidden = !ax.measure;
if (ax.measure) ax.pick = false;   // one tool on the screen at a time
const axHideEmptyButton = pillToggle("Hide empty groups", () => ax.hideEmpty, () => { ax.hideEmpty = !ax.hideEmpty; store("ax.hideEmpty", ax.hideEmpty); renderAx(); }, "Fold containers that have no identifier, label or value");
const axRefresh = el("button", { class: "tb-btn", type: "button", "aria-label": "Refresh the tree", "data-tip": "Refresh the tree", html: icon("relaunch") });
const axStatus = el("span", { class: "muted small mono ptool-note" });
const axModes = segmented("Accessibility view", [["tree", "Tree"], ["notes", "Annotations"]], () => ax.view, (view) => setAxView(view));
axModes.classList.add("keep");
axModes.lastChild.append(el("span", { class: "count", id: "count-notes" }));
const axSpacer = el("span", { class: "ptool-spacer" });

const axView = buildListPanel("ax", {
  listRole: "tree",
  listLabel: "Accessibility tree",
  toolbar: [axModes, axPickButton, axMeasureButton, axSnapButton, axFilter.field, axHideEmptyButton, axSpacer, axStatus, axRefresh]
});

axPickButton.addEventListener("click", () => setAxPick(!ax.pick));
axMeasureButton.addEventListener("click", () => setAxMeasure(!ax.measure));
axRefresh.addEventListener("click", () => poller.poke("ax"));

function setAxPick(on) {
  ax.pick = on;
  store("ax.pick", on);
  axPickButton.setAttribute("aria-pressed", String(on));
  if (on && ax.measure) setAxMeasure(false);
  updateAxMode();
}

// The ruler and picking share the screen: turning one on turns the other off.
function setAxMeasure(on) {
  ax.measure = on;
  store("ax.measure", on);
  axMeasureButton.setAttribute("aria-pressed", String(on));
  axSnapButton.hidden = !on || ax.view !== "tree";
  if (on && ax.pick) setAxPick(false);
  if (!on) clearMeasure();
  updateAxMode();
}

function setAxView(view) {
  ax.view = view;
  store("ax.view", view);
  axModes.sync();
  ax.hover = annotate.hover = null;
  renderAx();
  updateAxMode();
}

// Picking happens on the live screen, with the Accessibility tree in view.
// Picking reads the screen in points: not on the 3D device. Annotating
// (annotate.js) picks with the same overlay and takes the screen over.
function axPickActive() {
  return ax.pick && inspector.open && inspector.tab === "ax" && ax.view === "tree" && app.dataset.mode !== "replay" && !!ax.tree && !screenState.view3d && !annotateActive();
}

// Measuring happens on the live, flat screen, with the tree in view.
function axMeasureActive() {
  return ax.measure && inspector.open && inspector.tab === "ax" && ax.view === "tree" && app.dataset.mode !== "replay" && !!screenState.points && !screenState.view3d && !annotateActive();
}

function updateAxMode() {
  app.classList.toggle("ax-pick", axPickActive());
  app.classList.toggle("ax-measure", axMeasureActive());
  app.classList.toggle("annotating", annotateActive());
  drawRulers();
  drawRedlines();
  renderNotePins();
}

// ---- Tree ----

function indexAx(tree) {
  const nodes = new Map();
  const walk = (node, parent, depth, path) => {
    // Keys stay stable across refreshes as long as the element keeps its place.
    const key = node.id || path;
    node._key = key;
    node._parent = parent;
    node._depth = depth;
    nodes.set(key, node);
    (node.children || []).forEach((child, index) => walk(child, key, depth + 1, path + "/" + index));
  };
  (tree.roots || []).forEach((root, index) => walk(root, null, 0, String(index)));
  ax.nodes = nodes;
  // The server's own screen size wins: an iPhone Duo's app root keeps the
  // cover's or a portrait frame while its children read the lit panel.
  const screen = screenState.display ? null : axScreenFrame(tree);
  if (screen) {
    screenState.points = { width: screen.width, height: screen.height, x: screen.x, y: screen.y };
    updateReadoutSize();
  }
}

// Rows to show: with "hide empty groups", an anonymous container with exactly
// one child is skipped and its child takes its place.
function axVisibleRows() {
  if (!ax.tree) return [];
  const query = axFilter.text;
  const chips = axFilter.chips;
  let keep = null;
  if (query || chips.length) {
    keep = new Set();
    for (const node of ax.nodes.values()) {
      const hay = [node.accessibilityIdentifier, node.label, node.value, node.title, node.role, node.roleDescription, node.type].filter(Boolean).join(" ").toLowerCase();
      if (!matchesFilters(hay, chips, query)) continue;
      for (let key = node._key; key != null && !keep.has(key); key = ax.nodes.get(key)._parent) keep.add(key);
    }
  }
  const rows = [];
  const walk = (node, depth, folded) => {
    if (keep && !keep.has(node._key)) return;
    const children = node.children || [];
    // An anonymous element with nothing inside says nothing at all.
    if (ax.hideEmpty && axIsAnonymous(node) && !children.length && node._depth > 0) return;
    if (ax.hideEmpty && axIsAnonymous(node) && children.length === 1 && node._depth > 0) {
      walk(children[0], depth, folded + 1);
      return;
    }
    const expanded = keep ? true : ax.expanded.has(node._key);
    rows.push({ node, depth, folded, expanded, hasChildren: children.length > 0 });
    if (expanded) for (const child of children) walk(child, depth + 1, 0);
  };
  for (const root of ax.tree.roots || []) walk(root, 0, 0);
  return rows;
}

const axList = createList(axView.list, {
  rowRole: "treeitem",
  key: (row) => row.node._key,
  version: (row) => [row.depth, row.folded, row.expanded, row.hasChildren, axTitle(row.node), row.node.label, frameText(row.node)].join("|"),
  rowClass: () => "tree-grid",
  render: renderAxRow,
  empty: () => el("div", { class: "empty", html: ax.error ? "<b>No accessibility tree</b>" + escapeHTML(ax.error) : ax.tree ? "<b>No element matches</b>Clear the filter to see the whole tree." : "<b>Reading the accessibility tree…</b>" }),
  onSelect: (key) => { ax.selected = key; renderAxDetail(); drawRedlines(); },
  onMenu: (key, row, x, y, element) => openMenu(x, y, axMenuItems(row.node), element),
  onActivate: (key, row) => toggleAxNode(row)
});
axView.list.addEventListener("keydown", (event) => {
  const row = axList.selectedItem;
  if (!row || event.target.closest("input")) return;
  if (event.key === "ArrowRight" && row.hasChildren && !row.expanded) { event.preventDefault(); toggleAxNode(row); }
  else if (event.key === "ArrowLeft" && row.expanded) { event.preventDefault(); toggleAxNode(row); }
  else if (event.key === "ArrowLeft" && row.node._parent != null) { event.preventDefault(); axList.select(row.node._parent, { focus: true }); }
});
axView.list.addEventListener("click", (event) => {
  const twisty = event.target.closest(".twisty");
  if (!twisty) return;
  const key = twisty.closest(".row").dataset.key;
  const row = axList.visibleItems.find((candidate) => candidate.node._key === key);
  if (row) toggleAxNode(row);
});
axView.list.addEventListener("mouseover", (event) => {
  const element = event.target.closest(".row[data-key]");
  const key = element ? element.dataset.key : null;
  if (key !== ax.hover) { ax.hover = key; drawRedlines(); }
});
axView.list.addEventListener("mouseleave", () => { ax.hover = null; drawRedlines(); });

function toggleAxNode(row) {
  if (!row.hasChildren) return;
  if (ax.expanded.has(row.node._key)) ax.expanded.delete(row.node._key); else ax.expanded.add(row.node._key);
  renderAx();
}

function frameText(node) {
  return node.frame ? Math.round(node.frame.width) + "×" + Math.round(node.frame.height) : "";
}

function renderAxRow(row, element) {
  const node = row.node;
  element.setAttribute("aria-level", String(row.depth + 1));
  if (row.hasChildren) element.setAttribute("aria-expanded", String(row.expanded)); else element.removeAttribute("aria-expanded");
  const label = node.label && node.label.trim() && node.label.trim() !== node.accessibilityIdentifier ? node.label.trim() : "";
  element.innerHTML =
    '<span class="trow-main" style="padding-left:' + (row.depth * 14) + 'px">' +
      '<span class="twisty" aria-hidden="true">' + (row.hasChildren ? icon(row.expanded ? "chev-d" : "chev-r") : "") + "</span>" +
      '<span class="role">' + escapeHTML(axRoleName(node)) + "</span>" +
      (node.accessibilityIdentifier ? '<span class="ax-id" translate="no">' + escapeHTML(node.accessibilityIdentifier) + "</span>" : "") +
      (label ? '<span class="ax-label" translate="no">“' + escapeHTML(label) + "”</span>" : "") +
      (!node.accessibilityIdentifier && !label && node.value ? '<span class="ax-label" translate="no">' + escapeHTML(node.value) + "</span>" : "") +
      (row.folded ? '<span class="collapsed-run">' + plural(row.folded, "empty group", "empty groups") + " folded</span>" : "") +
    "</span>" +
    '<span class="ax-frame">' + escapeHTML(frameText(node)) + "</span>";
}

// The tab shows the tree or the annotations: the toolbar, the list and the
// detail are the view's.
function renderAx() {
  const notes = ax.view === "notes";
  for (const node of [axPickButton, axMeasureButton, axFilter.field, axHideEmptyButton, axStatus, axRefresh, axView.list]) node.hidden = notes;
  axSnapButton.hidden = notes || !ax.measure;
  for (const node of [notesToggle, notesCopy, notesClear, notesListNode]) node.hidden = !notes;
  if (notes) { renderNotes(); return; }
  axList.update(axVisibleRows());
  const age = ax.updatedAt ? Math.round((Date.now() - ax.updatedAt) / 1000) : null;
  axStatus.textContent = ax.error ? "error" : ax.tree ? plural(ax.tree.nodeCount || ax.nodes.size, "node", "nodes") + " · " + (age < 2 ? "just now" : age + " s ago") : "";
  axView.guide.innerHTML = guideHTML([
    ax.measure ? "Measure: drag, or click two points — ⇧ keeps it straight, ⌥ places an end freely" : ax.pick ? "Pick: click an element on the screen" : "Picking is off — press P",
    ax.selected && ax.nodes.get(ax.selected) ? "<b>" + escapeHTML(axTitle(ax.nodes.get(ax.selected))) + "</b>" : ""
  ], "");
  renderAxDetail();
  drawRedlines();
}

// ---- Selected element ----

function axPath(node) {
  const path = [];
  for (let key = node._parent; key != null; key = ax.nodes.get(key)._parent) {
    const parent = ax.nodes.get(key);
    if (!axIsAnonymous(parent)) path.unshift(axTitle(parent));
  }
  return path;
}

function axCopyPayload(node) {
  return {
    accessibilityIdentifier: node.accessibilityIdentifier ?? null, label: node.label ?? null, value: node.value ?? null,
    title: node.title ?? null, role: node.role ?? null, roleDescription: node.roleDescription ?? null, type: node.type ?? null,
    enabled: node.enabled ?? null, pid: node.pid ?? null, frame: node.frame ?? null, ancestorPath: axPath(node), raw: node.raw ?? null
  };
}

function axRoots() {
  return ax.tree ? ax.tree.roots || [] : null;
}

// Why a step does not simply name the picked element, when it does not.
function axSelectorNote(node, selector, roots) {
  const own = axOwnSelectors(node)[0];
  const shared = own ? own.key + ' "' + own.value + '" is shared by ' + axSelectorCount(roots, own) + " elements on the screen" : "";
  if (selector && selector.via) {
    return "Its " + shared + ", so the step names " + axTitle(selector.via) + ": it has the same centre, and the tap lands on the same point.";
  }
  if (selector) return own && own.key !== selector.key ? "Its " + shared + ", so the step names its label." : "";
  if (own) return "Its " + shared + " and nothing with the same centre has a unique one, so the step taps its centre. A unique accessibilityIdentifier makes the step survive layout changes.";
  return "This element has no identifier or label, so the step taps its centre. Giving it an accessibilityIdentifier makes the test survive layout changes.";
}

function axMenuItems(node) {
  return [
    { icon: "note", label: "Annotate for the agent…", disabled: !axHasFrame(node), run: () => openNoteForNode(node, axView.list.querySelector('.row[data-key="' + CSS.escape(node._key) + '"]') || canvas) },
    "-",
    { icon: "copy", label: "Copy as YAML step", run: () => copyText(axYamlStep(node, axRoots()), "YAML step copied") },
    { icon: "terminal", label: "Copy as tool call", run: () => copyText(axToolCall(node, axRoots()), "Tool call copied") },
    { icon: "copy", label: "Copy JSON", run: () => copyText(JSON.stringify(axCopyPayload(node), null, 2), "Element copied") }
  ];
}

function renderAxDetail() {
  if (ax.view === "notes") return;
  const node = ax.selected ? ax.nodes.get(ax.selected) : null;
  showDetail(axView.panel, !!node);
  if (!node) return;
  const frame = node.frame || {};
  const roots = axRoots();
  const yaml = axYamlStep(node, roots);
  const toolCall = axToolCall(node, roots);
  const note = axSelectorNote(node, axSelector(node, roots), roots);
  // The tree refreshes every two seconds; the detail changes only with the element.
  patchPane(axView.detail, node._key,
    '<div class="dhead"><span class="role">' + escapeHTML(axRoleName(node)) + '</span><span class="dtitle" translate="no">' + escapeHTML(axTitle(node)) + "</span>" +
      '<div class="dactions"><button class="btn btn-sm" type="button" data-act="note"' + (axHasFrame(node) ? "" : " disabled") + ">" + icon("note", "ic-sm") + "Annotate</button>" +
      '<button class="btn btn-sm" type="button" data-act="json">' + icon("copy", "ic-sm") + "Copy JSON</button>" +
      '<button class="tb-btn" type="button" data-act="close" aria-label="Close the details">' + icon("close") + "</button></div></div>" +
    '<div class="dmeta"><span translate="no">' + escapeHTML(axPath(node).join(" › ") || "—") + "</span></div>" +
    '<div class="dbody">' + kvHTML({
      Role: node.roleDescription ? axRoleName(node) + " (" + node.roleDescription + ")" : axRoleName(node),
      Identifier: node.accessibilityIdentifier || "—",
      Label: node.label || "—",
      Value: node.value || "—",
      Frame: node.frame ? "x " + Math.round(frame.x) + "  y " + Math.round(frame.y) + "  w " + Math.round(frame.width) + "  h " + Math.round(frame.height) + " pt" : "—",
      Enabled: node.enabled == null ? "—" : String(node.enabled)
    }) +
      '<div class="sec">Use in a test</div>' +
      '<div class="snippet"><pre class="code" translate="no">' + escapeHTML(yaml) + '</pre><button class="btn btn-sm" type="button" data-act="yaml">' + icon("copy", "ic-sm") + "YAML step</button></div>" +
      '<div class="snippet"><pre class="code" translate="no">' + escapeHTML(toolCall) + '</pre><button class="btn btn-sm" type="button" data-act="tool-call">' + icon("copy", "ic-sm") + "Tool call</button></div>" +
      (note ? '<p class="muted small">' + escapeHTML(note) + "</p>" : "") +
    "</div>");
}

axView.detail.addEventListener("click", (event) => {
  const action = event.target.closest("[data-act]");
  const node = ax.selected ? ax.nodes.get(ax.selected) : null;
  if (!action || !node || ax.view === "notes") return;
  if (action.dataset.act === "note") openNoteForNode(node, action);
  if (action.dataset.act === "json") copyText(JSON.stringify(axCopyPayload(node), null, 2), "Element copied");
  if (action.dataset.act === "yaml") copyText(axYamlStep(node, axRoots()), "YAML step copied");
  if (action.dataset.act === "tool-call") copyText(axToolCall(node, axRoots()), "Tool call copied");
  if (action.dataset.act === "close") { axList.select(null); axList.focus(); }
});

function selectAxNode(key) {
  // Reveal it: expand its ancestors, then select.
  for (let parent = ax.nodes.get(key)._parent; parent != null; parent = ax.nodes.get(parent)._parent) ax.expanded.add(parent);
  renderAx();
  axList.select(key, { scroll: true });
}

// ---- Picking on the screen ----

function axPointAt(clientX, clientY) {
  const screen = screenState.points;
  if (!screen) return null;
  const rect = canvas.getBoundingClientRect();
  return { x: screen.x + ((clientX - rect.left) / rect.width) * screen.width, y: screen.y + ((clientY - rect.top) / rect.height) * screen.height };
}

// The element under a point: the smallest framed node containing it, then
// walked up to the nearest one a test can name — an anonymous group is
// rarely what a person meant to pick.
function axHitTest(clientX, clientY) {
  const point = axPointAt(clientX, clientY);
  if (!point) return null;
  let best = null, bestArea = Infinity;
  for (const node of ax.nodes.values()) {
    if (!axHasFrame(node)) continue;
    const frame = node.frame;
    if (frame.width > screenState.points.width * 1.05 || frame.height > screenState.points.height * 1.05) continue;
    if (point.x < frame.x || point.x > frame.x + frame.width || point.y < frame.y || point.y > frame.y + frame.height) continue;
    const area = frame.width * frame.height;
    // <= so that among coincident frames the deepest, last-walked node wins.
    if (area <= bestArea) { bestArea = area; best = node; }
  }
  for (let node = best; node; node = node._parent != null ? ax.nodes.get(node._parent) : null) {
    if (!axIsAnonymous(node)) return node;
  }
  return best;
}

function axHoverAt(clientX, clientY) {
  const node = clientX == null ? null : axHitTest(clientX, clientY);
  const key = node ? node._key : null;
  if (key !== ax.hover) { ax.hover = key; drawRedlines(); }
}

function axPickAt(clientX, clientY) {
  const node = axHitTest(clientX, clientY);
  if (node) selectAxNode(node._key);
}

function axMenuAt(clientX, clientY) {
  const node = axHitTest(clientX, clientY);
  if (!node) return;
  selectAxNode(node._key);
  openMenu(clientX, clientY, axMenuItems(node), canvas);
}

// ---- Rulers and redlines ----

function drawRulers() {
  const screen = screenState.points;
  const rulerX = $("rulerX"), rulerY = $("rulerY");
  if (!screen || !(axMeasureActive() || annotateActive())) { rulerX.innerHTML = ""; rulerY.innerHTML = ""; return; }
  const device = $("device").getBoundingClientRect();
  const stepX = device.width * 50 / screen.width, stepY = device.height * 50 / screen.height;
  $("device").style.setProperty("--tick-x", stepX + "px");
  $("device").style.setProperty("--tick-y", stepY + "px");
  const marks = (size) => Array.from({ length: Math.floor(size / 100) + 1 }, (_, index) => index * 100);
  rulerX.innerHTML = marks(screen.width).map((value) => '<span style="left:' + (value / screen.width * 100) + '%">' + value + "</span>").join("");
  rulerY.innerHTML = marks(screen.height).map((value) => '<span style="top:' + (value / screen.height * 100) + '%">' + value + "</span>").join("");
}

// The picked element and the one under the pointer, as frames: the
// Accessibility tab's pick, or what annotation mode is marking.
function axPickMarks() {
  const frameOf = (key) => {
    const node = key != null ? ax.nodes.get(key) : null;
    return node && axHasFrame(node) ? node.frame : null;
  };
  return { selected: frameOf(ax.selected), hover: ax.hover !== ax.selected ? frameOf(ax.hover) : null };
}

function drawRedlines() {
  const svg = $("redlines"), labels = $("redlineLabels");
  const screen = screenState.points;
  if (screen && !annotateActive() && axMeasureActive()) { drawMeasure(svg, labels, screen); return; }
  const marks = annotateActive() ? annotateMarks() : axPickActive() ? axPickMarks() : null;
  if (!screen || !marks) { svg.innerHTML = ""; labels.innerHTML = ""; return; }
  svg.setAttribute("viewBox", screen.x + " " + screen.y + " " + screen.width + " " + screen.height);
  svg.setAttribute("preserveAspectRatio", "none");
  const { selected, hover } = marks;
  const rect = (f, cls) => '<rect class="' + cls + '" x="' + f.x + '" y="' + f.y + '" width="' + f.width + '" height="' + f.height + '"/>';
  let shapes = "";
  let text = "";
  // Every element a test can name, faintly: what there is to pick.
  for (const node of ax.nodes.values()) {
    if (!axHasFrame(node) || axIsAnonymous(node) || node._depth === 0) continue;
    if (node.frame.width > screen.width * 1.05 || node.frame.height > screen.height * 1.05) continue;
    shapes += rect(node.frame, "ghost");
  }
  if (hover) shapes += rect(hover, "hover-halo") + rect(hover, "hover");
  const place = (x, y, value, cls) => {
    text += '<span class="rl' + (cls ? " " + cls : "") + '" style="left:' + ((x - screen.x) / screen.width * 100) + "%;top:" + ((y - screen.y) / screen.height * 100) + '%">' + escapeHTML(value) + "</span>";
  };
  if (selected) {
    const { x, y, width, height } = selected;
    const right = screen.x + screen.width, midY = y + height / 2;
    shapes += rect(selected, "box");
    if (x > screen.x) { shapes += '<line class="dim" x1="' + screen.x + '" y1="' + midY + '" x2="' + x + '" y2="' + midY + '"/>'; place((screen.x + x) / 2, midY, Math.round(x - screen.x)); }
    if (x + width < right) { shapes += '<line class="dim" x1="' + (x + width) + '" y1="' + midY + '" x2="' + right + '" y2="' + midY + '"/>'; place((x + width + right) / 2, midY, Math.round(right - x - width)); }
    // Vertical distance to the element under the pointer, when it is above or below.
    if (hover) {
      const h = hover, column = x + width * 0.72;
      if (h.y + h.height <= y) { shapes += '<line class="dim" x1="' + column + '" y1="' + (h.y + h.height) + '" x2="' + column + '" y2="' + y + '"/>'; place(column, (h.y + h.height + y) / 2, Math.round(y - h.y - h.height)); }
      else if (h.y >= y + height) { shapes += '<line class="dim" x1="' + column + '" y1="' + (y + height) + '" x2="' + column + '" y2="' + h.y + '"/>'; place(column, (y + height + h.y) / 2, Math.round(h.y - y - height)); }
    }
    place(x + width / 2, y + height + 4, Math.round(width) + " × " + Math.round(height), "rl-size");
  }
  svg.innerHTML = shapes;
  labels.innerHTML = text;
}

// ---- The ruler: points between two places on the screen ----

const MEASURE_SNAP_PX = 8;   // how close, on the page, an end must come to snap
// a and b: the ends, in points (b null while the second is being placed);
// live: where the pointer would put an end now, snapped; pointerId: a press in progress.
const measure = { a: null, b: null, live: null, pointerId: null, downX: 0, downY: 0, moved: false };

function clearMeasure() {
  measure.a = measure.b = measure.live = null;
  measure.pointerId = null;
  drawRedlines();
}

// Every framed element but the app itself: what an end can snap to.
function measureFrames() {
  const screen = screenState.points, frames = [];
  for (const node of ax.nodes.values()) {
    if (!axHasFrame(node) || node._depth === 0) continue;
    if (node.frame.width > screen.width * 1.05 || node.frame.height > screen.height * 1.05) continue;
    frames.push(node.frame);
  }
  return frames;
}

// Where an end goes for the pointer at (clientX, clientY): snapped unless
// snapping is off or ⌥ is held; held level or plumb with the first end on ⇧.
function measurePointAt(event) {
  const raw = axPointAt(event.clientX, event.clientY);
  if (!raw) return null;
  let point = { x: raw.x, y: raw.y, snapX: null, snapY: null };
  if (ax.snap && !event.altKey) {
    const rect = canvas.getBoundingClientRect();
    point = measureSnap(raw, measureFrames(), MEASURE_SNAP_PX * screenState.points.width / rect.width, screenState.points);
  }
  if (event.shiftKey && measure.a && !measure.b) Object.assign(point, measureConstrain(measure.a, point));
  return point;
}

function measureReadout() {
  const end = measure.b || (measure.a && measure.live);
  if (measure.a && end) $("readPointer").textContent = measureSummary(measure.a, end);
}

// A press starts a measurement — or, after a click that placed the first end,
// places the second. A drag places both: down, then up.
function measurePointerDown(event) {
  const point = measurePointAt(event);
  if (!point) return;
  try { canvas.setPointerCapture(event.pointerId); } catch (_) {}
  measure.pointerId = event.pointerId;
  measure.downX = event.clientX;
  measure.downY = event.clientY;
  measure.moved = false;
  if (measure.a && !measure.b) measure.b = point;
  else { measure.a = point; measure.b = null; }
  measure.live = point;
  drawRedlines();
  measureReadout();
}

function measurePointerMove(event) {
  measure.live = measurePointAt(event);
  if (measure.pointerId === event.pointerId && Math.hypot(event.clientX - measure.downX, event.clientY - measure.downY) > 3) measure.moved = true;
  drawRedlines();
  measureReadout();
}

// True when the up ended a press of the ruler's.
function measurePointerUp(event) {
  if (measure.pointerId !== event.pointerId) return false;
  measure.pointerId = null;
  try { canvas.releasePointerCapture(event.pointerId); } catch (_) {}
  if (measure.moved && measure.a && !measure.b) measure.b = measurePointAt(event) || measure.live;
  drawRedlines();
  measureReadout();
  return true;
}

function measureMenu() {
  const done = measure.a && measure.b;
  return [
    { icon: "copy", label: "Copy the measurement", disabled: !done, run: () => copyText(measureSummary(measure.a, measure.b), "Measurement copied") },
    { icon: "trash", label: "Clear the measurement", kbd: "Esc", disabled: !measure.a, run: clearMeasure },
    "-",
    { label: "Snap to elements", checked: ax.snap, run: () => { ax.snap = !ax.snap; store("ax.snap", ax.snap); axSnapButton.sync(); drawRedlines(); } }
  ];
}

// The ruler on the screen: what there is to snap to, the frame(s) the
// pointer's end snaps to, and the measurement — its line, its ends, the
// distance along it and, when it runs at a slant, across and down.
function drawMeasure(svg, labels, screen) {
  svg.setAttribute("viewBox", screen.x + " " + screen.y + " " + screen.width + " " + screen.height);
  svg.setAttribute("preserveAspectRatio", "none");
  const rect = (f, cls) => '<rect class="' + cls + '" x="' + f.x + '" y="' + f.y + '" width="' + f.width + '" height="' + f.height + '"/>';
  const line = (p, q, cls) => '<line class="' + cls + '" x1="' + p.x + '" y1="' + p.y + '" x2="' + q.x + '" y2="' + q.y + '"/>';
  const radius = 3.5 * screen.width / Math.max(1, canvas.getBoundingClientRect().width);
  const dot = (p) => '<circle class="m-end" cx="' + p.x + '" cy="' + p.y + '" r="' + radius + '"/>';
  let shapes = "", text = "";
  const place = (x, y, value, cls) => {
    text += '<span class="rl' + (cls ? " " + cls : "") + '" style="left:' + ((x - screen.x) / screen.width * 100) + "%;top:" + ((y - screen.y) / screen.height * 100) + '%">' + escapeHTML(value) + "</span>";
  };
  if (ax.snap) {
    for (const node of ax.nodes.values()) {
      if (!axHasFrame(node) || axIsAnonymous(node) || node._depth === 0) continue;
      if (node.frame.width > screen.width * 1.05 || node.frame.height > screen.height * 1.05) continue;
      shapes += rect(node.frame, "ghost");
    }
  }
  const live = measure.live;
  const placing = !measure.b;
  if (live && placing) {
    for (const frame of new Set([live.snapX, live.snapY])) if (frame && frame !== screen) shapes += rect(frame, "hover-halo") + rect(frame, "hover");
  }
  const a = measure.a, b = measure.b || (a ? live : null);
  if (a && b) {
    const { dx, dy, length } = measureSegment(a, b);
    if (dx && dy) {
      const corner = { x: b.x, y: a.y };
      shapes += line(a, corner, "m-leg") + line(corner, b, "m-leg");
      place((a.x + b.x) / 2, a.y, formatPoints(dx).replace(" pt", ""), "rl-leg");
      place(b.x, (a.y + b.y) / 2, formatPoints(dy).replace(" pt", ""), "rl-leg");
    }
    shapes += line(a, b, "measure") + dot(a) + dot(b);
    if (length) place((a.x + b.x) / 2, (a.y + b.y) / 2, formatPoints(length), "rl-total");
  } else if (live) {
    shapes += dot(live);
  }
  svg.innerHTML = shapes;
  labels.innerHTML = text;
}

// ---- Loading ----

// The tree is read again when the picture changed since the last read: once it
// has been still for a moment — not in the middle of a transition — or every two
// seconds while it keeps moving. An idle page reads nothing. Without a live
// screen to go by, or after a failed read, it is read every two seconds.
const AX_CHECK_MS = 250;
const AX_SETTLE_MS = 300;
const AX_REFRESH_MS = 2000;
function axTreeStale() {
  const now = performance.now();
  if (!ax.tree || ax.error || screenState.connection !== "live") return now - ax.readAt >= AX_REFRESH_MS;
  if (screenState.changedAt <= ax.readAt) return false;
  if (ax.changeSeenAt == null) ax.changeSeenAt = now;
  return now - screenState.changedAt >= AX_SETTLE_MS || now - ax.changeSeenAt >= AX_REFRESH_MS;
}

let axFetching = false;
async function loadAx() {
  if (axFetching) return;
  axFetching = true;
  ax.readAt = performance.now();
  ax.changeSeenAt = null;
  try {
    const tree = await apiJSON("api/v1/ax/tree?raw=1");
    const firstLoad = !ax.tree;
    ax.tree = tree;
    ax.error = "";
    ax.updatedAt = Date.now();
    indexAx(tree);
    notesTreeLoaded();
    if (firstLoad) {
      // Open the tree down to the first elements that say something.
      for (const node of ax.nodes.values()) {
        if (node._depth < 2 || (axIsAnonymous(node) && (node.children || []).length)) ax.expanded.add(node._key);
      }
    }
    if (ax.selected && !ax.nodes.has(ax.selected)) ax.selected = null;
    updateAxMode();
    if (inspector.tab === "ax") renderAx();
  } catch (error) {
    ax.error = "The tree could not be read: " + error.message + ". Accessibility needs AXe — the `doctor` tool checks it.";
    if (inspector.tab === "ax") renderAx();
    throw error;
  } finally {
    axFetching = false;
  }
}

tabHandlers.ax = {
  show() { renderAx(); updateAxMode(); poller.poke("ax"); },
  hide() { ax.hover = annotate.hover = null; updateAxMode(); }
};

// The status line ages between refreshes.
setInterval(() => { if (inspector.tab === "ax" && ax.tree && !ax.error) {
  const age = Math.round((Date.now() - ax.updatedAt) / 1000);
  axStatus.textContent = plural(ax.tree.nodeCount || ax.nodes.size, "node", "nodes") + " · " + (age < 2 ? "just now" : age + " s ago");
} }, 1000);
