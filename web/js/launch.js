// Start an app with launch arguments: a button in the Device group opens a
// list of the device's apps; the one in hand opens a submenu beside it with
// Launch, the project's launch profiles, the agent's last launches spelled out
// in full, the launches made here before, and a form for arguments and
// environment of one's own.

const launch = {
  apps: null,       // the last answer of api/v1/apps, kept to show at once the next time
  servedApp: null,
  profiles: [],
  loading: false,
  error: "",
  filter: "",
  sub: null,        // the bundle id the submenu is open for
  pinned: false,    // a click or the keyboard opened it: it stays until Esc or a click outside
  formOpen: false,
  hoverTimer: null,
  leaveTimer: null
};

const LAUNCH_HOVER_DELAY = 120;
const LAUNCH_LEAVE_GRACE = 300;

function launchOpen() { return !$("launchMenu").hidden; }

async function refreshLaunchApps() {
  launch.loading = true;
  launch.error = "";
  try {
    const answer = await apiJSON("api/v1/apps");
    launch.apps = Array.isArray(answer.apps) ? answer.apps : [];
    launch.servedApp = answer.servedApp || null;
    launch.profiles = Array.isArray(answer.profiles) ? answer.profiles : [];
  } catch (error) {
    launch.error = error && error.message ? error.message : String(error);
  }
  launch.loading = false;
  if (launchOpen()) renderLaunchList();
}

function openLaunchMenu() {
  if ($("launchMenuButton").disabled) return;
  closeMenu();
  const menu = $("launchMenu");
  menu.innerHTML = "";
  launch.filter = "";
  launch.sub = null;
  launch.pinned = false;
  launch.formOpen = false;
  const filter = el("input", {
    class: "input l-filter", id: "launchFilter", type: "text", placeholder: "Filter apps", spellcheck: "false", autocomplete: "off",
    "aria-label": "Filter apps"
  });
  filter.addEventListener("input", () => { launch.filter = filter.value; renderLaunchList(); });
  menu.append(filter, el("div", { class: "l-list", id: "launchList", role: "menu", "aria-label": "Apps" }));
  menu.hidden = false;
  renderLaunchList();
  const rect = $("launchMenuButton").getBoundingClientRect();
  placeLaunchMenu(rect.left, rect.bottom + 4);
  $("launchMenuButton").setAttribute("aria-expanded", "true");
  filter.focus();
  refreshLaunchApps();
}

function placeLaunchMenu(x, y) {
  const menu = $("launchMenu");
  const rect = menu.getBoundingClientRect();
  menu.style.left = Math.max(6, Math.min(x, innerWidth - rect.width - 6)) + "px";
  menu.style.top = Math.max(6, Math.min(y, innerHeight - rect.height - 6)) + "px";
}

function closeLaunchMenu(restoreFocus) {
  if (!launchOpen()) return false;
  clearTimeout(launch.hoverTimer);
  clearTimeout(launch.leaveTimer);
  closeLaunchSub();
  $("launchMenu").hidden = true;
  $("launchMenuButton").setAttribute("aria-expanded", "false");
  if (restoreFocus) $("launchMenuButton").focus();
  return true;
}

function launchRows() { return [...$("launchList").querySelectorAll(".l-app")]; }
function launchAppById(id) { return (launch.apps || []).find((app) => app.bundleId === id) || null; }

function renderLaunchList() {
  const list = $("launchList");
  const focused = document.activeElement && list.contains(document.activeElement) ? document.activeElement.dataset.bundle : null;
  list.innerHTML = "";
  if (launch.apps == null) {
    list.append(el("div", { class: "l-note", role: "status", text: launch.error ? "Could not load apps: " + launch.error : "Loading apps…" }));
    return;
  }
  const apps = launch.apps.filter((app) => launchAppMatches(app, launch.filter));
  for (const app of apps) list.append(launchAppRow(app));
  if (!apps.length) list.append(el("div", { class: "l-note", text: launch.apps.length ? "No app matches" : "No apps installed" }));
  else if (launch.error) list.append(el("div", { class: "l-note", text: "Could not refresh: " + launch.error }));
  if (launch.sub && !apps.some((app) => app.bundleId === launch.sub)) closeLaunchSub();
  else if (launch.sub) markLaunchRow();
  if (focused) { const row = launchRows().find((r) => r.dataset.bundle === focused); if (row) row.focus(); }
  placeLaunchMenu(parseFloat($("launchMenu").style.left) || 0, parseFloat($("launchMenu").style.top) || 0);
}

