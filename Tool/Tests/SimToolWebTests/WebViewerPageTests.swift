@testable import SimToolWeb
import XCTest

// Contracts of the assembled page: what it talks to, how it is put together,
// and the promises the redesign made — the structure, not the styling.
final class WebViewerPageTests: XCTestCase {
    private let page = WebViewer.pageWithAssets

    func testTheInspectorIsATablistWithAPanelPerTab() throws {
        for tab in ["network", "logs", "state", "ax", "tests", "activity", "device"] {
            let tabButton = try XCTUnwrap(page.range(of: #"role="tab" class="tab" type="button" id="tab-\#(tab)""#), "missing tab \(tab)")
            XCTAssertTrue(page[tabButton.upperBound...].prefix(200).contains(#"aria-controls="panel-\#(tab)""#), "tab \(tab) must name its panel")
            XCTAssertTrue(page.contains(#"role="tabpanel" id="panel-\#(tab)" aria-labelledby="tab-\#(tab)""#), "missing panel \(tab)")
        }
        XCTAssertTrue(page.contains(#"role="tablist""#))
    }

    func testTheScreenStreamsH264OnlyAndReconnects() {
        XCTAssertTrue(page.contains(#"fetch("stream.avcc""#), "the screen must stream AVCC")
        XCTAssertTrue(page.contains("new VideoDecoder("), "the screen must decode with WebCodecs")
        XCTAssertTrue(page.contains("optimizeForLatency: true"), "the decoder must be tuned for latency")
        XCTAssertFalse(page.contains("mjpeg"), "there is no JPEG fallback")
        XCTAssertTrue(page.contains("function scheduleReconnect"), "a lost stream must reconnect by itself")
        XCTAssertTrue(page.contains("Math.min(5000, 500 * Math.pow(2"), "reconnects back off up to 5 s")
        XCTAssertTrue(page.contains(#"screenState.connection !== "live""#), "touches wait for a live screen")
    }

    // While an agent or a test drives, colour runs round the device's area in a
    // wave: a turning gradient seen through a soft band — no line — led by the
    // driver's ink, moving by rotation and opacity only, resting while nobody
    // drives, drifting slowly under reduced motion.
    func testTheDriveFrameIsAWaveOfTheDriversColours() throws {
        XCTAssertTrue(page.contains(#"<div class="drive-frame" id="driveFrame" aria-hidden="true"><div class="drive-glow"><div class="drive-wave"></div></div></div>"#), "a glow, no line")
        XCTAssertFalse(page.contains("drive-edge"))
        // Round the device's area, not the whole page.
        let area = try XCTUnwrap(page.range(of: #"<div class="device-area" id="deviceArea">"#))
        let transport = try XCTUnwrap(page.range(of: #"<div class="transport" id="transport">"#))
        let frame = try XCTUnwrap(page.range(of: #"id="driveFrame""#))
        XCTAssertTrue(area.upperBound < frame.lowerBound && frame.upperBound < transport.lowerBound, "inside #deviceArea")
        let device = try XCTUnwrap(page.range(of: #"<div class="device" id="device">"#))
        XCTAssertLessThan(frame.lowerBound, device.lowerBound, "first in the area: the device paints over it")
        XCTAssertTrue(WebViewer.asset("viewer.css").contains(".drive-frame {\n  position: absolute; inset: 0; z-index: 0; pointer-events: none;"))
        let css = WebViewer.asset("viewer.css")
        XCTAssertTrue(css.contains("background: conic-gradient(var(--drive-1), var(--drive-2), var(--drive-3), var(--drive-4),"))
        XCTAssertTrue(css.contains("@keyframes drive-turn { to { rotate: 1turn; } }"), "it turns: a transform, no repaint")
        XCTAssertTrue(css.contains("@keyframes drive-breathe { from { opacity: .55; } to { opacity: .95; } }"))
        XCTAssertTrue(css.contains("linear-gradient(to right, var(--ink1), transparent 28px)"), "a band that fades inward")
        XCTAssertTrue(css.contains(".drive-frame.test { --drive-1: var(--drive-test-1);"), "a test's frame is run-led")
        XCTAssertTrue(css.contains("--drive-1: var(--drive-agent-1);"), "an agent's is course-led")
        XCTAssertTrue(css.contains(".drive-frame:not(.agent):not(.test) .drive-wave, .drive-frame:not(.agent):not(.test) .drive-glow { animation-play-state: paused; }"), "it rests while nobody drives")
        let reduced = try XCTUnwrap(css.range(of: "@media (prefers-reduced-motion: reduce) {"))
        let calm = css[reduced.upperBound...].prefix(700)
        XCTAssertTrue(calm.contains(".drive-frame .drive-wave { animation-duration: 24s !important; }"), "under reduced motion it only drifts, outranking the rule that stops every animation")
        XCTAssertTrue(calm.contains(".drive-glow { animation: none; opacity: .8; }"), "and does not breathe")
        XCTAssertFalse(css.contains("box-shadow: inset 0 0 0 3px var(--course)"), "no longer a plain line")
        XCTAssertTrue(page.contains(#"$("driveFrame").className = "drive-frame" + (driver ? " " + driver.actor : "");"#))
    }

    // Logs shows the app's lines or SimTool's own — what the server did and
    // what failed inside it — apart; the levels and the filter work on both.
    func testLogsShowsSimToolsOwnLogApartFromTheApps() throws {
        XCTAssertTrue(page.contains(#"segmented("Whose log", [["app", "App"], ["simtool", "SimTool"]], () => logs.source, (source) => setLogsSource(source));"#))
        XCTAssertTrue(page.contains(#"source: stored("logs.source", "app") === "simtool" ? "simtool" : "app""#), "the choice is kept; the app's by default")
        XCTAssertTrue(page.contains(#"const logKey = (entry) => (entry.source === "simtool" ? "s" : "") + entry.sequence;"#), "the two logs number their lines apart")
        XCTAssertTrue(page.contains(#"on("simtoolLogs", (payload) => applySimtoolLogsTopic(payload, false));"#))
        XCTAssertTrue(page.contains("applySimtoolLogsTopic(snapshot.simtoolLogs || {}, true);"))
        XCTAssertTrue(page.contains(#"apiJSON("api/v1/logs/simtool?limit=500" + since)"#), "polled while the stream is down")
        XCTAssertTrue(page.contains(#"poller.add("simtoolLogs", "#))
        let rows = try XCTUnwrap(page.range(of: "function logRows()"))
        XCTAssertTrue(page[rows.upperBound...].prefix(400).contains("if (ownSource()) {"), "the list, its counts and its levels follow the source")
    }

    // The frame rate counts frames that change the screen: the server marks a
    // still screen's refresh, and a still screen reads "idle". A stream that
    // goes silent while live is asked for again.
    func testTheFrameRateCountsChangesAndASilentStreamReconnects() throws {
        XCTAssertTrue(page.contains(#"const avccTags = { 1: "description", 2: "keyframe", 3: "delta", 4: "projection", 5: "repeat" };"#))
        XCTAssertTrue(page.contains("const changes = marked ? !nextRepeats : frameChangesScreen(chunk.type, chunk.payload.byteLength, screenState.stillBytes);"), "the server's mark wins; an older server's frames are guessed by size")
        XCTAssertTrue(page.contains("if (changes) {\n      screenState.shownAt = performance.now();\n      frameTimes.push(screenState.shownAt);"), "a refresh is painted, not counted")
        XCTAssertFalse(page.contains("frameTimes.push(now);"))
        XCTAssertTrue(page.contains(#"frameTimes.length ? frameTimes.length + " fps" : "idle""#))
        XCTAssertTrue(page.contains("const STREAM_SILENCE_MS = 5000;"))
        XCTAssertTrue(page.contains("if (performance.now() - (screenState.dataAt || 0) < STREAM_SILENCE_MS) return;"))
    }

    // SimTool shuts down the simulator of a server nobody uses: the page's own
    // polling is not use, a hand on it is — and when the server stops, the
    // veil says why.
    func testAPersonOnThePageKeepsTheSimulatorOnAndAStoppedServerSaysWhy() {
        XCTAssertTrue(page.contains(#"fetch("api/v1/presence", { method: "POST" })"#), "a hand on the page is reported")
        XCTAssertTrue(page.contains("if (document.hidden) return;\n  const now = performance.now();"), "a hidden tab reports nothing")
        XCTAssertTrue(page.contains(#"for (const type of ["pointerdown", "pointermove", "keydown", "wheel"])"#))
        XCTAssertTrue(page.contains(#"on("server", applyServerTopic)"#), "the server says it is stopping")
        XCTAssertTrue(page.contains("screenState.stopped ? screenState.stopped.title"), "the veil names why")
    }

    // The simulator off is not a lost server: the veil says why on the last
    // frame and offers Start, and the screen streams again once it is on —
    // started here or anywhere else.
    func testASimulatorThatIsOffCanBeStartedFromTheScreen() throws {
        XCTAssertTrue(page.contains(#"<button class="btn btn-primary btn-sm" type="button" id="startDevice" hidden>Start simulator</button>"#))
        XCTAssertTrue(page.contains(#"apiJSON("api/v1/device/wake", { method: "POST" })"#), "Start asks the server to start it")
        XCTAssertTrue(page.contains("if (payload && payload.power) { applyPower(payload.power); return; }"), "the server says it went off or on")
        XCTAssertTrue(page.contains("if (config.power) applyPower(config.power);"), "a page opened while it is off says so at once")
        let stream = try XCTUnwrap(page.range(of: "async function runStream()"))
        XCTAssertTrue(page[stream.upperBound...].prefix(2000).contains("if (response.status === 409) {"), "a stream refused for an off simulator is not a lost connection")
        XCTAssertTrue(page.contains(#"off: "Simulator off", starting: "Starting…""#))
        XCTAssertTrue(page.contains(#".app[data-conn="off"] .offline-veil, .app[data-conn="starting"] .offline-veil { display: grid; }"#))
    }

    // While it is off, the page asks every few seconds whether it is on again;
    // asking does not take the veil down and put it back — the screen does not blink.
    func testTheRecheckWhileOffKeepsTheVeilUp() throws {
        let stream = try XCTUnwrap(page.range(of: "async function runStream()"))
        let start = page[stream.upperBound...].prefix(1200)
        XCTAssertTrue(start.contains(#"if (!wasReconnecting && !screenState.power) setConnection("connecting");"#), "the recheck keeps the off state")
        XCTAssertFalse(start.contains(#"if (!wasReconnecting) setConnection("connecting");"#))
        XCTAssertTrue(page.contains("retryTimer = setTimeout(runStream, POWER_RECHECK_MS[power.state] || POWER_RECHECK_MS.off);"), "it does recheck")
    }

    // A test's recording plays in the screen's place: the veil about the live
    // screen — off, starting, lost — does not cover it; the toolbar still says so.
    func testTheVeilStaysOffARecordingThatPlays() throws {
        let css = WebViewer.asset("viewer.css")
        let shown = try XCTUnwrap(css.range(of: #".app[data-conn="off"] .offline-veil, .app[data-conn="starting"] .offline-veil { display: grid; }"#))
        let hidden = try XCTUnwrap(css.range(of: #".app[data-mode="replay"] .offline-veil { display: none; }"#), "a replay hides the veil")
        XCTAssertLessThan(shown.lowerBound, hidden.lowerBound, "same specificity: the replay rule comes after the ones that show it")
        XCTAssertTrue(page.contains(#"const label = app.dataset.mode === "replay" ? "Replay" + (screenState.connection === "live" ? "" : " · " + link) : link;"#), "the toolbar says the simulator is off")
    }

    // A restarted server numbers log and state entries from zero again: whichever
    // of /config and the event stream's snapshot names the new instance first
    // resets the cursors.
    func testANewServerInstanceResetsTheCursors() throws {
        let forget = try XCTUnwrap(page.range(of: "function forgetServer()"))
        let reset = page[forget.upperBound...].prefix(300)
        XCTAssertTrue(reset.contains("resetLogs();"))
        XCTAssertTrue(reset.contains("resetState();"))
        let bootstrap = try XCTUnwrap(page.range(of: "async function bootstrap()"))
        XCTAssertTrue(page[bootstrap.upperBound...].prefix(300).contains("instance !== serverInstance) forgetServer();"))
        let snapshot = try XCTUnwrap(page.range(of: "function applySnapshot(snapshot)"))
        XCTAssertTrue(page[snapshot.upperBound...].prefix(300).contains("snapshot.instance !== serverInstance) forgetServer();"))
    }

    // One stream per page brings what the tabs used to poll; the polls only
    // stand in while it is down, so an idle page asks for nothing.
    func testInspectorDataIsPushedAndPollingIsTheFallback() throws {
        XCTAssertTrue(page.contains(#"new EventSource("api/v1/events" + resume)"#))
        XCTAssertEqual(page.components(separatedBy: "new EventSource(").count - 1, 1, "one stream per page, not per tab")
        for topic in ["snapshot", "network", "logs", "state", "tests", "launches"] {
            XCTAssertTrue(page.contains(#"on("\#(topic)""#), "missing topic \(topic)")
        }
        for task in ["network", "logs", "state", "tests"] {
            let add = try XCTUnwrap(page.range(of: #"poller.add("\#(task)""#), "missing poll \(task)")
            let line = page[add.lowerBound...].prefix { $0 != "\n" }
            XCTAssertTrue(line.contains("polling"), "\(task) polls only while the stream is down")
        }
        let ax = try XCTUnwrap(page.range(of: #"poller.add("ax""#))
        XCTAssertTrue(page[ax.lowerBound...].prefix { $0 != "\n" }.contains("axTreeStale()"), "the tree is read when the screen changed")
    }

    func testThePageTalksToTheServersRoutes() {
        for route in ["\"api/v1/input/stream", "\"api/v1/input", "\"api/v1/screenshot", "\"api/v1/photos", "\"api/v1/input/paste-image",
                      "\"api/v1/network/events", "\"api/v1/mocks", "\"api/v1/launches", "\"api/v1/logs/capture", "\"api/v1/state/events",
                      "\"api/v1/ax/tree?raw=1", "\"api/v1/tests/definitions", "\"api/v1/tests/run", "\"api/v1/tests/run/stop", "\"config\"",
                      "\"api/v1/events", "\"api/v1/activity", "\"api/v1/recording", "\"api/v1/recording/stop", "\"api/v1/device"] {
            XCTAssertTrue(page.contains(route), "missing \(route)")
        }
        for action in [#"action: "button", name: "home""#, #"action: "shake""#, #"action: "terminate""#, #"action: "launch""#,
                       #"action: "software-keyboard""#, #"action: "hardware-keyboard", enabled: on"#, #"action: "paste", text"#] {
            XCTAssertTrue(page.contains(action), "missing \(action)")
        }
    }

    // The Device tab shows the settings as the device reports them and changes
    // them as the viewer, so a change lands in Activity as a person's.
    func testTheDeviceTabReadsTheSettingsAndChangesThemAsTheViewer() throws {
        XCTAssertTrue(page.contains(#"apiJSON("api/v1/device")"#))
        let post = try XCTUnwrap(page.range(of: "async function postDevice("))
        let body = page[post.upperBound...].prefix(400)
        XCTAssertTrue(body.contains(#"api("api/v1/device", { method: "POST""#))
        XCTAssertTrue(body.contains(#""X-SimTool-Source": "viewer""#))
        XCTAssertTrue(body.contains("manualInputAllowed("), "a change during someone else's run asks first")
        for action in ["appearance", "content-size", "increase-contrast", "debug", "memory-warning", "biometrics", "status-bar", "location", "push"] {
            XCTAssertTrue(page.contains(#"action: "\#(action)""#), "missing \(action)")
        }
        XCTAssertTrue(page.contains("/^Digit[1-8]$/"), "⌥7 opens the Device tab, ⌥8 Performance")
        for route in ["\"api/v1/app?bundleId=", "\"api/v1/app/reveal", "\"api/v1/app/install"] {
            XCTAssertTrue(page.contains(route), "missing \(route)")
        }
        XCTAssertTrue(page.contains(#"action: "rotate", name"#), "a turn goes as input")
        let config = try XCTUnwrap(page.range(of: "function applyConfig(config) {"))
        XCTAssertTrue(page[config.upperBound...].prefix(3000).contains(#"if (activeTab("device")) loadDeviceSettings();"#), "a tab open before the config came reads the app's card then")
    }

    // The camera is changed as the viewer, so it lands in Activity as a person's;
    // a camera the app has not taken yet offers a relaunch.
    func testTheDeviceTabSetsTheCamera() throws {
        XCTAssertTrue(page.contains(#"apiJSON("api/v1/camera")"#))
        let change = try XCTUnwrap(page.range(of: "async function changeCamera("))
        let body = page[change.upperBound...].prefix(500)
        XCTAssertTrue(body.contains("manualInputAllowed("))
        XCTAssertTrue(body.contains(#""X-SimTool-Source": "viewer""#))
        XCTAssertTrue(page.contains(#""X-SimTool-Filename": encodeURIComponent(file.name)"#))
        XCTAssertTrue(page.contains(#""api/v1/camera/webcam", { method: "POST""#))
        XCTAssertTrue(page.contains(#""api/v1/camera", { method: "DELETE" }"#))
        XCTAssertTrue(page.contains(#"devSectionWithHelp("camera", "Camera", cameraHelp,"#))
        XCTAssertTrue(page.contains(#"cameraRelaunch.hidden = !on || !deviceInfo.app"#))
        XCTAssertTrue(page.contains(#""Camera: the Mac's camera", "", () => useMacCamera("")"#), "the palette has it")
    }

    // The scales along the screen are the ruler's: measuring (and annotating)
    // shows them, picking does not.
    func testTheScalesAlongTheScreenGoWithMeasuring() throws {
        XCTAssertTrue(page.contains(".app.ax-measure .ruler, .app.annotating .ruler { display: block; }"))
        XCTAssertFalse(page.contains(".app.ax-pick .ruler"), "picking shows no scales")
        XCTAssertTrue(page.contains("if (!screen || !(axMeasureActive() || annotateActive())) { rulerX.innerHTML = \"\"; rulerY.innerHTML = \"\"; return; }"))
    }

    // A section's explanation is a popover behind a ? in its heading; the ?
    // never folds or unfolds the section, and the section shows the state alone.
    func testSectionsExplainThemselvesBehindAQuestionMark() throws {
        let help = try XCTUnwrap(page.range(of: "function helpButton(id, label, html) {"))
        let body = page[help.upperBound...].prefix(700)
        XCTAssertTrue(body.contains(#""aria-haspopup": "dialog""#))
        XCTAssertTrue(body.contains("event.preventDefault();"), "a click inside <summary> must not fold the section")
        XCTAssertTrue(body.contains("openPopover(button, html)"))
        XCTAssertTrue(page.contains(#"section.querySelector("summary").append(help);"#))
        for (name, id) in [("network", "help-network-conditions"), ("camera", "help-camera"), ("app", "help-app")] {
            XCTAssertTrue(page.contains(#"devSectionWithHelp("\#(name)", "#), "\(name) has its ?")
            XCTAssertTrue(page.contains(#"helpButton("\#(id)", "#), id)
        }
        XCTAssertFalse(page.contains("Drop an .app or an .ipa on the screen to install a build; images and videos go to Photos.\" }"), "the App section's hint moved to its ?")
        XCTAssertFalse(page.contains(#"networkScope"#), "the network section's scope line moved to its ?")
    }

    // Every section of the Device tab folds and starts folded; what a person
    // unfolds stays unfolded, and a command that leads into a section unfolds it.
    func testTheDeviceSectionsStartFolded() throws {
        let section = try XCTUnwrap(page.range(of: "function devSection(name, title, ...children) {"))
        XCTAssertTrue(page[section.upperBound...].prefix(400).contains(#"el("details", { class: "dev-sec", "data-sec": name, open: deviceSections[name] === true }"#))
        XCTAssertTrue(page.contains(#"const deviceSections = stored("device.sections", {});"#))
        XCTAssertTrue(page.contains(#"store("device.sections", deviceSections);"#))
        XCTAssertFalse(page.contains(#"el("section", { class: "dev-sec""#), "no section that does not fold")
        for name in ["appearance", "accessibility", "orientation", "rendering", "biometrics", "status-bar", "location", "network", "camera", "push", "app", "permissions", "keychain"] {
            XCTAssertTrue(page.contains(#"devSection("\#(name)", "#) || page.contains(#"devSectionWithHelp("\#(name)", "#), "missing section \(name)")
        }
        XCTAssertTrue(page.contains(#"openDeviceSection("push"); pushPayload.focus();"#))
        XCTAssertTrue(page.contains(#"openDeviceSection("permissions").scrollIntoView"#))
    }

    // Device sits after Accessibility; the ⌥ keys stay each tab's own, so
    // Tests and Activity keep ⌥5 and ⌥6.
    func testTheDeviceTabFollowsAccessibilityAndTheTabKeysStay() throws {
        let ax = try XCTUnwrap(page.range(of: #"id="tab-ax""#))
        let device = try XCTUnwrap(page.range(of: #"id="tab-device""#))
        let tests = try XCTUnwrap(page.range(of: #"id="tab-tests""#))
        XCTAssertTrue(ax.lowerBound < device.lowerBound && device.lowerBound < tests.lowerBound)
        XCTAssertTrue(page.contains(#"const TABS = ["network", "logs", "state", "ax", "device", "performance", "tests", "activity"];"#))
        XCTAssertTrue(page.contains(#"const TAB_KEYS = ["network", "logs", "state", "ax", "tests", "activity", "device", "performance"];"#))
        XCTAssertTrue(page.contains("openTab(TAB_KEYS[Number(event.code.slice(5)) - 1])"))
    }

    // One floating tip, moved along so it stays inside the window — a button at
    // an edge keeps its words — and drawn above its control where there is no room below.
    func testTooltipsStayInsideTheWindow() throws {
        XCTAssertTrue(page.contains(#"<div class="tip" id="tip" aria-hidden="true" hidden></div>"#))
        XCTAssertFalse(page.contains("content: attr(data-tip)"), "no tip drawn by CSS inside its control's box")
        let draw = try XCTUnwrap(page.range(of: "function drawTip()"))
        let body = page[draw.upperBound...].prefix(900)
        XCTAssertTrue(body.contains("innerWidth - box.width - TIP_MARGIN"))
        XCTAssertTrue(body.contains("anchor.top - TIP_GAP - box.height"))
        XCTAssertTrue(page.contains(#"document.addEventListener("focusin""#), "keyboard focus shows the tip too")
    }

    // Rotate Left and Right, as Simulator.app has them: a button under the device and ⌘← / ⌘→.
    func testTheDeviceTurnsFromUnderItAndFromTheKeyboard() throws {
        XCTAssertTrue(page.contains(#"id="rotateButton" aria-label="Rotate left""#))
        XCTAssertTrue(page.contains(#"aria-keyshortcuts="Meta+ArrowLeft Meta+ArrowRight""#))
        let keys = try XCTUnwrap(page.range(of: "Simulator.app's Rotate Left and Right; with the Mac keyboard connected"))
        XCTAssertTrue(page[keys.upperBound...].prefix(400).contains(#"rotateDevice(event.key === "ArrowLeft" ? "left" : "right")"#))
    }

    // A folder dropped on the screen is read before the first await, while the drop still holds it.
    func testFilesDroppedOnTheScreenAreReadWhileTheDropHoldsThem() throws {
        let drop = try XCTUnwrap(page.range(of: #"stageArea.addEventListener("drop""#))
        let handler = page[drop.upperBound...].prefix(600)
        XCTAssertTrue(handler.contains("webkitGetAsEntry"))
        XCTAssertTrue(handler.contains("manualInputAllowed("))
        XCTAssertTrue(page.contains(#"postFile("api/v1/app/install""#))
        XCTAssertTrue(page.contains("tarArchive(entries"))
    }

    // Screenshots and videos come with the device's bezel or as the screen
    // alone; a recording runs on the server, so every viewer shows it and a
    // reload keeps it, and the viewer that stops it downloads the video.
    func testScreenshotsAndRecordingsTakeTheFrameAndARecordingShowsWhileItRuns() throws {
        XCTAssertTrue(page.contains(#"id="recordButton" aria-label="Record video" data-tip="Record video" data-key="⌘R""#))
        XCTAssertTrue(page.contains(#"id="captureMenuButton" aria-haspopup="menu""#))
        XCTAssertTrue(page.contains(#"wireMenuButton($("captureMenuButton"), captureMenuItems);"#))
        XCTAssertTrue(page.contains(#"api("api/v1/screenshot" + (capture.bezel ? "?bezel=1" : ""))"#), "a screenshot takes the frame option")
        XCTAssertTrue(page.contains(#"body: JSON.stringify({ bezel: capture.bezel })"#), "a recording takes it when it starts")
        XCTAssertTrue(page.contains(#"bezel: stored("capture.bezel", false)"#), "the option is remembered per browser")
        let items = try XCTUnwrap(page.range(of: "function captureMenuItems()"))
        let menu = String(page[items.upperBound...].prefix(1800))
        XCTAssertTrue(menu.contains(#"label: "Screen only", radio: true"#))
        XCTAssertTrue(menu.contains(#"label: "With the device bezel", radio: true"#))
        XCTAssertTrue(page.contains(#"on("recording", applyRecordingTopic);"#), "every viewer hears the recording")
        XCTAssertTrue(page.contains("applyRecordingTopic(snapshot.recording || {});"))
        XCTAssertTrue(page.contains(#"saveFile("api/v1/recording/" + encodeURIComponent(recording.id) + "/video", name);"#), "the video is downloaded once saved")
        XCTAssertTrue(page.contains(#"event.code === "KeyR") { event.preventDefault(); if (!event.repeat) toggleRecording(); return; }"#), "⌘R records and stops, as in Simulator.app")
        XCTAssertTrue(page.contains(".tb-rec.recording .rec-dot {"), "a running recording is marked")
    }

    // A call's detail: Request and Response, as tabs or side by side, each in
    // sections that fold; bodies as trees that stay folded as a person left
    // them; a search that marks what it found and steps through it.
    func testTheNetworkDetailShowsRequestAndResponseAndTheSearchMarksWhatItFound() throws {
        XCTAssertTrue(page.contains(#"const tabs = [["request", "Request"], ["response", "Response"]]"#))
        XCTAssertTrue(page.contains(#"data-act="split" aria-pressed=""#), "request and response side by side")
        XCTAssertTrue(page.contains(#"split: stored("network.split", false)"#))
        XCTAssertTrue(page.contains(#"bodyView: stored("network.bodyView", "tree")"#))
        XCTAssertTrue(page.contains("const parsed = parseBodyTree(text);"), "bodies are read as trees")
        XCTAssertTrue(page.contains(#"networkView.detail.addEventListener("toggle", (domEvent) => {"#), "folds survive re-renders")
        XCTAssertTrue(page.contains("fields: NETWORK_FILTER_FIELDS,"), "url:, header:, body: … scope the search")
        XCTAssertTrue(page.contains("return matchesFilters(fields.all, chips, query.term, fields, query.field);"), "the search reads headers and bodies")
        XCTAssertTrue(page.contains(#"'<span class="tag tag-hit" title="'"#), "a call found only in its body says where")
        XCTAssertTrue(page.contains(#"data-act="next-match""#), "the marks can be stepped through")
        XCTAssertTrue(page.contains("patchPane(networkView.detail, event.id + \"|\" + (network.split ? \"split\" : network.detailTab),"), "polling keeps the pane's scroll")
    }

    // The columns of Logs and Network move by dragging their names, size by
    // dragging their edges, show or hide from the header's menu, and stay as a
    // person left them; Network's still sort on a click.
    func testTableColumnsMoveResizeAndAreRemembered() throws {
        XCTAssertTrue(page.contains("let layout = columnLayout(spec, stored(options.storeKey, null));"), "the layout is read back")
        XCTAssertTrue(page.contains("if (save) store(options.storeKey, layout);"), "and kept")
        XCTAssertTrue(page.contains(#"target.style.setProperty("--cols", gridTemplate(spec, layout, 0));"#))
        XCTAssertTrue(page.contains(#"aria-roledescription="movable column""#))
        XCTAssertTrue(page.contains(#"role="separator" aria-orientation="vertical" tabindex="0" data-resize=""#), "an edge sizes its column, from the keyboard too")
        XCTAssertTrue(page.contains("else if (ending.moved && ending.before != null) set(moveColumn(layout, ending.key, ending.before));"), "a drop moves the column")
        XCTAssertTrue(page.contains("if (event.altKey) { moveBy(cell.dataset.col, step); return; }"), "⌥←/⌥→ moves it without a mouse")
        for (table, key) in [("logs", "logs.columns"), ("network", "network.columns")] {
            XCTAssertTrue(page.contains(#"storeKey: "\#(key)","#), "\(table) keeps its own layout")
            XCTAssertTrue(page.contains("\(table)Header.attach(\(table)View.list);"), "\(table)'s rows follow its header")
        }
        XCTAssertTrue(page.contains(".log-grid { grid-template-columns: var(--cols,"))
        XCTAssertTrue(page.contains(".net-grid { grid-template-columns: var(--cols,"))
        XCTAssertTrue(page.contains("row.innerHTML = logsHeader.columns.map((column) => LOG_CELLS[column.key](entry, level, query)).join(\"\");"), "rows draw the header's order")
        XCTAssertTrue(page.contains("row.innerHTML = networkHeader.columns.map((column) => cells[column.key]()).join(\"\");"))
        XCTAssertTrue(page.contains("sort: { state: network.sort, dirs: { time: 1, name: 1, status: 1, size: -1, duration: -1 }"), "Network's columns still sort")
        let stored = try XCTUnwrap(page.range(of: "function stored(key, fallback) {"))
        XCTAssertTrue(page[stored.upperBound...].prefix(200).contains("try {"), "storage that throws leaves the default layout")
    }

    // The Home button is a phone's: a click goes home, a double-click opens the
    // app switcher — and a click waits out a double-click so the two never race.
    func testADoubleClickOnHomeOpensTheAppSwitcher() throws {
        XCTAssertTrue(page.contains(#"$("homeButton").addEventListener("click", homeButtonClicked);"#))
        let handler = try XCTUnwrap(page.range(of: "function homeButtonClicked(event) {"))
        let body = String(page[handler.upperBound...].prefix(400))
        XCTAssertTrue(body.contains("if (event.detail === 2) { openAppSwitcher(); return; }"))
        XCTAssertTrue(body.contains("homeClick = setTimeout(() => { homeClick = null; pressHome(); }, DOUBLE_CLICK_MS);"), "a single click goes home once no second one came")
        XCTAssertTrue(page.contains(#"action: "button", name: "app-switcher""#))
        XCTAssertTrue(page.contains(#"event.metaKey && event.ctrlKey && event.shiftKey && event.code === "KeyH") { event.preventDefault(); openAppSwitcher();"#), "⌃⇧⌘H, as Simulator.app's App Switcher")
    }

    // A person watching can tell what was done to the device, and by whom,
    // without opening anything: marks on the screen, the driver in the
    // toolbar, the last action under the device.
    func testWhatAgentsDoShowsOnTheScreenAndWhoDrivesIsSaid() {
        XCTAssertTrue(page.contains(#"<div class="activity-layer" id="activityLayer" aria-hidden="true"></div>"#), "marks are drawn over the screen")
        XCTAssertTrue(page.contains(#"<span class="driver-status" role="status" aria-live="polite"><button class="driver" type="button" id="driverChip""#), "the driver is announced")
        XCTAssertTrue(page.contains(#"id="readLast""#), "the last action stays under the device")
        XCTAssertTrue(page.contains(#""X-SimTool-Source": "viewer""#), "the viewer's own input is told apart from an agent's")
        XCTAssertTrue(page.contains(#"on("activity", (payload) => applyActivityTopic(payload, false));"#), "activity arrives on the event stream")
        XCTAssertTrue(page.contains("applyActivityTopic(snapshot.activity || {}, true);"), "the snapshot carries the feed")
        XCTAssertTrue(page.contains(#"poller.add("activity", 500, pollActivity, polling);"#), "the feed is polled only while the stream is down")
    }

    // Input from the page while a test or an agent drives the device asks
    // first, wherever it comes from: the finger, the wheel, the keys, the toolbar, a paste.
    func testManualInputAsksBeforeItLandsInSomeoneElsesRun() throws {
        XCTAssertTrue(page.contains("if (!manualInputAllowed()) { event.preventDefault(); return; }"), "the first touch asks")
        XCTAssertTrue(page.contains("(!wheel && !manualInputAllowed())"), "a wheel scroll asks")
        XCTAssertTrue(page.contains("if (!manualInputAllowed()) { keepFromPage(event); return; }"), "a key asks")
        XCTAssertTrue(page.contains("if (!manualInputAllowed(() => deviceAction(label, payload, done))) return;"), "toolbar actions ask, then run")
        XCTAssertTrue(page.contains("if (!manualInputAllowed(() => runPaste(label, send, failureHint))) return;"), "a paste asks, then runs")
        let guardBody = try XCTUnwrap(page.range(of: "function manualInputAllowed(proceed)"))
        XCTAssertTrue(page[guardBody.upperBound...].prefix(900).contains("confirmDestructive("), "asking is a confirmation, not a toast")
    }

    // A recording under review cuts Network, Logs and State to the step the
    // playhead is in, from the run's own evidence, and each step opens what it caused.
    func testReviewingARunFollowsThePlayheadIntoTheLists() throws {
        XCTAssertTrue(page.contains(#"api("api/v1/tests/" + encodeURIComponent(session.id) + "/evidence/""#), "the run's own evidence files")
        let transport = try XCTUnwrap(page.range(of: "if (current !== replayCurrentIndex) {"))
        XCTAssertTrue(page[transport.upperBound...].prefix(200).contains("refreshReview();"), "the window follows the playhead")
        XCTAssertTrue(page.contains("return reviewActive() ? reviewRows(\"network\", network.events)"), "Network reads the reviewed run")
        XCTAssertTrue(page.contains("return reviewActive() ? reviewRows(\"logs\", logs.entries)"), "Logs reads the reviewed run")
        XCTAssertTrue(page.contains("return reviewStateView(stateView);"), "State reads the reviewed run")
        XCTAssertTrue(page.contains(#"data-act="step-evidence""#), "a step opens what it caused")
    }

    // The toolbar is drawn with the page's own icons, never emoji, which every
    // system renders differently and screen readers read out as pictures.
    func testTheChromeHasNoEmoji() throws {
        let template = try XCTUnwrap(WebViewerAssets.files["viewer.html"])
        let emoji = template.unicodeScalars.filter { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
        XCTAssertEqual(String(String.UnicodeScalarView(emoji)), "", "emoji in web/viewer.html")
        XCTAssertTrue(template.contains(#"<symbol id="i-home""#))
        XCTAssertTrue(template.contains(#"id="homeButton" aria-label="Home""#), "icon buttons need a spoken name")
    }

    // Colours live in tokens on :root, so a theme restates the tokens and nothing else.
    func testEveryColourComesFromAToken() throws {
        let css = try XCTUnwrap(WebViewerAssets.files["viewer.css"])
        let rootEnd = try XCTUnwrap(css.range(of: "}", range: try XCTUnwrap(css.range(of: ":root {")).upperBound..<css.endIndex))
        let literal = try NSRegularExpression(pattern: #"(?<!href=")#[0-9a-fA-F]{3,8}\b|rgba?\(|light-dark\("#)
        for (name, text) in [("web/viewer.css after :root", String(css[rootEnd.upperBound...])), ("web/viewer.html", try XCTUnwrap(WebViewerAssets.files["viewer.html"]))] {
            let matches = literal.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { String(text[Range($0.range, in: text)!]) }
            XCTAssertEqual(matches, [], "colour literals in \(name)")
        }
    }

    // Each colour token carries its drafting-film (light) and graphite (dark)
    // value; only the device's own screen is the same in both.
    func testEveryColourTokenHasALightAndADarkValue() throws {
        let colour = try NSRegularExpression(pattern: #"#[0-9a-fA-F]{3,8}\b|rgba?\("#)
        let tokens = try colourTokens()
        XCTAssertGreaterThan(tokens.count, 40)
        for (name, value) in tokens where colour.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil && !name.hasPrefix("screen-") {
            XCTAssertTrue(value.contains("light-dark("), "--\(name) has one value for both themes: \(value)")
        }
        let css = WebViewer.asset("viewer.css")
        XCTAssertTrue(css.contains("color-scheme: light dark;"), "the page follows the system's appearance")
        XCTAssertTrue(css.contains(#":root[data-theme="light"] { color-scheme: light; }"#))
        XCTAssertTrue(css.contains(#":root[data-theme="dark"] { color-scheme: dark; }"#))
    }

    // WCAG AA in both themes: every ink that sets text reads at 4.5:1 or more on
    // every surface text sits on, and so do the inverted pairs — filled buttons,
    // tooltips and toasts, the Fault badge, words on the device's screen.
    func testEveryTextPairMeetsAAInBothThemes() throws {
        let tokens = try colourTokens()
        let inks = ["ink1", "ink2", "ink3", "accent", "course", "ok", "warn", "err", "json-str", "json-num", "json-lit"]
        var pairs = inks.flatMap { ink in ["g0", "g1", "g2", "g3"].map { (ink, $0) } }
        pairs += [("on-accent", "accent"), ("on-accent", "accent-hover"), ("g1", "ink1"), ("g1", "err"), ("screen-ink", "screen-black")]
        var failures: [String] = []
        for (dark, theme) in [(false, "light"), (true, "dark")] {
            for (text, surface) in pairs {
                let (foreground, background) = (try hex(tokens, text, dark: dark), try hex(tokens, surface, dark: dark))
                let ratio = contrast(foreground, background)
                if ratio < 4.5 { failures.append("\(theme): --\(text) \(foreground) on --\(surface) \(background) is \(String(format: "%.2f", ratio)):1") }
            }
        }
        XCTAssertEqual(failures, [])
    }

    // A pinned theme is on <html> before the body is parsed, so the page never
    // paints in the other theme first; the button names what it switches to.
    func testAPinnedThemeIsAppliedBeforeTheBody() throws {
        let html = WebViewer.html()
        let body = try XCTUnwrap(html.range(of: "<body>"))
        let head = html[..<body.lowerBound]
        XCTAssertTrue(head.contains(#"<script src="assets/js/theme.js"></script>"#), "theme.js runs while the head is parsed: in <head>, neither defer nor async")
        let theme = WebViewer.asset("js/theme.js")
        XCTAssertTrue(theme.contains(#"localStorage.getItem(THEME_KEY)"#))
        XCTAssertTrue(theme.contains("\napplyTheme();\n"), "the stored theme is applied while the head is parsed")
        XCTAssertTrue(page.contains(#"id="themeButton" aria-label="Switch to the light theme""#))
        XCTAssertTrue(page.contains(#"$("themeButton").addEventListener("click", toggleTheme);"#))
    }

    /// `--name` (without the dashes) → its value, from the token block on :root.
    private func colourTokens() throws -> [String: String] {
        let css = WebViewer.asset("viewer.css")
        let start = try XCTUnwrap(css.range(of: ":root {"))
        let end = try XCTUnwrap(css.range(of: "}", range: start.upperBound..<css.endIndex))
        let block = String(css[start.upperBound..<end.lowerBound])
        let declaration = try NSRegularExpression(pattern: #"--([\w-]+):\s*([^;]+);"#)
        var tokens: [String: String] = [:]
        for match in declaration.matches(in: block, range: NSRange(block.startIndex..., in: block)) {
            tokens[String(block[Range(match.range(at: 1), in: block)!])] = String(block[Range(match.range(at: 2), in: block)!])
        }
        return tokens
    }

    /// The token's hex colour in one theme: `light-dark(#light, #dark)` or a plain `#hex`.
    private func hex(_ tokens: [String: String], _ name: String, dark: Bool) throws -> String {
        let value = try XCTUnwrap(tokens[name], "no --\(name)")
        let colours = value.split(whereSeparator: { "(), ".contains($0) }).filter { $0.hasPrefix("#") }.map(String.init)
        let colour = try XCTUnwrap(colours.count == 2 ? colours[dark ? 1 : 0] : colours.first, "--\(name) is not a hex colour: \(value)")
        // #abc is #aabbcc.
        return colour.count == 4 ? "#" + colour.dropFirst().map { "\($0)\($0)" }.joined() : colour
    }

    private func contrast(_ a: String, _ b: String) -> Double {
        func luminance(_ hex: String) -> Double {
            let rgb = Int(hex.dropFirst(), radix: 16) ?? 0
            let linear = [rgb >> 16 & 255, rgb >> 8 & 255, rgb & 255].map { channel -> Double in
                let value = Double(channel) / 255
                return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    func testFocusIsAlwaysVisibleAndMotionCanBeReduced() throws {
        let css = try XCTUnwrap(WebViewerAssets.files["viewer.css"])
        XCTAssertTrue(css.contains(":focus-visible { outline: 2px solid var(--accent)"))
        XCTAssertTrue(css.contains("@media (prefers-reduced-motion: reduce)"))
    }

    // Deleting a run deletes its recording; deleting a launch section deletes it for every viewer.
    func testWhatCannotBeUndoneAsksFirst() throws {
        for marker in ["async function deleteSession(session) {", #"label: "Delete this launch's ""#, "async function clearNotes() {"] {
            let start = try XCTUnwrap(page.range(of: marker), "missing \(marker)")
            XCTAssertTrue(page[start.upperBound...].prefix(400).contains("confirmDestructive("), "\(marker) must confirm")
        }
    }

    // Annotating, the screen is the person's: a press, the wheel, a right-click
    // and the Mac keyboard's keys stop before the device. The notes are kept
    // per simulator in this browser, listed in the Accessibility tab's other
    // view, and the tree is read for them only while they need it.
    func testAnnotatingNeverTouchesTheDeviceAndTheNotesSurviveAReload() throws {
        let down = try XCTUnwrap(page.range(of: #"canvas.addEventListener("pointerdown", (event) => {"#))
        let handler = page[down.upperBound...].prefix(2600)
        let annotating = try XCTUnwrap(handler.range(of: "if (annotateActive()) { notePointerDown(event); return; }"))
        let measuring = try XCTUnwrap(handler.range(of: "if (axMeasureActive()) { event.preventDefault(); measurePointerDown(event); return; }"))
        let touching = try XCTUnwrap(handler.range(of: "touchStream.down("))
        XCTAssertLessThan(annotating.lowerBound, touching.lowerBound, "a press while annotating never reaches the device")
        XCTAssertLessThan(measuring.lowerBound, touching.lowerBound, "nor one while measuring")
        XCTAssertTrue(page.contains("if (notePointerUp(event)) return;"))
        XCTAssertTrue(page.contains("|| axPickActive() || axMeasureActive() || annotateActive() || !canTouch()"), "the wheel does not scroll the device")
        XCTAssertTrue(page.contains("if (modalOpen() || annotateActive()) return;"), "nor do the Mac keyboard's keys reach it")
        XCTAssertTrue(page.contains("if (annotateActive()) return;\n  if (axMeasureActive()) {"), "a right-click opens no device menu")
        XCTAssertTrue(page.contains(#"if (annotate.udid) store("annotations." + annotate.udid, annotate.items);"#))
        XCTAssertTrue(page.contains(#"const kept = stored("annotations." + udid, []);"#))
        XCTAssertTrue(page.contains("loadNotes(deviceInfo.udid);"), "a reload reads the simulator's notes back")
        XCTAssertTrue(page.contains("copyText(annotationsPrompt(annotate.items, noteContext())"), "Copy all copies the prompt logic.js builds")
        let ax = try XCTUnwrap(page.range(of: #"poller.add("ax""#))
        XCTAssertTrue(page[ax.lowerBound...].prefix { $0 != "\n" }.contains("(activeTab(\"ax\") || annotateActive())"))
        XCTAssertTrue(page.contains(#"segmented("Accessibility view", [["tree", "Tree"], ["notes", "Annotations"]]"#), "the list is a view of the Accessibility tab")
        XCTAssertFalse(page.contains(#"id="tab-notes""#), "not a tab of its own")
        XCTAssertTrue(page.contains(#"id="annotateButton" aria-pressed="false""#), "the toolbar toggles the mode")
        XCTAssertTrue(page.contains(#"<div class="note-pop" id="notePop" role="dialog""#))
        XCTAssertTrue(page.contains(#"if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) { event.preventDefault(); event.stopPropagation(); saveNotePop(); return; }"#), "⌘↵ adds")
    }

    func testTheMacClipboardPastesIntoTheSimulator() throws {
        XCTAssertTrue(page.contains(#"document.addEventListener("paste""#), "⌘V on the page pastes into the simulator")
        let handler = try XCTUnwrap(page.range(of: #"document.addEventListener("paste""#))
        XCTAssertTrue(page[handler.upperBound...].prefix(300).contains("if (isEditableTarget(event.target)) return;"), "the viewer's own fields keep their paste")
        XCTAssertTrue(page.contains("navigator.clipboard.readText()"), "browsers without clipboard.read() still paste text")
        XCTAssertTrue(page.contains("X-SimTool-Filename"), "uploads name the file")
        XCTAssertTrue(page.contains(#"<input id="photosFile" type="file" accept="image/*,video/*" multiple hidden>"#))
        XCTAssertTrue(page.contains("(await response.json()).error"), "failures carry the server's explanation")
    }

    // A run started from a terminal is visible here, with no Stop the server cannot honour.
    func testARunTheViewerCannotStopIsShownAsRunning() {
        XCTAssertTrue(page.contains("tests.run.stoppable === false"))
        XCTAssertTrue(page.contains("Running from a terminal"))
    }

    func testTheRecordingPlaysInTheScreensPlaceWithItsOwnTransport() {
        XCTAssertTrue(page.contains(#"<video class="replay-video" id="replayVideo" playsinline></video>"#))
        XCTAssertTrue(page.contains(#"id="backToLive""#))
        XCTAssertTrue(page.contains(#"role="slider""#), "the scrubber is a slider for keyboard and screen readers")
        XCTAssertTrue(page.contains(#"app.dataset.mode = "replay""#), "replay is a mode of the whole viewer")
        XCTAssertTrue(page.contains("/video"), "replay streams the session's video")
    }

    func testTheEmbeddedModelMarkerMatchesTheSerializer() {
        XCTAssertTrue(page.contains(#"const MODEL_ID_KEY = "$modelId";"#))
    }

    // Panes that polling re-renders keep focus and a text selection: the AX
    // detail every two seconds, Network's on every request, Tests' on every step.
    func testPolledPanesArePatchedNotRebuilt() {
        XCTAssertTrue(page.contains("function patchPane(node, key, html)"))
        for pane in ["patchPane(axView.detail", "patchPane(networkView.detail", #"patchPane(node, "test:""#, #"patchPane(node, "session:""#, "patchPane(stateBody"] {
            XCTAssertTrue(page.contains(pane), "\(pane) must go through patchPane")
        }
        XCTAssertFalse(page.contains(#"logsLevels.innerHTML = """#), "level buttons are made once")
    }

    func testBrowsingTestsNeverStartsARun() throws {
        let list = try XCTUnwrap(page.range(of: "const definitionList = createList("))
        let options = page[list.upperBound...].prefix(1400)
        let activate = try XCTUnwrap(options.range(of: "onActivate:"))
        XCTAssertFalse(options[activate.upperBound...].prefix(200).contains("runTest"), "Enter on a test focuses its Run button")
    }

    // Under the device: rotate and the keyboard's menu beside a foldable's poses. The
    // toolbar keeps the device's actions; the device and the app are named in the status bar.
    func testRotateAndTheKeyboardSitUnderTheDevice() throws {
        let html = WebViewer.asset("viewer.html")
        let bar = try XCTUnwrap(html.range(of: #"<div class="device-bar" id="deviceBar""#))
        let end = try XCTUnwrap(html.range(of: #"<div class="readout"#, range: bar.upperBound..<html.endIndex))
        let under = html[bar.upperBound..<end.lowerBound]
        for id in ["rotateButton", "foldGroup", "view3dButton", "keyboardButton"] {
            XCTAssertTrue(under.contains(#"id="\#(id)""#), "\(id) is under the device")
        }
        let toolbar = try XCTUnwrap(html.range(of: #"<header class="toolbar">"#))
        let toolbarEnd = try XCTUnwrap(html.range(of: "</header>", range: toolbar.upperBound..<html.endIndex))
        XCTAssertFalse(html[toolbar.upperBound..<toolbarEnd.lowerBound].contains("rotateButton"))
        for gone in [#"id="terminateButton""#, #"id="relaunchButton""#, #"id="deviceName""#] {
            XCTAssertFalse(html.contains(gone), "\(gone) is gone")
        }
        XCTAssertTrue(page.contains(#"$("rotateButton").hidden = !!screenState.foldable;"#), "a foldable turns as it folds")
    }

    // The status bar never cuts its last cells off: it drops facts the page has
    // elsewhere as the window narrows, and long words end in an ellipsis.
    func testTheStatusBarShedsCellsInsteadOfCuttingThemOff() throws {
        let css = WebViewer.asset("viewer.css")
        XCTAssertTrue(css.contains(".statusbar { container: status / inline-size;"))
        XCTAssertTrue(css.contains(".sb-text { display: block; flex: 0 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis;"))
        var last = css.startIndex
        for id in ["sbVersion", "sbUdid", "sbDevice"] {
            let rule = try XCTUnwrap(css.range(of: #"#\#(id) { display: none; }"#), "\(id) is shed")
            XCTAssertLessThan(last, rule.lowerBound, "\(id) goes after the ones before it")
            last = rule.lowerBound
        }
        // The server's address opens the process list: a narrow window keeps it.
        XCTAssertNil(css.range(of: "#sbServer { display: none; }"), "the way to the processes stays at any width")
        XCTAssertTrue(WebViewer.asset("viewer.html").contains(#"id="sbServer" aria-haspopup="dialog""#))
        XCTAssertTrue(WebViewer.asset("js/processes.js").contains(#"$("sbServer").addEventListener("click", openProcesses);"#))
        let html = WebViewer.asset("viewer.html")
        // Over the network the list opens too, read-only: no Kill on a row, no Kill all orphans.
        let processes = WebViewer.asset("js/processes.js")
        XCTAssertTrue(processes.contains("function processesCanStop() {\n  return !remote.overNetwork;\n}"))
        XCTAssertTrue(processes.contains("killOrphans.hidden = !canStop;"))
        XCTAssertTrue(processes.contains("(canStop\n      ? '<td class=\"procs-act\">"))
        XCTAssertTrue(processes.contains("if (!processesCanStop() || !data || procs.pending.has(pid)) return;"))
        XCTAssertFalse(WebViewer.asset("js/palette.js").contains("if (!remote.overNetwork) commands.push([\"SimTool\", \"terminal\""), "the palette opens the list over the network")
        for id in ["sbDevice", "sbApp", "sbMessage"] {
            XCTAssertNotNil(html.range(of: #"class="sb-cell sb-text[^"]*" id="\#(id)""#, options: .regularExpression), "\(id) ends in an ellipsis")
        }
    }

    // Tests and History: columns a person sizes and moves, kept per browser,
    // and a test's name too long for one line takes a second.
    func testTheTestsTablesHaveColumnsAPersonSizesAndNamesThatWrap() throws {
        let tests = WebViewer.asset("js/tests.js")
        XCTAssertTrue(tests.contains(#"spec: TEST_COLUMNS,\#n  storeKey: "tests.columns","#))
        XCTAssertTrue(tests.contains(#"spec: RUN_COLUMNS,\#n  storeKey: "tests.runs.columns","#))
        XCTAssertTrue(tests.contains("testsHeader.attach(testsView.list);"))
        XCTAssertTrue(tests.contains("runsHeader.attach(sessionContainer);"))
        XCTAssertTrue(tests.contains(#"row.innerHTML = testsHeader.columns.map((column) => cells[column.key]).join("");"#), "a row draws the header's order")
        XCTAssertTrue(tests.contains(#"row.innerHTML = runsHeader.columns.map((column) => cells[column.key]).join("");"#))
        let css = WebViewer.asset("viewer.css")
        XCTAssertTrue(css.contains(".test-grid { grid-template-columns: var(--cols, "))
        XCTAssertTrue(css.contains(".hist-grid { grid-template-columns: var(--cols, "))
        XCTAssertTrue(css.contains(".row.test-grid { height: auto; min-height: 36px;"), "a row is as tall as its name")
        XCTAssertTrue(css.contains(".t-name b { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; overflow: hidden; white-space: normal;"), "two lines, then an ellipsis")
        let list = WebViewer.asset("js/list.js")
        XCTAssertTrue(list.contains(#"if (isFixedColumn(spec, column.key)) return '<span class="cell col-fixed "#), "the mark and Run have no name to drag")
    }

    // Same-specificity rules: the narrow-width ones must come after the base rules to win.
    func testTheToolbarShedsWordsAfterItsBaseRules() throws {
        let css = WebViewer.asset("viewer.css")
        let base = try XCTUnwrap(css.range(of: ".driver-short { display: none"))
        let narrow = try XCTUnwrap(css.range(of: "@container bar (max-width: 560px)"))
        XCTAssertLessThan(base.lowerBound, narrow.lowerBound)
        XCTAssertNil(css.range(of: "@container bar", range: css.startIndex..<base.lowerBound), "a container rule above the base rules loses to them")
    }
}