function launchAppRow(app) {
  const ago = launchAgo(app.lastLaunchedAt);
  const row = el("button", {
    type: "button", class: "l-app", role: "menuitem", tabindex: "-1", "aria-haspopup": "menu", "aria-expanded": "false", "data-bundle": app.bundleId
  },
    el("span", { class: "l-main" }, el("span", { text: app.name || app.bundleId }), el("span", { class: "l-id", text: app.bundleId + (app.version ? " · " + app.version : "") })),
    el("span", { class: "l-badges" },
      app.running ? el("span", { class: "l-badge l-badge-run", text: "running" }) : null,
      launch.servedApp && app.bundleId === launch.servedApp ? el("span", { class: "l-badge", text: "this server's app" }) : null),
    ago ? el("span", { class: "l-time", text: ago }) : null,
    el("span", { html: icon("chev-r") }));
  row.addEventListener("mouseenter", () => {
    clearTimeout(launch.leaveTimer);
    clearTimeout(launch.hoverTimer);
    if (launch.sub === app.bundleId) return;
    launch.hoverTimer = setTimeout(() => { launch.pinned = false; openLaunchSub(app, row, false); }, LAUNCH_HOVER_DELAY);
  });
  row.addEventListener("click", () => { clearTimeout(launch.hoverTimer); launch.pinned = true; openLaunchSub(app, row, false); });
  return row;
}

function markLaunchRow() {
  for (const row of launchRows()) row.setAttribute("aria-expanded", String(row.dataset.bundle === launch.sub && !$("launchSub").hidden));
}

// ---- The submenu ----

function closeLaunchSub() {
  launch.sub = null;
  launch.pinned = false;
  launch.formOpen = false;
  $("launchSub").hidden = true;
  $("launchSub").innerHTML = "";
  if (launchOpen()) markLaunchRow();
}

function openLaunchSub(app, row, focusFirst) {
  const sub = $("launchSub");
  launch.sub = app.bundleId;
  launch.formOpen = false;
  renderLaunchSub(app);
  sub.hidden = false;
  markLaunchRow();
  placeLaunchSub(row);
  if (focusFirst) { const first = sub.querySelector("button:not([disabled])"); if (first) first.focus(); }
}

function placeLaunchSub(row) {
  const sub = $("launchSub");
  const list = $("launchMenu").getBoundingClientRect();
  const at = (row || launchRows().find((r) => r.dataset.bundle === launch.sub));
  if (!at) return;
  const rowRect = at.getBoundingClientRect();
  const rect = sub.getBoundingClientRect();
  let left = list.right + 2;
  if (left + rect.width > innerWidth - 6) left = list.left - rect.width - 2;
  sub.style.left = Math.max(6, Math.min(left, innerWidth - rect.width - 6)) + "px";
  sub.style.top = Math.max(6, Math.min(rowRect.top - 4, innerHeight - rect.height - 6)) + "px";
}

function launchSubItem(label, args, ago, run) {
  const item = el("button", { type: "button", class: "l-item", role: "menuitem", tabindex: "-1", title: args || null },
    el("span", { html: icon("chev-r") }), el("span", { text: label }),
    args ? el("span", { class: "l-args", text: args }) : null,
    ago ? el("span", { class: "l-time", text: ago }) : null);
  item.addEventListener("click", run);
  return item;
}

// An agent's launch: its arguments and every environment entry in full, a line
// each — what it started the app with is what a person wants to see. A click
// launches it the same way.
const LAUNCH_AGENT_ENV_LINES = 8;
function launchAgentItem(app, entry) {
  const lines = launchEntryLines(entry);
  const shown = lines.environment.length > LAUNCH_AGENT_ENV_LINES ? lines.environment.slice(0, LAUNCH_AGENT_ENV_LINES - 1) : lines.environment;
  const more = lines.environment.length - shown.length;
  const item = el("button", {
    type: "button", class: "l-item l-agent", role: "menuitem", tabindex: "-1",
    title: [lines.arguments, ...lines.environment].join("\n"),
    "aria-label": "Launch again: " + [lines.arguments, ...lines.environment].join(", ")
  },
    el("span", { html: icon("chev-r") }),
    el("span", { class: "l-lines" },
      el("span", { class: "l-cmd", text: lines.arguments }),
      ...shown.map((line) => el("span", { class: "l-env", text: line })),
      more ? el("span", { class: "l-env", text: "+" + more + " more" }) : null),
    el("span", { class: "l-time", text: launchAgo(entry.launchedAt) }));
  item.addEventListener("click", () => launchApp(app, {
    profile: entry.profile || undefined, arguments: entry.arguments || [], environment: entry.environment || {}
  }));
  return item;
}

function renderLaunchSub(app) {
  const sub = $("launchSub");
  sub.innerHTML = "";
  const name = app.name || app.bundleId;
  sub.append(launchSubItem("Launch", "", "", () => launchApp(app, {})));
  const profiles = launchProfilesFor(launch.profiles, launch.servedApp, app.bundleId);
  if (profiles.length) {
    sub.append(el("div", { class: "m-caption", role: "presentation", text: "Profiles" }));
    for (const profile of profiles) sub.append(launchSubItem(profile.name, launchArgumentsPreview(profile.arguments, 48), "", () => launchApp(app, { profile: profile.name })));
  }
  const byAgent = app.agentLaunches || [];
  if (byAgent.length) {
    sub.append(el("div", { class: "m-caption", role: "presentation", text: "Launched by the agent" }));
    for (const entry of byAgent) sub.append(launchAgentItem(app, entry));
  }
  const recent = app.recent || [];
  if (recent.length) {
    sub.append(el("div", { class: "m-caption", role: "presentation", text: "Recent" }));
    for (const entry of recent) {
      sub.append(launchSubItem(launchEntryLabel(entry), "", launchAgo(entry.launchedAt), () => launchApp(app, {
        profile: entry.profile || undefined, arguments: entry.arguments || [], environment: entry.environment || {}
      })));
    }
  }
  sub.append(el("hr", { role: "separator" }));
  const custom = launchSubItem("Custom arguments…", "", "", () => toggleLaunchForm(app, custom));
  custom.setAttribute("aria-expanded", "false");
  sub.append(custom);
  sub.setAttribute("aria-label", "Launch " + name);
}

function toggleLaunchForm(app, item) {
  const sub = $("launchSub");
  const existing = sub.querySelector(".l-form");
  if (existing) { existing.remove(); item.setAttribute("aria-expanded", "false"); launch.formOpen = false; placeLaunchSub(); item.focus(); return; }
  const last = lastCustomLaunch(app);
  const args = el("input", { class: "input", id: "launchArgs", type: "text", spellcheck: "false", autocomplete: "off", placeholder: '-Flag value "with spaces"', "aria-label": "Arguments" });
  const env = el("textarea", { class: "input", id: "launchEnv", rows: "3", spellcheck: "false", placeholder: "KEY=value, one per line", "aria-label": "Environment" });
  if (last) { args.value = formatLaunchArguments(last.arguments); env.value = formatLaunchEnvironment(last.environment); }
  const problem = el("div", { class: "l-error", role: "alert", hidden: true });
  const submit = () => {
    const parsed = parseLaunchEnvironment(env.value);
    if (parsed.invalid.length) {
      problem.hidden = false;
      problem.textContent = "Not KEY=value: " + parsed.invalid[0].trim();
      env.focus();
      return;
    }
    launchApp(app, { arguments: splitLaunchArguments(args.value), environment: parsed.environment });
  };
  const go = el("button", { type: "button", class: "btn btn-sm btn-primary", text: "Launch" });
  go.addEventListener("click", submit);
  args.addEventListener("keydown", (event) => { if (event.key === "Enter") { event.preventDefault(); submit(); } });
  env.addEventListener("keydown", (event) => { if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) { event.preventDefault(); submit(); } });
  const form = el("div", { class: "l-form" }, el("label", { for: "launchArgs", text: "Arguments" }), args, el("label", { for: "launchEnv", text: "Environment" }), env, problem, go);
  item.after(form);
  item.setAttribute("aria-expanded", "true");
  launch.formOpen = true;
  placeLaunchSub();
  args.focus();
  args.setSelectionRange(args.value.length, args.value.length);
}

// ---- Launching ----

async function launchApp(app, payload) {
  const name = app.name || app.bundleId;
  closeLaunchMenu(true);
  toast("Launching " + name + "…", { icon: "play", duration: 15000 });
  try {
    await apiJSON("api/v1/app/launch", {
      method: "POST", body: JSON.stringify({ bundleId: app.bundleId, ...payload }), headers: { "X-SimTool-Source": "viewer" }
    });
    toast("Launched " + name, { icon: "play" });
  } catch (error) {
    fail("Could not launch " + name, error);
  }
  refreshLaunchApps();
}

// ---- Keyboard and pointer ----

$("launchMenu").addEventListener("keydown", (event) => {
  const filter = $("launchFilter");
  const rows = launchRows();
  const target = event.target;
  if (event.key === "Escape") {
    event.preventDefault();
    if (!$("launchSub").hidden) { const row = rows.find((r) => r.dataset.bundle === launch.sub); closeLaunchSub(); if (row) row.focus(); else filter.focus(); }
    else closeLaunchMenu(true);
    return;
  }
  if (event.key === "Tab") { event.preventDefault(); closeLaunchMenu(true); return; }
  if (target === filter) {
    if (event.key === "ArrowDown" && rows[0]) { event.preventDefault(); rows[0].focus(); }
    else if (event.key === "Enter" && rows[0]) { event.preventDefault(); openLaunchSub(launchAppById(rows[0].dataset.bundle), rows[0], true); launch.pinned = true; }
    return;
  }
  const index = rows.indexOf(target);
  if (index < 0) return;
  if (event.key === "ArrowDown" || event.key === "ArrowUp") {
    event.preventDefault();
    const next = event.key === "ArrowDown" ? rows[index + 1] || rows[0] : index === 0 ? filter : rows[index - 1];
    next.focus();
  } else if (event.key === "Home" || event.key === "End") {
    event.preventDefault();
    (event.key === "Home" ? rows[0] : rows[rows.length - 1]).focus();
  } else if (event.key === "ArrowRight" || event.key === "Enter") {
    event.preventDefault();
    clearTimeout(launch.hoverTimer);
    openLaunchSub(launchAppById(target.dataset.bundle), target, true);
    launch.pinned = true;
  } else if (event.key.length === 1 && !event.metaKey && !event.ctrlKey && !event.altKey && event.key !== " ") {
    filter.focus();
  }
});

$("launchSub").addEventListener("keydown", (event) => {
  const target = event.target;
  const typing = target.tagName === "INPUT" || target.tagName === "TEXTAREA";
  const row = () => launchRows().find((r) => r.dataset.bundle === launch.sub);
  if (event.key === "Escape" || (event.key === "ArrowLeft" && !typing)) {
    event.preventDefault();
    event.stopPropagation();
    const at = row();
    closeLaunchSub();
    if (at) at.focus(); else $("launchFilter").focus();
    return;
  }
  if (event.key === "Tab") return;
  const items = [...$("launchSub").querySelectorAll("button:not([disabled])")];
  const index = items.indexOf(target);
  if (typing) {
    if (event.key === "ArrowUp" && target.id === "launchArgs") { event.preventDefault(); const custom = items.find((b) => b.getAttribute("aria-expanded") === "true"); if (custom) custom.focus(); }
    return;
  }
  if (event.key === "ArrowDown" || event.key === "ArrowUp") {
    event.preventDefault();
    const next = items[(index + (event.key === "ArrowDown" ? 1 : items.length - 1)) % items.length];
    if (next) next.focus();
  } else if (event.key === "Home" || event.key === "End") {
    event.preventDefault();
    (event.key === "Home" ? items[0] : items[items.length - 1]).focus();
  }
});

// The pointer leaving both menus closes the submenu after a short grace, so
// crossing the gap between a row and its submenu does not lose it; one that was
// clicked open, or holds the form, stays.
function launchPointerLeft() {
  clearTimeout(launch.hoverTimer);
  clearTimeout(launch.leaveTimer);
  launch.leaveTimer = setTimeout(() => {
    if (launch.pinned || launch.formOpen || $("launchSub").hidden || $("launchSub").contains(document.activeElement)) return;
    closeLaunchSub();
  }, LAUNCH_LEAVE_GRACE);
}
function launchPointerEntered() { clearTimeout(launch.leaveTimer); }
for (const id of ["launchMenu", "launchSub"]) {
  $(id).addEventListener("mouseleave", launchPointerLeft);
  $(id).addEventListener("mouseenter", launchPointerEntered);
  // Focus that leaves both menus — a Tab out of the form — closes them.
  $(id).addEventListener("focusout", (event) => {
    if (event.relatedTarget && !$("launchMenu").contains(event.relatedTarget) && !$("launchSub").contains(event.relatedTarget) && event.relatedTarget !== $("launchMenuButton")) closeLaunchMenu();
  });
}

document.addEventListener("mousedown", (event) => {
  if (!launchOpen()) return;
  if ($("launchMenu").contains(event.target) || $("launchSub").contains(event.target) || $("launchMenuButton").contains(event.target)) return;
  closeLaunchMenu();
});
window.addEventListener("resize", () => closeLaunchMenu());

$("launchMenuButton").addEventListener("click", () => { if (launchOpen()) closeLaunchMenu(); else openLaunchMenu(); });
$("launchMenuButton").addEventListener("keydown", (event) => {
  if (event.key !== "ArrowDown") return;
  event.preventDefault();
  if (!launchOpen()) openLaunchMenu();
});
