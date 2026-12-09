import JavaScriptCore
@testable import SimToolWeb
import XCTest

// web/js/logic.js holds everything the viewer decides without the browser:
// what a status means, what a filter keeps, what changed in a model, where a
// step sits in a recording, what to copy. It runs here on its own.
final class WebViewerLogicTests: XCTestCase {
    private func makeContext(file: StaticString = #filePath, line: UInt = #line) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in
            XCTFail("JS exception: \(exception?.toString() ?? "?")", file: file, line: line)
        }
        context.evaluateScript(WebViewer.asset("js/logic.js"))
        return context
    }

    private func value(_ context: JSContext, _ expression: String) -> String {
        context.evaluateScript(expression)?.toString() ?? ""
    }

    // MARK: - Network status

    // A dropped .app goes up as a tar the server's tar unpacks: ustar headers
    // with octal fields and a checksum, a pax record for a long path,
    // executable files, and two empty blocks at the end.
    func testADroppedAppIsATarTheServerCanUnpack() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var tar = tarArchive([{ path: "My.app", bytes: null }, { path: "My.app/Info.plist", bytes: new Uint8Array([60, 63]) },
                              { path: "My.app/" + "d/".repeat(60) + "f", bytes: new Uint8Array([1]) }], 0);
        function text(at, length) { var s = ""; for (var i = at; i < at + length && tar[i]; i++) s += String.fromCharCode(tar[i]); return s; }
        function sum(at) { var total = 0; for (var i = at; i < at + 512; i++) total += (i >= at + 148 && i < at + 156) ? 32 : tar[i]; return total; }
        """)
        XCTAssertEqual(value(context, "tar.length % 512"), "0")
        XCTAssertEqual(value(context, "text(0, 100)"), "My.app/")
        XCTAssertEqual(value(context, "String.fromCharCode(tar[156])"), "5")
        XCTAssertEqual(value(context, "text(257, 5)"), "ustar")
        XCTAssertEqual(value(context, "parseInt(text(148, 6), 8) === sum(0)"), "true")
        XCTAssertEqual(value(context, "text(512, 100)"), "My.app/Info.plist")
        XCTAssertEqual(value(context, "text(512 + 100, 7)"), "0000755")
        XCTAssertEqual(value(context, "parseInt(text(512 + 124, 11), 8)"), "2")
        XCTAssertEqual(value(context, "text(1024, 2)"), "<?")
        // The long path: a pax header ("x") whose record names it in full.
        XCTAssertEqual(value(context, "String.fromCharCode(tar[1536 + 156])"), "x")
        XCTAssertEqual(value(context, #"/^\d+ path=My\.app\/(d\/){60}f\n$/.test(text(2048, 512))"#), "true")
        XCTAssertEqual(value(context, "parseInt(text(2048, 4), 10) === text(2048, 512).length"), "true")
        XCTAssertEqual(value(context, "Array.prototype.slice.call(tar, tar.length - 1024).every(function (b) { return b === 0; })"), "true")
    }

    func testADropIsMediaABuildOrNothing() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "dropKind('Shot.PNG', '', false)"), "media")
        XCTAssertEqual(value(context, "dropKind('clip.mov', 'video/quicktime', false)"), "media")
        XCTAssertEqual(value(context, "dropKind('Build.ipa', '', false)"), "ipa")
        XCTAssertEqual(value(context, "dropKind('My.app', '', true)"), "app")
        XCTAssertEqual(value(context, "dropKind('Folder', '', true)"), "none")
        XCTAssertEqual(value(context, "dropKind('notes.txt', 'text/plain', false)"), "none")
    }

    // MARK: - Pictures

    // A body is a picture by its bytes — the start a log holds is enough —
    // whatever its Content-Type says.
    func testAPictureIsToldByTheStartOfItsBase64() throws {
        let context = try makeContext()
        // The start of a WebP icon as a static file server sent it, binary/octet-stream.
        XCTAssertEqual(value(context, "imageTypeOfBase64('UklGRqACAABXRUJQVlA4WAoAAAAQAAAARwAARwAAQUxQSAsCAAABgFVrb9jGEMwgYdBAMAQzqBk0')"), "image/webp")
        XCTAssertEqual(value(context, "imageTypeOfBase64('iVBORw0KGgoAAAANSUhEUgAA')"), "image/png")
        XCTAssertEqual(value(context, "imageTypeOfBase64('/9j/4AAQSkZJRgABAQ')"), "image/jpeg")
        XCTAssertEqual(value(context, "imageTypeOfBase64('R0lGODlhAQABAIAAAP')"), "image/gif")
        XCTAssertEqual(value(context, "imageTypeOfBase64('AAAAHGZ0eXBhdmlmAAAAAGF2aWY=')"), "image/avif")
        XCTAssertEqual(value(context, "imageTypeOfBase64('eyJuYW1lIjoiQk1XIn0=')"), "", "JSON is no picture")
        XCTAssertEqual(value(context, "imageTypeOfBase64('')"), "")
        XCTAssertEqual(value(context, "base64Length('UklGRqACAABXRUJQ')"), "12")
        XCTAssertEqual(value(context, "imageFormatName('image/webp')"), "WebP")
    }

    func testAnSVGIsToldByItsTypeOrItsRoot() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "isSVGText('<?xml version=\"1.0\"?>\\n<!-- icon --><!DOCTYPE svg><svg xmlns=\"http://www.w3.org/2000/svg\"></svg>', '')"), "true")
        XCTAssertEqual(value(context, "isSVGText('whatever', 'image/svg+xml; charset=utf-8')"), "true")
        XCTAssertEqual(value(context, "isSVGText('<html><svg></svg></html>', 'text/html')"), "false")
        XCTAssertEqual(value(context, "isSVGText('<svgx>', '')"), "false")
    }

    // MARK: - Sound and video

    // A body is sound or video by its bytes, as a picture is; a picture in the
    // same container (AVIF, HEIC) stays a picture.
    func testSoundAndVideoAreToldByTheStartOfTheirBase64() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "mediaTypeOfBase64('AAAAIGZ0eXBpc29tAAACAGlzb21pc28y')"), "video/mp4")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('AAAAFGZ0eXBxdCAgAAAAAHF0ICA=')"), "video/quicktime")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('AAAAHGZ0eXBNNEEgAAAAAE00QSA=')"), "audio/mp4")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('GkXfo59ChoEBQveBAULygQRC84EI')"), "video/webm")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('SUQzBAAAAAAAI1RTU0UAAAAPAAAD')"), "audio/mpeg")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('//uQZAAAAAAA')"), "audio/mpeg", "an MP3 frame without a tag")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('//FQgAA/')"), "audio/aac")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('UklGRiQAAABXQVZFZm10IBAAAAAB')"), "audio/wav")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('T2dnUwACAAAAAAAAAAA=')"), "audio/ogg")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('ZkxhQwAAACIQABAA')"), "audio/flac")
        // Pictures and text are neither.
        XCTAssertEqual(value(context, "mediaTypeOfBase64('AAAAHGZ0eXBhdmlmAAAAAGF2aWY=')"), "")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('UklGRqACAABXRUJQVlA4WAoAAAAQ')"), "")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('/9j/4AAQSkZJRgABAQ')"), "")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('eyJuYW1lIjoiQk1XIn0=')"), "")
        XCTAssertEqual(value(context, "mediaTypeOfBase64('')"), "")
    }

    // The eye after a link plays it only when the link is straight to a sound
    // or a video, and says which.
    func testALinkToSoundOrVideoIsOneWhosePathEndsInSuchAnExtension() throws {
        let context = try makeContext()
        for (link, type) in [("https://cdn.example/clips/intro.mp4", "video/mp4"), ("http://cdn.example/a/b.MOV?sig=1", "video/quicktime"), ("https://cdn.example/x.webm#t=3", "video/webm"),
                             ("https://cdn.example/tones/ping.mp3", "audio/mpeg"), ("https://cdn.example/a.m4a", "audio/mp4"), ("https://cdn.example/a.wav", "audio/wav")] {
            XCTAssertEqual(value(context, "mediaLinkType('\(link)')"), type, link)
        }
        for other in ["https://cdn.example/x.mp4.html", "https://cdn.example/", "ftp://cdn.example/a.mp3", "intro.mp4", "https://cdn.example/a.mp4 and more", "https://cdn.example/mp4", "https://cdn.example/clips/{id}/a.mp4", "https://cdn.example/a.webp"] {
            XCTAssertEqual(value(context, "mediaLinkType('\(other)')"), "", other)
        }
        XCTAssertEqual(value(context, "mediaLabel('video/mp4')"), "Play the MP4 video")
        XCTAssertEqual(value(context, "mediaLabel('audio/mpeg')"), "Play the MP3 sound")
        XCTAssertEqual(value(context, "mediaLabel('audio/mpeg', true)"), "Play the sound this link points to")
        XCTAssertEqual(value(context, "formatMediaDuration(7.4)"), "0:07")
        XCTAssertEqual(value(context, "formatMediaDuration(205)"), "3:25")
        XCTAssertEqual(value(context, "formatMediaDuration(3723)"), "1:02:03")
        XCTAssertEqual(value(context, "formatMediaDuration(Infinity)"), "", "a live stream has no length")
    }

    // The viewer lets go of the lines a mute covers as the server does: the
    // subsystem and the category whole, the text anywhere, all without case.
    func testAMuteCoversTheLinesTheServerLeavesOut() throws {
        let context = try makeContext()
        let line = "{subsystem: 'com.example.app', category: 'Network', message: 'Stream received message: Prices'}"
        for rule in ["{category: 'network'}", "{subsystem: 'COM.EXAMPLE.APP'}", "{contains: 'STREAM RECEIVED'}", "{category: 'Network', contains: 'Prices'}"] {
            XCTAssertEqual(value(context, "String(logMuteMatches(\(rule), \(line)))"), "true", rule)
        }
        for rule in ["{category: 'Net'}", "{subsystem: 'com.example'}", "{category: 'Network', contains: 'Orders'}", "{}", "{contains: ''}", "null"] {
            XCTAssertEqual(value(context, "String(logMuteMatches(\(rule), \(line)))"), "false", rule)
        }
        XCTAssertEqual(value(context, "String(logMuteMatches({category: 'Network'}, {message: 'no category'}))"), "false")
        XCTAssertEqual(value(context, "logMuteLabel({subsystem: 'com.example.app', category: 'Network', contains: 'Stream received'})"), "com.example.app · Network · “Stream received”")
        XCTAssertEqual(value(context, "logMutesYaml([{id: 'm1', category: 'Network', contains: 'Stream \"received\"', source: 'server'}, {subsystem: 'com.example.analytics'}])"), """
        logs:
          mute:
            - category: "Network"
              contains: "Stream \\"received\\""
            - subsystem: "com.example.analytics"

        """)
    }

    // An eye goes after a link straight to a picture, not after any link.
    func testALinkToAPictureIsOneWhosePathEndsInAPicturesExtension() throws {
        let context = try makeContext()
        for link in ["https://cdn.example/static/icons/x3/transfer.webp", "http://cdn.example/a/b.PNG?v=3", "https://cdn.example/x.jpeg#top", "https://cdn.example/logo.svg"] {
            XCTAssertEqual(value(context, "isImageLink('\(link)')"), "true", link)
        }
        for other in ["https://cdn.example/x.webp.html", "https://cdn.example/", "ftp://cdn.example/a.png", "transfer.webp", "https://cdn.example/a.png and more", "https://cdn.example/png", "https://cdn.example/cards/{size}/card.webp"] {
            XCTAssertEqual(value(context, "isImageLink('\(other)')"), "false", other)
        }
    }

    func testHTTPStatusSeverityFollowsTheStatusClass() throws {
        let context = try makeContext()
        func severity(_ code: Int) -> String {
            value(context, "networkStatus({ protocol: 'http', response: { statusCode: \(code) } }).severity")
        }
        XCTAssertEqual(severity(200), "ok")
        XCTAssertEqual(severity(204), "ok")
        XCTAssertEqual(severity(304), "info", "not modified is not a warning")
        XCTAssertEqual(severity(404), "warn")
        XCTAssertEqual(severity(500), "err")
        XCTAssertEqual(value(context, "JSON.stringify(networkStatus({ protocol: 'http', error: { message: 'timed out' } }))"),
                       #"{"text":"Failed","severity":"err","title":"timed out"}"#)
        XCTAssertEqual(value(context, "networkStatus({ protocol: 'http' }).severity"), "pending")
    }

    func testGRPCCodesAreNamedAndSplitIntoClientAndServerFailures() throws {
        let context = try makeContext()
        func status(_ code: String) -> String {
            value(context, "(s => s.text + ' ' + s.severity)(networkStatus({ protocol: 'grpc', response: { grpcStatusCode: '\(code)' } }))")
        }
        XCTAssertEqual(status("0"), "OK ok")
        XCTAssertEqual(status("5"), "NOT_FOUND warn")
        XCTAssertEqual(status("16"), "UNAUTHENTICATED warn")
        XCTAssertEqual(status("13"), "INTERNAL err")
        XCTAssertEqual(status("14"), "UNAVAILABLE err")
        XCTAssertEqual(value(context, "networkStatus({ protocol: 'grpc', response: { grpcStatusCode: '13', grpcStatusMessage: 'upstream reset' } }).title"),
                       "INTERNAL — upstream reset")
    }

    func testFailuresAndClientProblemsAreCountedApartAsTheirRowsAreColoured() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var calls = [
          { protocol: 'http', response: { statusCode: 200 } },
          { protocol: 'http', response: { statusCode: 404 } },
          { protocol: 'grpc', response: { grpcStatusCode: '16' } },
          { protocol: 'grpc', response: { grpcStatusCode: '13' } },
          { protocol: 'http', error: { message: 'timed out' } }
        ];
        """)
        XCTAssertEqual(value(context, "networkMarks(calls).map(m => m.tone + ':' + m.count).join(' ')"), "err:2 warn:2")
        XCTAssertEqual(value(context, "calls.filter(isNetworkProblem).length"), "4", "the Problems filter keeps both")
    }

    func testCopyCommandsReproduceTheRequest() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var http = { protocol: 'http', request: { method: 'POST', url: 'https://api.example.com/v2/cart/items', headers: { accept: 'application/json' }, bodyPreview: '{"qty":1}' },
                     response: { statusCode: 201, bodyPreview: '{ "cartId": "k-1" }' } };
        var grpc = { protocol: 'grpc', request: { path: '/shop.v1.Promo/GetPromotions', grpcService: 'shop.v1.Promo', grpcMethod: 'GetPromotions', grpcAuthority: 'grpc.example.com:443', metadata: { 'x-client': '3.4' }, bodyPreview: '{}' },
                     response: { grpcStatusCode: '14' } };
        """)
        XCTAssertEqual(value(context, "curlCommand(http)"),
                       "curl \\\n  -X POST \\\n  'https://api.example.com/v2/cart/items' \\\n  -H 'accept: application/json' \\\n  --data-raw '{\"qty\":1}'")
        XCTAssertEqual(value(context, "grpcurlCommand(grpc)"),
                       "grpcurl \\\n  -H 'x-client: 3.4' \\\n  -d '{}' \\\n  grpc.example.com:443 \\\n  shop.v1.Promo/GetPromotions")
        // A mock entry a YAML test can paste: the answer it got, or the error.
        // The method's full name when the call says its service: `*/Name` matches its other versions too.
        XCTAssertEqual(value(context, "mockYaml(grpc)"), "mocks:\n  - method: \"/shop.v1.Promo/GetPromotions\"\n    error: unavailable")
        // SimTool's proxy: without schemas the message's own bytes, an error's message, HTTP by host and status.
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcMethod: 'GetAvatar' }, response: { grpcStatusCode: '0', bodyPreview: '{\\n  \"1\": \"hello\"\\n}' }, rawMetadata: { source: 'proxy', schema: 'none', responseBase64: 'CgVoZWxsbw==' } })"),
                       "mocks:\n  - method: \"*/GetAvatar\"\n    bodyBase64: \"CgVoZWxsbw==\"")
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcMethod: 'Get' }, response: { grpcStatusCode: '5', grpcStatusMessage: 'no user' }, rawMetadata: { source: 'proxy' } })"),
                       "mocks:\n  - method: \"*/Get\"\n    error: notFound\n    message: \"no user\"")
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcMethod: 'Get' }, response: { grpcStatusCode: '0', bodyPreview: '{\"name\": \"<redacted>\"}' }, rawMetadata: { source: 'proxy', schema: 'pkg.Profile' } })"),
                       "mocks:\n  - method: \"*/Get\"\n    # left out, the log hides them: name — add the values the test needs\n    body: {}")
        // A hidden message, or elements of a repeated field, are left out too — "<redacted>" in their place is refused.
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcService: 'pkg.v3.Users', grpcMethod: 'Get' }, response: { grpcStatusCode: '0', bodyPreview: '{\"name\": \"A\", \"birth\": \"<redacted>\", \"cards\": [\"<redacted>\", \"<redacted>\"], \"inner\": {\"pin\": \"<redacted>\", \"ok\": true}}' }, rawMetadata: { source: 'proxy', schema: 'pkg.Profile' } })"),
                       "mocks:\n  - method: \"/pkg.v3.Users/Get\"\n    # left out, the log hides them: birth, cards[], inner.pin — add the values the test needs\n    body: {\"name\":\"A\",\"cards\":[],\"inner\":{\"ok\":true}}")
        // A call cut off without an answer: a reset through the proxy, `unavailable` for an app's own mocks.
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcService: 'pkg.v1.Svc', grpcMethod: 'Get' }, error: { domain: 'proxy', message: 'cut off by mock m-1' }, rawMetadata: { source: 'proxy' } })"),
                       "mocks:\n  - method: \"/pkg.v1.Svc/Get\"\n    reset: true")
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcService: 'pkg.v1.Svc', grpcMethod: 'Get' }, error: { domain: 'NSURLErrorDomain', message: 'timed out' } })"),
                       "mocks:\n  - method: \"/pkg.v1.Svc/Get\"\n    error: unavailable")
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'http', request: { method: 'GET', host: 'api.example.com', path: '/v1/feed' }, error: { domain: 'proxy', message: 'the backend closed the connection' }, rawMetadata: { source: 'proxy' } })"),
                       "mocks:\n  - method: \"/v1/feed\"\n    host: \"api.example.com\"\n    protocol: \"http\"\n    reset: true")
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'http', request: { method: 'GET', host: 'api.example.com', path: '/v1/profile', url: 'https://api.example.com/v1/profile' }, response: { statusCode: 503, bodyPreview: '{\"error\": \"maintenance\"}' }, rawMetadata: { source: 'proxy' } })"),
                       "mocks:\n  - method: \"/v1/profile\"\n    host: \"api.example.com\"\n    status: 503\n    body: {\"error\":\"maintenance\"}")
        XCTAssertEqual(value(context, "mockYaml({ protocol: 'grpc', request: { grpcMethod: 'List' }, response: { grpcStatusCode: '0', bodyPreview: '{ \"items\": [] }' } })"),
                       "mocks:\n  - method: \"*/List\"\n    body: {\"items\":[]}")
    }

    // A call can arrive twice — pushed, then replayed after a reconnect — and
    // its id says it is the same call.
    func testPushedCallsReplaceTheirIdAndKeepOnlyTheNewest() throws {
        let context = try makeContext()
        context.evaluateScript("var held = [{ id: 'a', n: 1 }, { id: 'b', n: 1 }];")
        XCTAssertEqual(value(context, "mergeNetworkEvents(held, [{ id: 'b', n: 2 }, { id: 'c', n: 1 }], 10).map(e => e.id + e.n).join()"), "a1,b2,c1")
        XCTAssertEqual(value(context, "mergeNetworkEvents(held, [{ id: 'c' }, { id: 'd' }], 3).map(e => e.id).join()"), "b,c,d", "the oldest goes first")
        XCTAssertEqual(value(context, "mergeNetworkEvents(held, undefined, 10).length"), "2")
        XCTAssertEqual(value(context, "held.map(e => e.n).join()"), "1,1", "what the page held is not changed under it")
    }

    // MARK: - Any protocol, and streams as sessions

    // The filter offers HTTP and gRPC, then whatever else the app's logger reported.
    func testAnyProtocolIsNamedAndOffered() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "[protocolLabel('websocket'), protocolLabel('grpc'), protocolLabel('mqtt'), protocolLabel('tcp'), protocolLabel('graphql'), protocolLabel('custom-rpc')].join()"),
                       "WS,gRPC,MQTT,TCP,GraphQL,custom-rpc")
        XCTAssertEqual(value(context, "networkProtocols([{ protocol: 'websocket' }, { protocol: 'http' }, { protocol: 'amqp' }, { protocol: 'websocket' }]).join()"), "http,grpc,amqp,websocket")
    }

    // A call of a protocol SimTool knows nothing of reads by its operation and
    // the status the app gave it; finished without an error, it is fine.
    func testACallOfAnotherProtocolReadsAsTheAppReportedIt() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var gql = { protocol: 'graphql', request: { method: 'query Profile', url: 'https://api.example.test/graphql', host: 'api.example.test' }, response: { status: 'OK', headers: {}, metadata: {} } };
        var tcp = { protocol: 'tcp', request: { path: '10.0.0.1:9000' }, response: null, error: { message: 'Connection refused' } };
        """)
        XCTAssertEqual(value(context, "var s = networkStatus(gql); s.text + '|' + s.severity"), "OK|ok")
        XCTAssertEqual(value(context, "networkStatus(tcp).severity"), "err")
        XCTAssertEqual(value(context, "networkStatus({ protocol: 'mqtt', request: {} }).severity"), "pending")
        // JavaScriptCore has no URL: where a URL went reads whole here, as host and path in a browser.
        XCTAssertEqual(value(context, "requestName(gql) + '|' + requestWhere(gql).endsWith('api.example.test/graphql')"), "query Profile|true")
        XCTAssertEqual(value(context, "requestName(tcp) + '|' + requestWhere(tcp) + '|' + chipPathForEvent(tcp)"), "10.0.0.1:9000|10.0.0.1:9000|10.0.0.1:9000")
    }

    // A session's events become one row, in the order the logger numbered them;
    // the same events next time are the same row.
    func testAStreamSessionIsOneRowOfItsEventsInOrder() throws {
        let context = try makeContext()
        context.evaluateScript("""
        function frame(id, seq, at, stream, extra) {
          return Object.assign({ id: id, protocol: 'websocket', timestamp: '2026-01-01T00:00:0' + at + '.000Z', launchId: 3,
            request: { url: 'wss://chat.example.test/connection/websocket', host: 'chat.example.test', headers: {} },
            stream: Object.assign({ sessionId: 's1', sequence: seq, subprotocol: 'chat-v2', metadata: {} }, stream) }, extra || {});
        }
        var events = [
          { id: 'call', protocol: 'http', timestamp: '2026-01-01T00:00:00.500Z', request: {} },
          frame('b', 1, 2, { kind: 'connected' }),
          frame('a', 0, 1, { kind: 'connecting' }, { request: { url: 'wss://chat.example.test/connection/websocket', host: 'chat.example.test', headers: { Origin: 'app' } } }),
          frame('c', 2, 3, { kind: 'subscribed', channel: 'chat:1' }),
          frame('d', 3, 4, { kind: 'message', direction: 'in', channel: 'chat:1', payloadPreview: '{"text":"hi"}', payloadByteCount: 13 }),
          frame('e', 4, 5, { kind: 'publish', direction: 'out', channel: 'chat:1', payloadPreview: '{"text":"yo"}', payloadByteCount: 13 }),
          frame('f', 5, 6, { kind: 'message', direction: 'in', channel: 'chat:1', payloadPreview: 'AAEC', payloadEncoding: 'base64', payloadByteCount: 3 })
        ];
        var items = networkItems(events);
        var session = items[1];
        """)
        XCTAssertEqual(value(context, "items.map(i => i.id).join()"), "call,stream:s1")
        XCTAssertEqual(value(context, "session.frames.map(f => f.id).join()"), "a,b,c,d,e,f")
        XCTAssertEqual(value(context, "[session.protocol, session.subprotocol, session.launchId, session.durationMilliseconds, session.request.headers.Origin].join()"), "websocket,chat-v2,3,5000,app")
        XCTAssertEqual(value(context, "[requestName(session), requestWhere(session).endsWith('chat.example.test/connection/websocket · chat-v2'), messageByteCount(session, 'request'), networkSize(session)].join('|')"),
                       "websocket|true|13|16")
        XCTAssertEqual(value(context, "var s = networkStatus(session); s.text + '|' + s.severity"), "Open · 1 ch|ok")
        XCTAssertEqual(value(context, "frameSummary(session.frames[5]) + '|' + frameSummary(session.frames[3])"), "Binary · 3 B|{\"text\":\"hi\"}")
        XCTAssertEqual(value(context, "networkItems(events, new Map([['stream:s1', session]]))[1] === session"), "true")
        XCTAssertEqual(value(context, "networkItems(events.slice(0, 5), new Map([['stream:s1', session]]))[1] === session"), "false", "a new event makes a new row")
        XCTAssertEqual(value(context, "var fields = networkSearchFields(session); networkHits(fields, 'chat:1').join(',')"), "channel")
        XCTAssertEqual(value(context, "networkHits(fields, 'yo').join(',') + '|' + networkHits(fields, 'hi').join(',')"), "request body|response body")
    }

    // A session reads from its connection's last lifecycle event; how a close
    // reads depends on its protocol's codes.
    func testAStreamSessionsStateFollowsItsConnection() throws {
        let context = try makeContext()
        context.evaluateScript("""
        function session(protocol, kinds) {
          return { protocol: protocol, frames: kinds.map((stream, index) => ({ id: String(index), stream: Object.assign({ sequence: index, metadata: {} }, stream), error: stream.error })) };
        }
        function status(protocol, kinds) { var s = networkStatus(session(protocol, kinds)); return s.text + '|' + s.severity; }
        """)
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'connecting' }])"), "Connecting…|pending")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'connected' }, { kind: 'disconnected', code: 1000 }])"), "Closed 1000|info")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'connected' }, { kind: 'disconnected', code: 1006 }])"), "Closed 1006|err")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'connected' }, { kind: 'disconnected', code: 4001 }])"), "Closed 4001|warn")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'connected' }, { kind: 'error', reason: 'reset' }])"), "Failed|err")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'disconnected' }, { kind: 'connecting' }, { kind: 'connected' }])"), "Open|ok", "a reconnect opens it again")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'connected' }, { kind: 'subscriptionError', channel: 'chat:2', code: 103 }])"), "Open|warn")
        XCTAssertEqual(value(context, "status('websocket', [{ kind: 'message', direction: 'in' }])"), "Open|ok", "only messages: it is open")
        XCTAssertEqual(value(context, "status('grpc', [{ kind: 'disconnected', code: 0 }]) + ' ' + status('grpc', [{ kind: 'disconnected', code: 14 }]) + ' ' + status('grpc', [{ kind: 'disconnected', code: 7 }])"),
                       "Closed 0|info Closed 14|err Closed 7|warn")
        XCTAssertEqual(value(context, "status('mqtt', [{ kind: 'disconnected', code: 5 }])"), "Closed 5|info", "a code of another protocol says nothing")
        XCTAssertEqual(value(context, "isNetworkProblem(session('websocket', [{ kind: 'error' }]))"), "true")
    }

    // The page keeps as many calls and, apart from them, as many stream events as the server.
    func testStreamEventsAreCappedApartFromCalls() throws {
        let context = try makeContext()
        context.evaluateScript("var held = [{ id: 'c1' }, { id: 'f1', stream: {} }, { id: 'c2' }, { id: 'f2', stream: {} }];")
        XCTAssertEqual(value(context, "mergeNetworkEvents(held, [{ id: 'f3', stream: {} }, { id: 'c3' }], 2, 2).map(e => e.id).join()"), "c2,f2,f3,c3")
        XCTAssertEqual(value(context, "mergeNetworkEvents(held, [{ id: 'f3', stream: {} }], 5, 5).length"), "5")
    }

    // MARK: - A call's detail

    func testAJSONBodyIsATreeOfKeysAndItems() throws {
        let context = try makeContext()
        context.evaluateScript(#"var tree = parseBodyTree('{"user":{"id":42,"vip":true,"note":null},"tags":["a","b"]}');"#)
        XCTAssertEqual(value(context, "tree.format + ' ' + tree.complete"), "json true")
        XCTAssertEqual(value(context, "tree.root.children.map(c => c.key + ':' + c.kind).join(',')"), "user:object,tags:array")
        XCTAssertEqual(value(context, "tree.root.children[0].children.map(c => c.key + '=' + c.type + ' ' + c.text).join(',')"), "id=num 42,vip=lit true,note=null null")
        XCTAssertEqual(value(context, "tree.root.children[1].children.map(c => c.key + '=' + c.text).join(',')"), #"0="a",1="b""#)
        XCTAssertEqual(value(context, "treeSize(tree.root)"), "8")
    }

    // gRPC loggers print messages in the protobuf text format, cut at the preview's length.
    func testAProtobufTextMessageIsATreeAndACutOneReadsAsFarAsItGoes() throws {
        let context = try makeContext()
        context.evaluateScript(#"""
        var whole = parseBodyTree('ExampleAPI.PortfolioResponse:\nportfolio {\n  account_id: "acc \\"1\\""\n  total {\n    currency_code: "USD"\n    units: 5000\n  }\n  kind: KIND_CASH\n  open: true\n}\n');
        var cut = parseBodyTree('Payments.Response:\nresponse {\n  attributes {\n    key: "account"\n    value {\n      per_o');
        """#)
        XCTAssertEqual(value(context, "whole.format + ' ' + whole.complete + ' ' + whole.root.typeName"), "proto true ExampleAPI.PortfolioResponse")
        let portfolio = "whole.root.children[0]"
        XCTAssertEqual(value(context, "\(portfolio).key + ' ' + \(portfolio).kind"), "portfolio message")
        XCTAssertEqual(value(context, "\(portfolio).children.map(c => c.key + '=' + (c.type || c.kind)).join(',')"), "account_id=str,total=message,kind=enum,open=lit")
        XCTAssertEqual(value(context, "\(portfolio).children[0].value"), #"acc "1""#)
        XCTAssertEqual(value(context, "\(portfolio).children[1].children[1].type"), "num")
        XCTAssertEqual(value(context, "cut.format + ' ' + cut.complete"), "proto false", "a cut preview is still a tree, and says it is cut")
        XCTAssertEqual(value(context, "cut.root.children[0].children[0].children[0].value"), "account")
    }

    func testTextThatIsNeitherStaysText() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "parseBodyTree('hello world, nothing structured').format"), "text")
        XCTAssertEqual(value(context, "parseBodyTree('{\"cut\": [1, 2').format"), "text", "a cut JSON preview is shown as text")
        XCTAssertEqual(value(context, "parseBodyTree('').format"), "empty")
    }

    func testTheQueryIsDecodedAndTheStatusNamed() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(queryParams('https://x.test/a?limit=20&cursor=abc%20def&flag&q=a+b#frag'))"),
                       #"[["limit","20"],["cursor","abc def"],["flag",""],["q","a b"]]"#)
        XCTAssertEqual(value(context, "queryParams('/svc.Service/Method').length"), "0")
        XCTAssertEqual(value(context, "httpStatusText(404) + '|' + httpStatusText(503) + '|' + httpStatusText(299)"), "Not Found|Service Unavailable|")
    }

    // A search reads headers and bodies too, and says where it found the term.
    func testASearchFindsATermInHeadersAndBodiesAndSaysWhere() throws {
        let context = try makeContext()
        context.evaluateScript(#"""
        var call = { protocol: 'grpc',
          request: { grpcService: 'pkg.Svc', grpcMethod: 'GetThing', path: '/pkg.Svc/GetThing', metadata: { 'x-trace': 'T-77' }, bodyPreview: 'Req:\nid: "abc"\n' },
          response: { grpcStatusCode: '5', metadata: { server: 'envoy' }, bodyPreview: 'Resp:\nowner: "ABC Corp"\n' } };
        var fields = networkSearchFields(call);
        """#)
        XCTAssertEqual(value(context, "networkHits(fields, 'abc').join(',')"), "request body,response body")
        XCTAssertEqual(value(context, "networkHits(fields, 't-77').join(',')"), "request headers")
        XCTAssertEqual(value(context, "networkHits(fields, 'not_found').join(',')"), "status", "a gRPC code is found by its name")
        XCTAssertEqual(value(context, "networkHits(fields, 'abc', 'header').length"), "0", "header: searches the headers alone")
        XCTAssertEqual(value(context, "networkHits(fields, 'getthing').join(',')"), "url,method")
        XCTAssertEqual(value(context, "matchesFilters(fields.url + fields.body, [], 'corp', fields, 'body')"), "true")
    }

    func testMarksAreEscapedAndCaseInsensitive() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "markHTML('<b>Token</b> token', 'TOKEN')"), "&lt;b&gt;<mark>Token</mark>&lt;/b&gt; <mark>token</mark>")
        XCTAssertEqual(value(context, "markHTML('a&b', '')"), "a&amp;b")
    }

    // MARK: - Table columns (Logs, Network)

    func testASavedLayoutIsMadeWholeAndKeptInBounds() throws {
        let context = try makeContext()
        context.evaluateScript("var describe = (l) => l.map(c => c.key + (c.hidden ? '-' : '') + (c.width ? c.width : '')).join(',');")
        XCTAssertEqual(value(context, "describe(columnLayout(LOG_COLUMNS, null))"),
                       "time86,level62,subsystem160,category-120,process-110,message", "by default category and process are off")
        // Unknown and repeated columns go, widths are bounded, a missing column comes back after the one it follows.
        let saved = #"[{"key":"message"},{"key":"bogus","width":10},{"key":"time","width":5},{"key":"level","width":9999,"hidden":true},{"key":"time","width":300}]"#
        XCTAssertEqual(value(context, "describe(columnLayout(LOG_COLUMNS, \(saved)))"),
                       "message,time60,level-640,subsystem160,category-120,process-110")
        XCTAssertEqual(value(context, "columnLayout(LOG_COLUMNS, [{ key: 'message', hidden: true }])[0].hidden"), "false", "the flexible column is never hidden")
        XCTAssertEqual(value(context, "columnLayout(LOG_COLUMNS, 'not a list').length"), "6")
        // A column a later viewer adds lands after its neighbour in an older saved order.
        XCTAssertEqual(value(context, "describe(columnLayout(NETWORK_COLUMNS, ['name', 'time', 'status', 'method', 'size', 'duration'].map(key => ({ key }))))"),
                       "name,time86,status118,method46,size62,duration64,wf90")
    }

    func testAMovedColumnStandsBeforeTheOneItWasDroppedOn() throws {
        let context = try makeContext()
        context.evaluateScript("var layout = columnLayout(LOG_COLUMNS, null); var keys = (l) => l.map(c => c.key).join(',');")
        XCTAssertEqual(value(context, "keys(moveColumn(layout, 'message', 1))"), "time,message,level,subsystem,category,process")
        XCTAssertEqual(value(context, "keys(moveColumn(layout, 'time', 3))"), "level,subsystem,time,category,process,message", "moving right counts the gap it leaves")
        XCTAssertEqual(value(context, "keys(moveColumn(layout, 'level', layout.length))"), "time,subsystem,category,process,message,level")
        XCTAssertEqual(value(context, "keys(moveColumn(layout, 'nope', 0))"), "time,level,subsystem,category,process,message")
    }

    func testTheRowsGridFollowsTheShownColumnsAndEachNarrowerStepDropsItsColumns() throws {
        let context = try makeContext()
        context.evaluateScript("var logs = moveColumn(columnLayout(LOG_COLUMNS, [{ key: 'subsystem', width: 200 }, { key: 'process', hidden: false }]), 'message', 0);")
        XCTAssertEqual(value(context, "gridTemplate(LOG_COLUMNS, logs, 0)"), "minmax(120px, 1fr) 86px 62px 200px 110px")
        XCTAssertEqual(value(context, "gridTemplate(LOG_COLUMNS, logs, 1)"), "minmax(120px, 1fr) 86px 62px")
        XCTAssertEqual(value(context, "shownColumns(LOG_COLUMNS, logs, 1).map(c => c.key).join(',')"), "message,time,level")
        context.evaluateScript("var net = moveColumn(columnLayout(NETWORK_COLUMNS, null), 'duration', 0);")
        XCTAssertEqual(value(context, "gridTemplate(NETWORK_COLUMNS, net, 0)"), "64px 86px 46px minmax(140px, 1fr) 118px 62px 90px")
        XCTAssertEqual(value(context, "gridTemplate(NETWORK_COLUMNS, net, 1)"), "64px 86px 46px minmax(140px, 1fr) 118px", "≤ 760 px: no size, no waterfall")
        XCTAssertEqual(value(context, "gridTemplate(NETWORK_COLUMNS, net, 2)"), "64px 86px minmax(140px, 1fr) 118px", "≤ 560 px: no method either")
    }

    // Tests and History size like Network and Logs; the outcome mark and the
    // Run button are the table's own — never hidden, never resized.
    func testTheTestsTablesColumnsAreAPersonsSaveTheMarkAndRun() throws {
        let context = try makeContext()
        context.evaluateScript("var describe = (l) => l.map(c => c.key + (c.hidden ? '-' : '') + (c.width ? c.width : '')).join(',');")
        XCTAssertEqual(value(context, "describe(columnLayout(TEST_COLUMNS, null))"), "state22,name,kind64,steps48,last170,action64")
        let saved = #"[{"key":"state","width":300,"hidden":true},{"key":"name"},{"key":"last","width":260},{"key":"kind","hidden":true},{"key":"action","width":5}]"#
        XCTAssertEqual(value(context, "describe(columnLayout(TEST_COLUMNS, \(saved)))"), "state22,name,last260,kind-64,steps48,action64",
                       "a saved width or hiding does not touch the fixed columns")
        context.evaluateScript("var tests = columnLayout(TEST_COLUMNS, \(saved));")
        XCTAssertEqual(value(context, "gridTemplate(TEST_COLUMNS, tests, 0)"), "22px minmax(140px, 1fr) 260px 48px 64px")
        XCTAssertEqual(value(context, "gridTemplate(TEST_COLUMNS, tests, 1)"), "22px minmax(0px, 1fr) 64px", "≤ 640 px: the name and Run; the name gives way")
        XCTAssertEqual(value(context, "isFixedColumn(TEST_COLUMNS, 'action') && !isFixedColumn(TEST_COLUMNS, 'last')"), "true")
        XCTAssertEqual(value(context, "gridTemplate(RUN_COLUMNS, columnLayout(RUN_COLUMNS, [{ key: 'outcome', width: 200 }]), 0)"), "200px minmax(140px, 1fr) 64px 52px 90px")
        XCTAssertEqual(value(context, "gridTemplate(RUN_COLUMNS, columnLayout(RUN_COLUMNS, null), 1)"), "126px minmax(0px, 1fr) 90px")
    }

    // MARK: - Filters

    func testChipsExcludeFirstThenIncludeAnyThenTheLiveText() throws {
        let context = try makeContext()
        context.evaluateScript("var chips = [{ kind: 'include', term: 'catalog' }, { kind: 'include', term: 'cart' }, { kind: 'exclude', term: 'analytics' }];")
        XCTAssertEqual(value(context, "matchesFilters('get /catalog/list', chips, '')"), "true")
        XCTAssertEqual(value(context, "matchesFilters('post /cart/analytics', chips, '')"), "false", "exclude wins")
        XCTAssertEqual(value(context, "matchesFilters('get /orders', chips, '')"), "false", "includes are OR'd")
        XCTAssertEqual(value(context, "matchesFilters('get /catalog/list', chips, 'orders')"), "false", "the live text narrows further")
    }

    func testAFieldTermMatchesOnlyThatField() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(parseFieldTerm('subsystem:com.app', ['subsystem', 'message']))"), #"{"field":"subsystem","term":"com.app"}"#)
        XCTAssertEqual(value(context, "parseFieldTerm('https://x', ['subsystem']).field"), "null", "an URL's scheme is not a field")
        XCTAssertEqual(value(context, "matchesFilters('', [{ kind: 'include', term: 'net', field: 'subsystem' }], '', { subsystem: 'com.app.net', message: '' })"), "true")
        XCTAssertEqual(value(context, "matchesFilters('net', [{ kind: 'include', term: 'net', field: 'subsystem' }], '', { subsystem: 'com.app.ui', message: 'net' })"), "false")
    }

    func testAnExcludeChipReplacesTheSameIncludeInsteadOfStacking() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(withChip([{ kind: 'include', term: 'Cart' }], 'exclude', 'cart'))"), #"[{"kind":"exclude","term":"cart"}]"#)
        XCTAssertEqual(value(context, "withChip([], 'include', '   ').length"), "0")
    }

    // MARK: - Logs

    func testAnErrorIsALevelNotAWordInTheMessage() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "isLogError({ level: 'Info', message: 'Did post notification. error:0' })"), "false")
        XCTAssertEqual(value(context, "isLogError({ level: 'Error', message: 'ok' })"), "true")
        XCTAssertEqual(value(context, "isLogError({ level: 'fault' })"), "true")
        XCTAssertEqual(value(context, "logLevel({})"), "Default", "a line without a level is Default")
    }

    func testALineAtOrBelowTheCursorIsNeverTakenAgain() throws {
        let context = try makeContext()
        context.evaluateScript("var lines = [{ sequence: 4 }, { sequence: 5 }, { sequence: 6 }];")
        XCTAssertEqual(value(context, "linesAfter(lines, 5).map(l => l.sequence).join()"), "6")
        XCTAssertEqual(value(context, "linesAfter(lines, null).length"), "3", "no cursor yet: every line")
        XCTAssertEqual(value(context, "linesAfter(lines, 9).length"), "0")
        XCTAssertEqual(value(context, "linesAfter(undefined, 1).length"), "0")
    }

    // MARK: - State

    func testStateDiffsNameTheChangedPaths() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(diffStateValues({ total: 1, items: ['a'], nested: { on: false } }, { total: 2, items: ['a'], nested: { on: true } }, '', []))"),
                       #"[{"path":"total","before":1,"after":2},{"path":"nested.on","before":false,"after":true}]"#)
        XCTAssertEqual(value(context, "diffStateValues({ $modelId: 'A' }, { $modelId: 'B' }, '', []).length"), "0", "the marker never diffs")
    }

    // A list of three hundred placeholders changed wholesale is one line, said
    // in runs; a few items changed are named one by one.
    func testAListThatChangedWholesaleIsOneShortLine() throws {
        let context = try makeContext()
        context.evaluateScript("var atms = Array.from({ length: 300 }, () => '<ATM>');")
        XCTAssertEqual(value(context, "JSON.stringify(diffStateValues({ atms: [] }, { atms: atms }, '', []).map(d => d.path))"), #"["atms"]"#)
        XCTAssertEqual(value(context, "stateValueText(atms)"), #"["<ATM>" ×300]"#)
        XCTAssertEqual(value(context, "stateValueText([])"), "[]")
        XCTAssertEqual(value(context, "stateValueText(Array.from({ length: 300 }, (_, i) => i)).length <= STATE_TEXT_LIMIT + 12"), "true", "a long list is cut")
        XCTAssertTrue(value(context, "stateValueText(Array.from({ length: 300 }, (_, i) => i))").hasSuffix(" 300 items]"))
        XCTAssertEqual(value(context, "JSON.stringify(diffStateValues({ tags: ['a', 'b'] }, { tags: ['a', 'b', 'c'] }, '', []))"),
                       #"[{"path":"tags[2]","after":"c"}]"#, "an added item is named")
        XCTAssertEqual(value(context, "JSON.stringify(diffStateValues({ rows: [{ n: 1 }, { n: 2 }] }, { rows: [{ n: 1 }, { n: 3 }] }, '', []).map(d => d.path))"), #"["rows[1].n"]"#)
        XCTAssertEqual(value(context, "diffStateValues({ atms: atms }, { atms: atms.slice() }, '', []).length"), "0", "placeholders that look the same are no change")
    }

    func testARunOfOneValueIsOneRowOfTheSnapshot() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(stateArrayRows(['a', '<ATM>', '<ATM>', '<ATM>', { n: 1 }, { n: 1 }]).map(r => r.label + ' ' + r.count))"),
                       #"["[0] 1","[1…3] 3","[4] 1","[5] 1"]"#, "objects keep a row each: they unfold")
    }

    // A report in which nothing changed is no entry in Changes; the app's own
    // observation fires on every write, equal or not.
    func testAReportThatChangedNothingIsNoChange() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var view = { latest: {}, changes: [], lastChange: {}, newestLaunch: null };
        foldStateEvent(view, { modelId: 'Map#0', seq: 0, launchId: 1, snapshot: { selected: null } }, true);
        foldStateEvent(view, { modelId: 'Map#0', seq: 1, launchId: 1, snapshot: { selected: 9 } }, true);
        foldStateEvent(view, { modelId: 'Map#0', seq: 2, launchId: 1, snapshot: { selected: 9 } }, true);
        """)
        XCTAssertEqual(value(context, "view.changes.map(c => c.event.seq).join()"), "1")
        XCTAssertEqual(value(context, "JSON.stringify(view.lastChange)"), #"{"Map#0":["selected"]}"#, "the last real change stays marked")
    }

    // The app started over: its models are named again from #0 by the new
    // process. That is a new instance — no diff against the old process — and
    // a model only the old process had is ended, not alive.
    func testAModelOfAnEarlierLaunchEndedWithItsProcess() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var view = { latest: {}, changes: [], lastChange: {}, newestLaunch: null };
        foldStateEvent(view, { modelId: 'Cart#0', seq: 0, launchId: 3, pid: 100, snapshot: { items: 2 } }, true);
        foldStateEvent(view, { modelId: 'OTP#0', seq: 0, launchId: 3, pid: 100, snapshot: { code: '12' } }, true);
        foldStateEvent(view, { modelId: 'Cart#0', seq: 0, launchId: 4, pid: 200, snapshot: { items: 0 } }, true);
        """)
        XCTAssertEqual(value(context, "view.changes.length"), "0", "a new process's first report is not a change")
        XCTAssertEqual(value(context, "view.latest['Cart#0'].snapshot.items"), "0")
        XCTAssertEqual(value(context, "stateModelStatus(view.latest['Cart#0'], view.newestLaunch)"), "alive")
        XCTAssertEqual(value(context, "stateModelStatus(view.latest['OTP#0'], view.newestLaunch)"), "ended")
        XCTAssertEqual(value(context, "stateModelStatus({ deallocated: true, launchId: 4 }, 4)"), "deallocated")
        XCTAssertEqual(value(context, "stateModelStatus({ launchId: null }, 4)"), "alive", "an event without a launch cannot be judged")
        XCTAssertEqual(value(context, "JSON.stringify(embeddedModelIds({ Old: { launchId: 3, snapshot: { child: { $modelId: 'Child' } } } }, 4))"), "{}",
                       "a child resurfaces once its parent's process ended")
    }

    func testAReviewedRunKnowsWhenTheAppStartedOver() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var events = [{ modelId: 'OTP#0', seq: 0, launchId: 1, timestamp: 10, snapshot: { code: '' } }];
        var before = foldStateEvents(events, { from: 0, to: 15000 }, [{ launchId: 2, at: 20000 }]);
        var after = foldStateEvents(events, { from: 0, to: 25000 }, [{ launchId: 2, at: 20000 }]);
        """)
        XCTAssertEqual(value(context, "stateModelStatus(before.latest['OTP#0'], before.newestLaunch)"), "alive")
        XCTAssertEqual(value(context, "stateModelStatus(after.latest['OTP#0'], after.newestLaunch)"), "ended", "the relaunch came before the end of the window")
    }

    func testAModelEmbeddedInALiveParentIsFoldedIntoIt() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(embeddedModelIds({ Parent: { snapshot: { child: { $modelId: 'Child', n: 1 } } }, Child: { snapshot: { n: 1 } } }))"), #"{"Child":"Parent"}"#)
        XCTAssertEqual(value(context, "JSON.stringify(embeddedModelIds({ Parent: { deallocated: true, snapshot: { child: { $modelId: 'Child' } } } }))"), "{}",
                       "a child resurfaces once its parent deallocates")
    }

    // MARK: - Tests and recordings

    func testOutcomesSayWhatTheVerdictMeansForTheKind() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "outcomeOf({ verdict: 'unsatisfied', kind: 'bug' }).text"), "Bug reproduced")
        XCTAssertEqual(value(context, "outcomeOf({ verdict: 'satisfied', kind: 'feature' }).text"), "Confirmed")
        XCTAssertEqual(value(context, "outcomeOf({ verdict: 'infra' }).text"), "Infra — cannot be trusted")
        XCTAssertEqual(value(context, "outcomeOf({ status: 'failed' }).text"), "Failed", "tests without a kind keep pass/fail")
    }

    func testStepTextSplitsIntoMarkPositionHeadAndReason() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(parseStepText('✗ 3/3 Wait for \"Done\" · AC-1 — no element appeared'))"),
                       #"{"mark":"failed","index":3,"total":3,"text":"Wait for \"Done\" · AC-1 — no element appeared"}"#)
        XCTAssertEqual(value(context, "JSON.stringify(splitStep('Wait for \"Done\" — no element appeared'))"), #"{"head":"Wait for \"Done\"","tail":"no element appeared"}"#)
        XCTAssertEqual(value(context, "parseStepText('Launched com.example').mark"), "note")
    }

    func testStepOffsetsScaleOntoAVideoShorterThanTheWallClock() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var session = { startedAt: '2026-01-01T00:00:00Z', recordingStartedAt: '2026-01-01T00:00:00Z', endedAt: '2026-01-01T00:00:20Z', videoDurationSeconds: 10 };
        """)
        XCTAssertEqual(value(context, "entryOffsetSeconds(session, { at: '2026-01-01T00:00:10Z' })"), "5")
        XCTAssertEqual(value(context, "entryOffsetSeconds(session, { at: '2026-01-01T00:00:30Z' })"), "10", "never past the end of the video")
        XCTAssertEqual(value(context, "entryOffsetSeconds({ startedAt: '2026-01-01T00:00:00Z' }, { at: '2026-01-01T00:00:04Z' })"), "4")
    }

    func testTheLastRunOfEachTestIsItsNewestFinishedSession() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, """
        (r => r['a.yml'].id + ',' + r['b.yml'].id)(lastRunByFile([
          { id: 'old', file: 'a.yml', status: 'failed', startedAt: '2026-01-01T00:00:00Z' },
          { id: 'new', file: 'a.yml', status: 'passed', startedAt: '2026-01-02T00:00:00Z' },
          { id: 'live', file: 'a.yml', status: 'running', startedAt: '2026-01-03T00:00:00Z' },
          { id: 'b', file: 'b.yml', status: 'passed', startedAt: '2026-01-01T00:00:00Z' }
        ]))
        """), "new,b")
    }

    // MARK: - Accessibility

    // Measured on an iPhone 17 Pro: a still Settings screen sends 169–215-byte
    // frames five times a second, the clock ticking over sends 612 bytes.
    func testOnlyAFrameThatChangesThePictureCountsAsAChange() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "frameChangesScreen('delta', 215, 169)"), "false", "the same picture again")
        XCTAssertEqual(value(context, "frameChangesScreen('delta', 612, 169)"), "true", "the clock ticked over")
        XCTAssertEqual(value(context, "frameChangesScreen('delta', 25519, 169)"), "true")
        XCTAssertEqual(value(context, "frameChangesScreen('keyframe', 30000, 169)"), "true")
        XCTAssertEqual(value(context, "frameChangesScreen('delta', 380, 120)"), "false", "never below 400 bytes")
        XCTAssertEqual(value(context, "frameChangesScreen('delta', 5637, 5637)"), "false", "the first frame after a keyframe is its own measure")
    }

    func testAStepNamesAnElementTheWayTheRunnerFindsIt() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "axYamlStep({ accessibilityIdentifier: 'About', label: 'About us' })"), #"- tap: { id: "About" }"#)
        XCTAssertEqual(value(context, "axYamlStep({ label: ' Settings ' })"), #"- tap: { label: "Settings" }"#)
        XCTAssertEqual(value(context, "axYamlStep({ frame: { x: 10, y: 20, width: 100, height: 40 } })"), "- tap: { x: 60, y: 40 }", "a nameless element is tapped at its centre")
        XCTAssertEqual(value(context, "axToolCall({ label: \"Bob's\" })"), #"input_tap {"label":"Bob's"}"#)
        XCTAssertEqual(value(context, "axSelectorCount([{ title: 'Done', children: [{ label: ' Done ' }, { accessibilityIdentifier: 'Done' }] }], { key: 'label', value: 'Done' })"), "2",
                       "a label matches a label or a title, never an id")
    }

    // A touch overlay shares its id with a dozen others; the runner taps the
    // first match, wherever it is. Pick names only what finds this element alone.
    func testAPickedElementIsNamedOnlyByWhatFindsItAlone() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var frame = (x, y, width, height) => ({ x, y, width, height });
        var avatar = { accessibilityIdentifier: 'TouchOverlayView', frame: frame(183, 70, 36, 36) };
        var overlay = { accessibilityIdentifier: 'TouchOverlayView', frame: frame(0, 122, 382, 56) };
        var widget = { accessibilityIdentifier: 'HomeScreen-ProfileWidget', frame: frame(0, 122, 382, 56), children: [
          { accessibilityIdentifier: 'AvatarView-AvatarIcon', label: 'ic_profile_default', frame: frame(40, 122, 56, 56) },
          { accessibilityIdentifier: 'HomeScreen-ProfileNameText', label: 'Alex', frame: frame(114, 129, 85, 20) }
        ] };
        var card = { accessibilityIdentifier: 'CardRow-CardView', frame: frame(122, 395, 70, 48) };
        var cardOverlay = { accessibilityIdentifier: 'TouchOverlayView', frame: frame(122, 395, 70, 48) };
        var row = { accessibilityIdentifier: 'probe.row0', frame: frame(16, 442, 370, 36), children: [{ accessibilityIdentifier: 'probe.row0', label: 'Row 0', frame: frame(177, 450, 47, 20) }] };
        var lone = { accessibilityIdentifier: 'TouchOverlayView', frame: frame(300, 600, 20, 20) };
        var roots = [{ label: 'App', frame: frame(0, 0, 402, 874), children: [avatar, widget, overlay, card, { accessibilityIdentifier: 'CardRow-CardView', frame: frame(40, 395, 70, 48) }, cardOverlay, row, lone] }];
        """)
        XCTAssertEqual(value(context, "axYamlStep(widget, roots)"), #"- tap: { id: "HomeScreen-ProfileWidget" }"#)
        XCTAssertEqual(value(context, "axYamlStep(overlay, roots)"), #"- tap: { id: "HomeScreen-ProfileWidget" }"#,
                       "the shared id gives way to the view it covers: the same centre, the same tap")
        XCTAssertEqual(value(context, "axSelector(overlay, roots).via === widget"), "true")
        XCTAssertEqual(value(context, "axYamlStep(row.children[0], roots)"), #"- tap: { label: "Row 0" }"#, "its id is shared with the row; its label is not")
        XCTAssertEqual(value(context, "axYamlStep(cardOverlay, roots)"), "- tap: { x: 157, y: 419 }",
                       "nothing at its centre is unique: the centre, never an ambiguous id")
        XCTAssertEqual(value(context, "axToolCall(lone, roots)"), #"input_tap {"x":310,"y":610}"#)
        XCTAssertEqual(value(context, "axYamlStep(overlay)"), #"- tap: { id: "TouchOverlayView" }"#, "without the tree, as before")
        XCTAssertEqual(value(context, "axIsAnonymous({ role: 'AXGroup', label: '  ' })"), "true")
        XCTAssertEqual(value(context, "axRoleName({ role: 'AXButton' })"), "Button")
    }

    // MARK: - Annotations

    // Every annotation in one prompt for an agent: a line naming the app and
    // the device, then each note — its kind, its element as the tree names it,
    // in whole points — and the person's words under it.
    func testAnnotationsCopyAsOnePromptForTheAgent() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var items = [
          { id: 'a', kind: 'change', text: 'Make it the secondary style.', element: { role: 'Button', id: 'home.transfer', label: 'Transfer', value: '', frame: { x: 16, y: 540.4, width: 361, height: 51.6 } } },
          { id: 'b', kind: 'question', text: 'Where does this text come from — a localization key?', element: { role: 'StaticText', id: '', label: 'Bienvenido', value: '', frame: { x: 24, y: 180, width: 200, height: 20 } } }
        ];
        var where = { app: 'com.example.shop', device: 'iPhone 17 Pro', os: 'iOS 26.4' };
        """)
        XCTAssertEqual(value(context, "annotationsPrompt(items, where)"), """
        SimTool annotations — 2 items · com.example.shop · iPhone 17 Pro (iOS 26.4)

        1. [Change] Button "Transfer" (id: home.transfer, frame 16,540 361×52)
           Make it the secondary style.
        2. [Question] StaticText "Bienvenido" (frame 24,180 200×20)
           Where does this text come from — a localization key?
        """)
        XCTAssertEqual(value(context, "annotationsPrompt(items.slice(1), { device: 'iPhone 17 Pro' }).split('\\n')[0]"), "SimTool annotations — 1 item · iPhone 17 Pro",
                       "no app attached, no runtime known: the header says what it knows")
        XCTAssertEqual(value(context, "annotationsPrompt([], where)"), "", "nothing to copy")
        XCTAssertEqual(value(context, "annotationsPrompt(null)"), "")
    }

    // An element is named by what it has: an id, a label, a value that says
    // more than the label — and its frame always, for the ones with neither.
    func testAnAnnotatedElementIsNamedByWhatItHas() throws {
        let context = try makeContext()
        context.evaluateScript("var at = { x: 0, y: 0, width: 40, height: 40 };")
        func text(_ element: String) -> String { value(context, "annotationElementText(\(element))") }
        XCTAssertEqual(text("{ role: 'Button', id: 'pay', label: '', value: '', frame: at }"), "Button (id: pay, frame 0,0 40×40)")
        XCTAssertEqual(text("{ role: 'Image', id: '', label: '', value: '', frame: at }"), "Image (frame 0,0 40×40)")
        XCTAssertEqual(text("{ role: 'TextField', id: 'amount', label: 'Amount', value: '100', frame: at }"), #"TextField "Amount" (id: amount, value: "100", frame 0,0 40×40)"#)
        XCTAssertEqual(text(#"{ role: 'StaticText', id: '', label: 'Say "hi"', value: 'Say "hi"', frame: at }"#), #"StaticText "Say \"hi\"" (frame 0,0 40×40)"#,
                       "a label's own quotes stay readable; a value that repeats it is not said twice")
        XCTAssertEqual(text("{ role: 'Switch', id: 'push', label: 'Push', value: '1' }, false"), #"Switch "Push" (id: push, value: "1")"#, "the popover's chip leaves the frame out")
        XCTAssertEqual(value(context, "JSON.stringify(axSnapshot({ role: 'AXButton', label: ' Pay ', frame: { x: 1, y: 2, width: 3, height: 4 } }))"),
                       #"{"role":"Button","id":"","label":"Pay","value":"","frame":{"x":1,"y":2,"width":3,"height":4}}"#)
        XCTAssertEqual(value(context, "axSnapshot({ role: 'AXButton', title: 'Close' }).label"), "Close", "a title stands in for a missing label")
    }

    // A region names the elements a test can name that lie mostly inside it,
    // in reading order — never the app, never a container that only overlaps.
    func testARegionPrintsTheElementsInsideIt() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var nodes = [
          { _depth: 0, role: 'AXApplication', label: 'Shop', frame: { x: 0, y: 0, width: 402, height: 874 } },
          { _depth: 2, role: 'AXButton', accessibilityIdentifier: 'pay', label: 'Pay', frame: { x: 16, y: 640, width: 370, height: 48 } },
          { _depth: 2, role: 'AXStaticText', label: 'Total', frame: { x: 16, y: 604, width: 60, height: 16 } },
          { _depth: 1, role: 'AXGroup', frame: { x: 0, y: 600, width: 402, height: 100 } },
          { _depth: 1, role: 'AXButton', label: 'Help', frame: { x: 300, y: 560, width: 80, height: 60 } }
        ];
        var region = { x: 0, y: 600, width: 402, height: 120 };
        var inside = axElementsInside(nodes, region).map(axSnapshot);
        """)
        XCTAssertEqual(value(context, "inside.map(e => e.label).join()"), "Total,Pay", "Help has only a third of itself inside; the group has no name")
        XCTAssertEqual(value(context, "annotationsPrompt([{ kind: 'change', text: 'Make this area scroll.', region: region, inside: inside }], {})"), """
        SimTool annotations — 1 item

        1. [Change] Region (frame 0,600 402×120) containing:
           - StaticText "Total" (frame 16,604 60×16)
           - Button "Pay" (id: pay, frame 16,640 370×48)
           Make this area scroll.
        """)
        XCTAssertEqual(value(context, "annotationPromptItem({ kind: 'question', text: 'What is drawn here?', region: region, inside: [] }, 12)"), """
        12. [Question] Region (frame 0,600 402×120), no accessibility elements inside
            What is drawn here?
        """, "the words line up under the number, however wide it is")
        XCTAssertEqual(value(context, "annotationPromptItem({ kind: 'change', text: 't', region: region, inside: Array.from({ length: 14 }, () => inside[0]) }, 1).split('\\n').slice(-2).join('|')"),
                       "   - … and 2 more|   t", "a crowded region names twelve and counts the rest")
    }

    // Words keep their lines, each indented under the note; blank lines stay
    // blank, and nothing trails at the ends.
    func testAnAnnotationsWordsKeepTheirLines() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, #"annotationPromptItem({ kind: 'change', text: '  First.\n\n  - keep this\nLast.  \n', element: { role: 'Cell', id: 'row', label: '', value: '', frame: { x: 0, y: 0, width: 1, height: 1 } } }, 3)"#), """
        3. [Change] Cell (id: row, frame 0,0 1×1)
           First.

             - keep this
           Last.
        """)
    }

    // A pin shows while its element is where it was: the same names within
    // 2 pt. Scrolled away, renamed or gone, the note keeps its snapshot and
    // its pin hides. A region shows while half of what it held still does.
    func testAnAnnotationsPinShowsOnlyWhileItsElementIsWhereItWas() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var pay = (dy, label, value) => ({ role: 'AXButton', accessibilityIdentifier: 'pay', label: label || 'Pay', value: value, frame: { x: 16, y: 620 + dy, width: 370, height: 48 } });
        var total = { role: 'AXStaticText', label: 'Total', frame: { x: 16, y: 604, width: 60, height: 16 } };
        var item = { kind: 'change', text: 'x', element: axSnapshot(pay(0)) };
        var region = { kind: 'change', text: 'x', region: { x: 0, y: 600, width: 402, height: 120 }, inside: [axSnapshot(pay(0)), axSnapshot(total)] };
        """)
        XCTAssertEqual(value(context, "annotationOnScreen(item, [total, pay(0)])"), "true")
        XCTAssertEqual(value(context, "annotationOnScreen(item, [pay(1.5)])"), "true", "a layout pass a point off is the same place")
        XCTAssertEqual(value(context, "annotationOnScreen(item, [pay(-40)])"), "false", "scrolled away")
        XCTAssertEqual(value(context, "annotationOnScreen(item, [pay(0, 'Pay now')])"), "false", "another element in its place")
        XCTAssertEqual(value(context, "annotationOnScreen(item, [pay(0, 'Pay', 'on')])"), "true", "a named element keeps its identity when its value changes")
        XCTAssertEqual(value(context, "annotationNode(item.element, [total, pay(0)]) !== null"), "true")
        XCTAssertEqual(value(context, "annotationOnScreen(region, [pay(0)])"), "true", "half of it is still there")
        XCTAssertEqual(value(context, "annotationOnScreen(region, [pay(-200)])"), "false")
        XCTAssertEqual(value(context, "annotationOnScreen({ region: region.region, inside: [] }, [])"), "true", "a region that held nothing cannot tell")
        XCTAssertEqual(value(context, "axReadingOrder([pay(0), total]).map(n => n.label).join()"), "Total,Pay")
    }

    // An app's logger may count an empty request message as nothing at all.
    // Protobuf sends a message with no fields as no bytes, so its size is 0 B,
    // not "—"; a size the preview cannot settle stays unknown.
    func testAnEmptyGRPCMessageTheLoggerDidNotCountIsZeroBytes() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var call = (request, response) => ({ protocol: 'grpc', request, response });
        """)
        XCTAssertEqual(value(context, "messageByteCount(call({ messageByteCount: 27 }, {}), 'request')"), "27")
        XCTAssertEqual(value(context, "messageByteCount(call({ bodyPreview: 'ExampleAPI.GetProfileRequest:\\n' }, {}), 'request')"), "0")
        XCTAssertEqual(value(context, "messageByteCount(call({ bodyPreview: 'Api.GetChatsRequest:\\nproduct: PRODUCT_TYPE_SUPPORT\\n' }, {}), 'request')"), "null",
                       "a message with fields has a size only the app knows")
        XCTAssertEqual(value(context, "messageByteCount(call({ bodyPreview: 'Api.Request:\\nnested {\\n  id: 1' }, {}), 'request')"), "null", "a cut preview settles nothing")
        XCTAssertEqual(value(context, "messageByteCount(call({}, { bodyPreview: 'Api.Empty:\\n' }), 'response')"), "0")
        XCTAssertEqual(value(context, "networkSize(call({}, { messageByteCount: 132 }))"), "132")
        XCTAssertEqual(value(context, "messageByteCount({ protocol: 'http', request: { method: 'GET' } }, 'request')"), "null")
        XCTAssertEqual(value(context, "messageByteCount({ protocol: 'http', request: { bodyByteCount: 12 } }, 'request')"), "12")
    }

    // MARK: - Formatting

    func testFormattingUsesOneClockAndReadableUnits() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "formatClock(new Date(2026, 0, 2, 3, 4, 5, 6), true)"), "03:04:05.006")
        XCTAssertEqual(value(context, "formatClock('not a date')"), "not a date", "a bad timestamp shows as it came")
        XCTAssertEqual(value(context, "formatDuration(84)"), "84 ms")
        XCTAssertEqual(value(context, "formatDuration(2310)"), "2.31 s")
        XCTAssertEqual(value(context, "formatBytes(2416)"), "2.4 kB")
        XCTAssertEqual(value(context, "formatOffset(83.4)"), "1:23")
        XCTAssertEqual(value(context, "plural(1, 'step', 'steps') + ' / ' + plural(2, 'step', 'steps')"), "1 step / 2 steps")
        XCTAssertEqual(value(context, "runtimeName('com.apple.CoreSimulator.SimRuntime.iOS-26-4')"), "iOS 26.4")
        // The iPhone Duo's device-specific runtime: the OS version, not the model.
        XCTAssertEqual(value(context, "runtimeName('com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4')"), "iOS 27.2")
        XCTAssertEqual(value(context, "runtimeName('com.apple.CoreSimulator.SimRuntime.watchOS-11-0')"), "watchOS 11.0")
    }

    // MARK: - A screen's picture

    // The open inner panel of an iPhone Duo streams a portrait framebuffer
    // under a landscape picture: its frames are turned once their shape is
    // the panel's, and a cover frame still in flight is not.
    func testAFrameTurnsWithTheScreenItShows() throws {
        let context = try makeContext()
        context.evaluateScript("var inner = { id: 'primary-1', width: 2007, height: 2853, rotation: 90 };")
        XCTAssertEqual(value(context, "frameRotation(900, 1280, inner)"), "90", "the encoder scales, the shape stays")
        XCTAssertEqual(value(context, "frameRotation(880, 1280, inner)"), "0", "a cover frame (1398×2034) is not the inner panel's")
        XCTAssertEqual(value(context, "frameRotation(900, 1280, null)"), "0")
        XCTAssertEqual(value(context, "frameRotation(900, 1280, { width: 2007, height: 2853, rotation: -90 })"), "270")
    }

    // The canvas transform must put the framebuffer's bottom-left corner at
    // the top-left of a picture turned 90° clockwise.
    func testTheCanvasTurnPutsEachCornerWhereThePictureHasIt() throws {
        let context = try makeContext()
        context.evaluateScript("""
        function place(rotation, x, y) {
          var t = canvasTurn(rotation, 300, 200);
          return Math.round(t.a * x + t.c * y + t.e) + "," + Math.round(t.b * x + t.d * y + t.f);
        }
        """)
        // Drawn at (turn.width × turn.height) = (200 × 300) in frame space.
        XCTAssertEqual(value(context, "place(90, 0, 300)"), "0,0", "the frame's bottom-left lands top-left")
        XCTAssertEqual(value(context, "place(90, 0, 0)"), "300,0", "the frame's top-left lands top-right")
        XCTAssertEqual(value(context, "[canvasTurn(90, 300, 200).width, canvasTurn(90, 300, 200).height].join('x')"), "200x300")
        XCTAssertEqual(value(context, "place(180, 0, 0)"), "300,200")
        XCTAssertEqual(value(context, "place(270, 0, 0)"), "0,200")
        XCTAssertEqual(value(context, "place(0, 10, 20)"), "10,20")
    }

    // A click on the 3D device lands on the panel's framebuffer through the
    // projected quad of the leaf it hit, and goes out as a picture fraction.
    func testA3DClickLandsOnThePanelUnderIt() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var flat = { pieces: [[[0.1, 0.2], [0.5, 0.2], [0.5, 0.8], [0.1, 0.8], [0, 0.5, 1, 0.5]],
                              [[0.5, 0.2], [0.9, 0.2], [0.9, 0.8], [0.5, 0.8], [0, 0, 1, 0.5]]] };
        function at(x, y) { var p = pointOnDuoScreen(flat, x, y); return p ? p.x.toFixed(3) + "," + p.y.toFixed(3) : "none"; }
        """)
        XCTAssertEqual(value(context, "at(0.1, 0.2)"), "0.000,0.500", "the first leaf's top-left is its region's top-left")
        XCTAssertEqual(value(context, "at(0.3, 0.5)"), "0.500,0.750")
        XCTAssertEqual(value(context, "at(0.7, 0.5)"), "0.500,0.250")
        XCTAssertEqual(value(context, "at(0.05, 0.5)"), "none", "beside the screen touches nothing")
        XCTAssertEqual(value(context, "pointOnDuoScreen(null, 0.5, 0.5)"), "null")
        // The inverse of the server's turn (SimulatorDisplayRotation.framebufferRatio).
        XCTAssertEqual(value(context, "JSON.stringify(pictureRatio({ x: 0.496, y: 0.832 }, 90))"), #"{"x":0.16800000000000004,"y":0.496}"#)
        XCTAssertEqual(value(context, "JSON.stringify(pictureRatio({ x: 0.9, y: 0.25 }, 270))"), #"{"x":0.25,"y":0.09999999999999998}"#)
        XCTAssertEqual(value(context, "JSON.stringify(pictureRatio({ x: 0.75, y: 0.9 }, 180))"), #"{"x":0.25,"y":0.09999999999999998}"#)
        XCTAssertEqual(value(context, "JSON.stringify(pictureRatio({ x: 0.3, y: 0.4 }, 0))"), #"{"x":0.3,"y":0.4}"#)
        XCTAssertEqual(value(context, "cssColorHex('rgb(27, 29, 32)')"), "1b1d20")
        // A stage that changed shape asks for frames of its new shape; a pixel's worth does not.
        XCTAssertEqual(value(context, "stageReframes(0.8, 0.81)"), "false")
        XCTAssertEqual(value(context, "stageReframes(0.8, 1.1)"), "true")
        XCTAssertEqual(value(context, "stageReframes(0.8, 0.7)"), "true")
        XCTAssertEqual(value(context, "stageReframes(0, 1.1)"), "false", "no 3D frames asked for yet")
        XCTAssertEqual(value(context, "cssColorHex('transparent')"), "000000")
    }

    func testTheToolbarSaysHowTheDeviceIsFolded() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "foldReadout({ hingeDegrees: 130, pose: 'book', panel: 'inner' })"), "book · 130° · inner")
        XCTAssertEqual(value(context, "foldReadout({ hingeDegrees: 92.64, panel: 'inner' })"), "92.6° · inner")
        XCTAssertEqual(value(context, "foldReadout({ panel: 'cover' })"), "cover")
        XCTAssertEqual(value(context, "foldReadout(null)"), "")
    }

    func testTheScreensCornersComeFromItsDeviceTypeInProportion() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "screenRadius({ cornerRadii: [8, 59, 59, 8], points: { width: 466, height: 678 } }, 233)"), "4px 30px 30px 4px")
        XCTAssertEqual(value(context, "screenRadius({ points: { width: 466, height: 678 } }, 233)"), "", "no radii: the page's own heuristic")
        XCTAssertEqual(value(context, "screenRadius(null, 233)"), "")
    }

    // MARK: - Theme

    // The theme button pins the other theme, and forgets the pin once the other
    // theme is the system's: two clicks always lead back to following the system.
    func testTheThemeButtonPinsTheOtherThemeUnlessTheSystemShowsIt() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "themeAfterToggle('dark', 'dark')"), "light")
        XCTAssertEqual(value(context, "themeAfterToggle('light', 'dark')"), "null", "back to the system's dark")
        XCTAssertEqual(value(context, "themeAfterToggle('light', 'light')"), "dark")
        XCTAssertEqual(value(context, "themeAfterToggle('dark', 'light')"), "null", "back to the system's light")
    }
}

// What drives the device, and what the activity feed draws and copies.
final class WebViewerActivityLogicTests: XCTestCase {
    private func makeContext(file: StaticString = #filePath, line: UInt = #line) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in
            XCTFail("JS exception: \(exception?.toString() ?? "?")", file: file, line: line)
        }
        context.evaluateScript(WebViewer.asset("js/logic.js"))
        return context
    }

    private func value(_ context: JSContext, _ expression: String) -> String {
        context.evaluateScript(expression)?.toString() ?? ""
    }

    func testARunningTestDrivesTheDeviceAndSaysWhichStepIsNext() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var steps = [{ id: 1, actor: 'test', kind: 'step', title: '✓ 2/5 tap “General”', at: '2026-10-20T12:00:00.000Z', status: 'done' }];
        var cli = { active: true, sessionId: 's-1', name: 'Settings flow', completedSteps: 0, totalSteps: 0 };
        """)
        XCTAssertEqual(value(context, "(d => d.actor + ' ' + d.key + ' ' + d.step.index + '/' + d.step.total)(deviceDriver(steps, cli, 0))"), "test test:s-1 3/5",
                       "a run started from the CLI has no counts: the last step says where it is")
        XCTAssertEqual(value(context, "deviceDriver(steps, { active: true, file: 'a.yml', completedSteps: 1, totalSteps: 4 }, 0).step.index"), "2")
    }

    func testAnAgentDrivesUntilItHasBeenQuietForHalfAMinute() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var t = Date.parse('2026-10-20T12:00:00.000Z');
        var at = (s) => new Date(t + s * 1000).toISOString();
        var feed = [
          { id: 1, actor: 'agent', kind: 'tap', title: 'Tap “Wi-Fi”', at: at(0), endedAt: at(0.1), status: 'done' },
          { id: 2, actor: 'agent', kind: 'tap', title: 'Tap “General”', at: at(60), endedAt: at(60.1), status: 'done' },
          { id: 3, actor: 'viewer', kind: 'button', title: 'Press Home', at: at(65), endedAt: at(65.2), status: 'done' },
          { id: 4, actor: 'agent', kind: 'scroll', title: 'Scroll up 300 pt', at: at(80), endedAt: at(80.8), status: 'done' }
        ];
        """)
        XCTAssertEqual(value(context, "(d => d.actor + ' ' + d.key + ' ' + d.title)(deviceDriver(feed, null, t + 90000))"), "agent agent:2 Scroll up 300 pt",
                       "one stretch starts after a quiet half minute; the viewer's own press does not count")
        XCTAssertEqual(value(context, "deviceDriver(feed, null, t + 111000)"), "null", "quiet for 30 s: nobody drives")
        XCTAssertEqual(value(context, "deviceDriver(feed.concat([{ id: 5, actor: 'agent', kind: 'launch', title: 'Launch', at: at(200), status: 'running' }]), null, t + 300000).key"), "agent:5",
                       "a running action drives however long it takes")
    }

    // The ruler: an end snaps to the nearest edge or centre line of an element
    // around it, each axis on its own, the smaller element first; far from
    // every element it stays where it was put.
    func testTheRulersEndsSnapToElements() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var screen = { x: 0, y: 0, width: 400, height: 800 };
        var button = { x: 20, y: 100, width: 100, height: 44 };
        var card = { x: 10, y: 90, width: 380, height: 200 };
        var snap = function (x, y) { var p = measureSnap({ x: x, y: y }, [card, button], 6, screen); return p.x + "," + p.y + "," + (p.snapX === button ? "button" : p.snapX === card ? "card" : p.snapX === screen ? "screen" : "-") + "," + (p.snapY === button ? "button" : p.snapY === card ? "card" : p.snapY === screen ? "screen" : "-"); };
        """)
        XCTAssertEqual(value(context, "snap(23, 141)"), "20,144,button,button", "near the button's left edge and bottom")
        XCTAssertEqual(value(context, "snap(72, 124)"), "70,122,button,button", "its centre lines")
        XCTAssertEqual(value(context, "snap(14, 194)"), "10,190,card,card", "outside the button: the card's edge and centre")
        XCTAssertEqual(value(context, "snap(14, 200)"), "10,200,card,-", "farther than the threshold from every line: that axis stays")
        XCTAssertEqual(value(context, "snap(200, 500)"), "200,500,-,-", "near nothing: where it was put")
        XCTAssertEqual(value(context, "snap(397, 500)"), "400,500,screen,-", "the screen's edge")
        XCTAssertEqual(value(context, "snap(21, 103).split(',').slice(2).join(',')"), "button,button", "on a tie the smaller element wins")
    }

    func testTheRulerMeasuresInPoints() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(measureSegment({ x: 10, y: 20 }, { x: 40, y: 60 }))"), #"{"dx":30,"dy":40,"length":50}"#)
        XCTAssertEqual(value(context, "formatPoints(50)"), "50 pt")
        XCTAssertEqual(value(context, "formatPoints(20.333)"), "20.3 pt")
        XCTAssertEqual(value(context, "formatPoints(19.96)"), "20 pt")
        XCTAssertEqual(value(context, "JSON.stringify(measureConstrain({ x: 10, y: 10 }, { x: 90, y: 30 }))"), #"{"x":90,"y":10}"#, "⇧ keeps it level")
        XCTAssertEqual(value(context, "JSON.stringify(measureConstrain({ x: 10, y: 10 }, { x: 30, y: 90 }))"), #"{"x":10,"y":90}"#, "or plumb")
        XCTAssertEqual(value(context, "measureSummary({ x: 10, y: 20 }, { x: 40, y: 60 })"), "50 pt (Δx 30 pt, Δy 40 pt) from 10, 20 to 40, 60")
        XCTAssertEqual(value(context, "measureSummary({ x: 0, y: 8.5 }, { x: 0, y: 52.5 })"), "44 pt from 0, 8.5 to 0, 52.5", "straight: no legs")
    }

    // A take-over holds while the driver is quiet: the agent's or the test's
    // next action hands the device back, and the next touch asks again.
    func testATakeOverHoldsOnlyUntilTheDriverActsAgain() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var t = Date.parse("2026-11-04T10:00:00Z");
        var at = function (s) { return new Date(t + s * 1000).toISOString(); };
        var feed = [{ id: 7, actor: "agent", kind: "tap", title: "Tap 1, 2", at: at(0), endedAt: at(1), status: "done" }];
        var driver = deviceDriver(feed, null, t + 5000);
        var taken = { key: driver.key, latestId: driver.latestId };
        """)
        XCTAssertEqual(value(context, "driver.latestId"), "7")
        XCTAssertEqual(value(context, "takeOverHolds(taken, driver)"), "true", "taken over, the agent quiet since")
        context.evaluateScript("feed.push({ id: 9, actor: 'agent', kind: 'tap', title: 'Tap 3, 4', at: at(8), endedAt: at(9), status: 'done' }); var again = deviceDriver(feed, null, t + 10000);")
        XCTAssertEqual(value(context, "again.key === driver.key"), "true", "the same stretch of driving")
        XCTAssertEqual(value(context, "takeOverHolds(taken, again)"), "false", "the agent acted after the take-over: ask again")
        XCTAssertEqual(value(context, "takeOverHolds(null, again)"), "false")
        context.evaluateScript("""
        feed.push({ id: 11, actor: "test", kind: "step", title: "✓ 1/3 Tap", at: at(20), status: "done" });
        var run = { active: true, sessionId: "s-1", completedSteps: 1, totalSteps: 3 };
        var test = deviceDriver(feed, run, t + 21000);
        var takenTest = { key: test.key, latestId: test.latestId };
        feed.push({ id: 12, actor: "test", kind: "step", title: "✓ 2/3 Tap", at: at(22), status: "done" });
        """)
        XCTAssertEqual(value(context, "takeOverHolds(takenTest, test)"), "true")
        XCTAssertEqual(value(context, "takeOverHolds(takenTest, deviceDriver(feed, run, t + 23000))"), "false", "the run's next step: ask again")
    }

    // Network and Logs open on the current launch; earlier ones fold until a
    // person opens them.
    func testOnlyLaunchesBeforeTheNewestFoldByDefault() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "launchIsEarlier('3', 5)"), "true")
        XCTAssertEqual(value(context, "launchIsEarlier(5, 5)"), "false", "the current launch stays open")
        XCTAssertEqual(value(context, "launchIsEarlier('7', 5)"), "false", "a launch the list knows before the launch list does is not earlier")
        XCTAssertEqual(value(context, "launchIsEarlier('0', 1)"), "true", "launch 0 is a launch too")
        XCTAssertEqual(value(context, "launchIsEarlier('2', null)"), "false", "with no launch known, nothing folds")
    }

    // The Activity list sorts on any column, either way; ties keep the order
    // the actions happened in.
    func testActivitySortsByEachColumn() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var t = Date.parse("2026-11-04T10:00:00Z");
        var at = function (s) { return new Date(t + s * 1000).toISOString(); };
        var feed = [
          { id: 1, actor: "agent", title: "Tap “General”", at: at(0), endedAt: at(1), status: "done" },
          { id: 2, actor: "viewer", title: "Swipe up", at: at(5), endedAt: at(5.2), status: "done" },
          { id: 3, actor: "test", title: "✓ 1/2 Wait", at: at(9), status: "running" },
          { id: 4, actor: "agent", title: "Launch the app", at: at(12), endedAt: at(15), status: "failed" },
          { id: 5, actor: "viewer", title: "Type “hi”", at: at(20), endedAt: at(21), status: "done" }
        ];
        var ids = function (sort) { return sortActivity(feed, sort).map(function (e) { return e.id; }).join(","); };
        """)
        XCTAssertEqual(value(context, "ids({ key: 'time', dir: 1 })"), "1,2,3,4,5")
        XCTAssertEqual(value(context, "ids({ key: 'time', dir: -1 })"), "5,4,3,2,1")
        XCTAssertEqual(value(context, "ids({ key: 'who', dir: 1 })"), "1,4,3,2,5", "Agent, Test, User — each group in time order")
        XCTAssertEqual(value(context, "ids({ key: 'who', dir: -1 })"), "2,5,3,1,4", "the order turns round, ties do not")
        XCTAssertEqual(value(context, "ids({ key: 'action', dir: 1 })"), "4,2,1,5,3")
        XCTAssertEqual(value(context, "ids({ key: 'result', dir: 1 })"), "4,3,2,1,5", "failed, running, then the quickest first; equal ones in time order")
        XCTAssertEqual(value(context, "ids(null)"), "1,2,3,4,5", "no sort reads as time, oldest first")
        XCTAssertEqual(value(context, "ACTOR_NAMES.viewer"), "User", "a person at a viewer reads as the user")
    }

    func testAGesturePlacesItselfOnTheScreenItWasPlayedOn() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "JSON.stringify(gestureRatios({ from: { x: 201, y: 437 }, to: { x: 201, y: 437 }, screen: { width: 402, height: 874 } }))"),
                       #"{"from":{"x":0.5,"y":0.5},"to":{"x":0.5,"y":0.5},"moved":false}"#)
        XCTAssertEqual(value(context, "gestureRatios({ from: { x: 0, y: 874 }, to: { x: 0, y: 0 } }, { width: 402, height: 874 }).moved"), "true",
                       "without the server's size the page's own is used")
        XCTAssertEqual(value(context, "gestureRatios({ from: { x: 1, y: 1 }, to: { x: 1, y: 1 } }, null)"), "null")
    }

    func testATouchCopiesAsTheToolCallThatRepeatsIt() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "activityToolCall({ kind: 'tap', gesture: { from: { x: 201.4, y: 339.6 }, to: { x: 201.4, y: 339.6 }, press: 0.06 } })"),
                       #"input_tap {"x":201,"y":340}"#)
        XCTAssertEqual(value(context, "activityToolCall({ kind: 'scroll', gesture: { from: { x: 201, y: 655 }, to: { x: 201, y: 345 }, press: 0 } })"),
                       #"input_swipe {"startX":201,"startY":655,"endX":201,"endY":345}"#)
        XCTAssertEqual(value(context, "activityToolCall({ kind: 'type', title: 'Type “a”' })"), "")
        XCTAssertEqual(value(context, "activityToolCall({ kind: 'long-press', gesture: { from: { x: 10, y: 20 }, to: { x: 10, y: 20 }, press: 0.6 } })"),
                       #"input_long_press {"x":10,"y":20,"duration":0.6}"#)
        XCTAssertEqual(value(context, "activityToolCall({ kind: 'fling', gesture: { from: { x: 1, y: 2 }, to: { x: 3, y: 4 }, press: 0 } })"),
                       #"input_swipe {"startX":1,"startY":2,"endX":3,"endY":4,"hold":0}"#)
    }

    func testWhoReportedAnActivityReadsAsAName() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "activityVia({ via: 'mcp' })"), "MCP")
        XCTAssertEqual(value(context, "activityVia({ via: 'cli' })"), "the command line")
        XCTAssertEqual(value(context, "activityVia({ via: 'something-new' })"), "something-new")
        XCTAssertEqual(value(context, "activityVia({})"), "")
    }

    func testAgesReadInSecondsThenMinutes() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "[formatSince(400), formatSince(3200), formatSince(61000), formatSince(7300000)].join(' | ')"), "now | 3 s ago | 1 min ago | 2 h ago")
    }
}

// A recorded run reviewed step by step: which part of it a step covers.
final class WebViewerReviewLogicTests: XCTestCase {
    private func makeContext(file: StaticString = #filePath, line: UInt = #line) throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in
            XCTFail("JS exception: \(exception?.toString() ?? "?")", file: file, line: line)
        }
        context.evaluateScript(WebViewer.asset("js/logic.js"))
        context.evaluateScript("""
        var session = { startedAt: '2026-10-20T21:40:30Z', endedAt: '2026-10-20T21:40:50.500Z', entries: [
          { kind: 'step', at: '2026-10-20T21:40:31.300Z', text: 'Launched com.example.app' },
          { kind: 'step', at: '2026-10-20T21:40:38.775Z', text: '✓ 1/3 Wait for label "General"' },
          { kind: 'log', at: '2026-10-20T21:40:39.000Z', logs: ['On screen:'] },
          { kind: 'step', at: '2026-10-20T21:40:39.743Z', text: '✓ 2/3 Tap label "General"' },
          { kind: 'step', at: '2026-10-20T21:40:44.459Z', text: '✓ 3/3 Wait for label "About"' }
        ] };
        """)
        return context
    }

    private func value(_ context: JSContext, _ expression: String) -> String {
        context.evaluateScript(expression)?.toString() ?? ""
    }

    func testEveryTimeTheEvidenceCarriesIsRead() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "Math.round(parseInstant('2026-10-20 18:40:11.226211-0300')) === Date.parse('2026-10-20T21:40:11.226Z')"), "true", "OSLog's local time with an offset")
        XCTAssertEqual(value(context, "parseInstant(1792532411.5) === 1792532411500"), "true", "state's epoch seconds")
        XCTAssertEqual(value(context, "parseInstant('2026-10-20T21:40:39.743Z') === Date.parse('2026-10-20T21:40:39.743Z')"), "true")
        XCTAssertEqual(value(context, "isNaN(parseInstant('later'))"), "true")
    }

    func testAStepCoversFromItsActionToTheNextStepsAction() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "stepWindows(session).map(w => w.index + ':' + (w.to - w.from)).join(' ')"), "0:7475 1:968 3:4716 4:6041",
                       "a log entry is not a step; the last step runs to the end of the run")
        XCTAssertEqual(value(context, "(w => w.step + ' ' + w.text)(reviewWindow(session, 3, 'step'))"), #"3 ✓ 2/3 Tap label "General""#)
        XCTAssertEqual(value(context, "(w => w.step + ' ' + (w.to - w.from))(reviewWindow(session, -1, 'step'))"), "0 1300", "before the first step")
        XCTAssertEqual(value(context, "(w => (w.to - w.from) + ' ' + w.step)(reviewWindow(session, 3, 'run'))"), "20500 null")
    }

    func testARequestBelongsToTheStepItStartedIn() throws {
        let context = try makeContext()
        context.evaluateScript("var tap = reviewWindow(session, 3, 'step');")
        // Finished during the next step, started during the tap's.
        XCTAssertEqual(value(context, "inWindow('network', { timestamp: '2026-10-20T21:40:44.600Z', durationMilliseconds: 4000 }, tap)"), "true")
        XCTAssertEqual(value(context, "inWindow('network', { timestamp: '2026-10-20T21:40:39.800Z', durationMilliseconds: 900 }, tap)"), "false", "it started before the tap")
        XCTAssertEqual(value(context, "inWindow('logs', { timestamp: '2026-10-20 18:40:40.000000-0300' }, tap)"), "true")
        XCTAssertEqual(value(context, "inWindow('state', { timestamp: Date.parse('2026-10-20T21:40:44.600Z') / 1000 }, tap)"), "false", "the window ends where the next step begins")
    }

    func testStateIsWhatTheModelsHeldAtTheEndOfTheStep() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var t = (s) => Date.parse('2026-10-20T21:40:00Z') / 1000 + s;
        var events = [
          { modelId: 'Cart#1', seq: 1, timestamp: t(32), snapshot: { items: 0 } },
          { modelId: 'Cart#1', seq: 2, timestamp: t(40), snapshot: { items: 1 } },
          { modelId: 'Cart#1', seq: 3, timestamp: t(46), snapshot: { items: 2 } }
        ];
        var folded = foldStateEvents(events, reviewWindow(session, 3, 'step'));
        """)
        XCTAssertEqual(value(context, "folded.latest['Cart#1'].snapshot.items"), "1", "the change after the step is not yet there")
        XCTAssertEqual(value(context, "folded.changes.map(c => c.diffs.map(d => d.path + ' ' + d.before + '→' + d.after).join()).join('|')"), "items 0→1")
        XCTAssertEqual(value(context, "JSON.stringify(folded.lastChange)"), #"{"Cart#1":["items"]}"#)
    }

    // MARK: - Performance

    private let perfSamples = """
    var s = (seq, time, extra) => Object.assign({ seq: seq, time: time }, extra || {});
    var full = (seq, time) => s(seq, time, { cpu: { load: 120, cores: 6 }, gpu: { device: 40, renderer: 30 }, fps: 60,
      app: { cpu: 60, memory: 104857600, energy: { total: 10, cpu: 6, gpu: 2, display: 1, networking: 0.5 } } });
    """

    func testPolledSamplesAreMergedBySeqAndAServerThatBeganAgainReplacesThem() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("""
        var held = { samples: [], marks: [], seq: 0 };
        var a = perfMerge(held, { seq: 2, samples: [s(1, 100), s(2, 101)], marks: [{ id: 1, time: 100.5, label: 'A' }] });
        var b = perfMerge(a, { seq: 4, samples: [s(2, 101), s(3, 102), s(4, 103)], marks: [{ id: 2, time: 102.5, label: 'B' }, { id: 1, time: 100.5, label: 'A' }] });
        var c = perfMerge(b, { seq: 4, samples: [], marks: [{ id: 2, time: 102.5, label: 'B' }] });
        var kept = perfMerge(b, { seq: 4, samples: [] });
        var d = perfMerge(b, { seq: 1, samples: [s(1, 500)], marks: [] });
        var capped = perfMerge(held, { seq: 5, capacity: 3, samples: [s(1, 1), s(2, 2), s(3, 3), s(4, 4), s(5, 5)] });
        """)
        XCTAssertEqual(value(context, "a.samples.map(x => x.seq).join()"), "1,2")
        XCTAssertEqual(value(context, "b.samples.map(x => x.seq).join()"), "1,2,3,4", "a sample seen twice is kept once")
        XCTAssertEqual(value(context, "b.marks.map(x => x.label).join()"), "A,B")
        XCTAssertEqual(value(context, "c.samples.length + ',' + c.seq + ',' + c.reset"), "4,4,false")
        XCTAssertEqual(value(context, "c.marks.map(x => x.label).join()"), "B", "the server's list is whole: a deleted mark goes")
        XCTAssertEqual(value(context, "kept.marks.length"), "2", "an answer without marks keeps those held")
        XCTAssertEqual(value(context, "d.reset + ',' + d.samples.map(x => x.seq).join() + ',' + d.marks.length"), "true,1,0", "a lower seq drops what is held")
        XCTAssertEqual(value(context, "capped.samples.map(x => x.seq).join()"), "3,4,5")
    }

    func testTheWindowEndsNowInTheServersClock() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("""
        var domain = perfDomain(1000000, 5, 300);
        var inside = perfInWindow([s(1, 1005 - 301), s(2, 1005 - 299), s(3, 1005 - 1)], domain);
        """)
        XCTAssertEqual(value(context, "domain.end + ',' + domain.start"), "1005,705")
        XCTAssertEqual(value(context, "inside.map(x => x.seq).join()"), "2,3")
    }

    func testMissingValuesAndLongPausesLeaveGapsInASeries() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("""
        var run = [s(1, 0, { fps: 60 }), s(2, 1, { fps: 59 }), s(3, 2, {}), s(4, 3, { fps: 30 }), s(5, 4, { fps: 31 }), s(6, 20, { fps: 32 })];
        var runs = perfSegments(run, PERF_PICK.fps, perfMaxGap(1));
        """)
        XCTAssertEqual(value(context, "runs.map(r => r.map(p => p.v).join('/')).join(' | ')"), "60/59 | 30/31 | 32", "a missing fps and a 16 s pause each break the line")
        XCTAssertEqual(value(context, "perfMaxGap(1) + ',' + perfMaxGap(2)"), "3,6")
    }

    func testSeriesAreTakenFromASampleWhateverItReports() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("var f = full(1, 10); var bare = s(2, 11, { fps: 0 }); var spike = s(3, 12, { cpu: { load: 10, cores: 5 }, app: { energy: { total: 5, cpu: 4, gpu: 3 } } });")
        XCTAssertEqual(value(context, "PERF_PICK.cpuDevice(f) + ',' + PERF_PICK.cpuApp(f) + ',' + PERF_PICK.memory(f) + ',' + PERF_PICK.gpu(f) + ',' + PERF_PICK.gpuRenderer(f)"), "20,10,100,40,30")
        XCTAssertEqual(value(context, "perfEnergy(f).other"), "0.5", "the rest is the total less what is named")
        XCTAssertEqual(value(context, "perfEnergy(spike).other"), "0", "never below zero")
        XCTAssertEqual(value(context, "String(PERF_PICK.fps(bare)) + ',' + PERF_PICK.cpuDevice(bare) + ',' + PERF_PICK.energy(bare) + ',' + perfEnergy(bare).cpu"), "0,null,null,null")
    }

    func testOneEnergySpikeDoesNotFlattenTheScale() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var calm = []; for (var i = 0; i < 99; i++) calm.push(20);
        var withSpike = calm.concat([1000]);
        """)
        XCTAssertEqual(value(context, "perfRobustMax(withSpike, 1.5, 10)"), "30")
        XCTAssertEqual(value(context, "perfRobustMax([3], 1.5, 10)"), "10", "the floor holds for a quiet app")
        XCTAssertEqual(value(context, "perfRobustMax([], 1.5, 10)"), "10")
        XCTAssertEqual(value(context, "[perfNiceMax(30), perfNiceMax(31), perfNiceMax(0.7), perfNiceMax(180), perfNiceMax(0)].join()"), "50,50,1,200,1")
        XCTAssertEqual(value(context, "perfPercentile([1, 2, 3, 4, 5], 0.5) + ',' + perfPercentile([], 0.5)"), "3,null")
    }

    func testTheSummaryOfAWindowGivesAverageP95AndMax() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("""
        var many = []; for (var i = 1; i <= 20; i++) many.push(s(i, i, { fps: i }));
        var summary = perfSummary(many);
        var none = perfSummary([s(1, 1)]);
        """)
        XCTAssertEqual(value(context, "summary.fps.avg + ',' + summary.fps.max + ',' + summary.fps.p95 + ',' + summary.fps.count"), "10.5,20,19.05,20")
        XCTAssertEqual(value(context, "String(summary.gpu)"), "null")
        XCTAssertEqual(value(context, "String(none.fps)"), "null")
    }

    // MARK: - Performance recordings

    func testRecordingNamesElapsedTimeAndPicksFollowTheirRules() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "perfRecordingName([]) + '|' + perfRecordingName([{ name: 'Recording 2' }, { name: 'Effect on' }, { name: 'Recording 7' }]) + '|' + perfRecordingName(null)"), "Recording 1|Recording 8|Recording 1")
        XCTAssertEqual(value(context, "[perfElapsed(0), perfElapsed(65.4), perfElapsed(3600), perfElapsed(3725)].join()"), "0:00,1:05,1:00:00,1:02:05")
        XCTAssertEqual(value(context, "perfElapsed(null) + perfElapsed(-3)"), "–0:00")
        XCTAssertEqual(value(context, "perfRecordingStatus({ name: 'Effect on' }, 'Sampling every second') + '|' + perfRecordingStatus(null, 'Sampling')"), "Recording “Effect on” · Sampling every second|Sampling")
        context.evaluateScript("var p = perfPickTwo([], 'a'); p = perfPickTwo(p, 'b'); var third = perfPickTwo(p, 'c'); var off = perfPickTwo(p, 'a');")
        XCTAssertEqual(value(context, "p.join() + '|' + third.join() + '|' + off.join()"), "a,b|b,c|b", "a third pick drops the oldest; a picked one toggles off")
        XCTAssertEqual(value(context, "perfCompareOrder({ id: 'n', startedAt: 20 }, { id: 'o', startedAt: 10 }).map(r => r.id).join()"), "o,n")
        XCTAssertEqual(value(context, "perfRecordingFileName({ id: '20261201-k3f9', name: 'Effect ON / v2!' })"), "simtool-performance-effect-on-v2-20261201-k3f9.json")
        XCTAssertEqual(value(context, "perfRecordingFileName({ id: 'x', name: '!!!' })"), "simtool-performance-x.json")
        XCTAssertEqual(value(context, "perfRecordingSeconds({ summary: { seconds: 12 } }) + ',' + perfRecordingSeconds({ startedAt: 10, endedAt: 25 }) + ',' + perfRecordingSeconds({})"), "12,15,0")
    }

    func testARecordingIsDrawnOnItsOwnClockAndTheAxisTicksFitTheSpan() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("""
        var rel = perfRelativeSamples([s(1, 1000, { fps: 60 }), s(2, 1001, { fps: 30 })], 1000);
        var relMarks = perfRelativeMarks([{ id: 1, time: 1090, label: 'M' }], 1000);
        var ticks300 = perfRelativeTicks(300), ticks5400 = perfRelativeTicks(5400);
        """)
        XCTAssertEqual(value(context, "rel.map(r => r.time + ':' + PERF_PICK.fps(r) + ':' + r.seq).join()"), "0:60:1,1:30:2")
        XCTAssertEqual(value(context, "relMarks[0].time + relMarks[0].label"), "90M")
        XCTAssertEqual(value(context, "ticks300.step + ':' + ticks300.ticks.join()"), "60:0,60,120,180,240,300")
        XCTAssertEqual(value(context, "ticks5400.step + ':' + ticks5400.ticks.length"), "900:7")
        XCTAssertEqual(value(context, "perfRelativeTicks(5).ticks.join()"), "0")
    }

    func testAChangeIsGoodOrBadByTheMetricsDirectionAndNeutralWithinThreePercent() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "var d = perfDelta(50, 60, true); d.delta + ':' + d.pct + ':' + d.verdict"), "10:20:good", "more fps is good")
        XCTAssertEqual(value(context, "var e = perfDelta(50, 60, false); e.verdict"), "bad", "more energy is bad")
        XCTAssertEqual(value(context, "perfDelta(10, 8, false).verdict + ',' + perfDelta(60, 50, true).verdict"), "good,bad")
        XCTAssertEqual(value(context, "perfDelta(100, 102.9, false).verdict + ',' + perfDelta(100, 97.1, true).verdict + ',' + perfDelta(100, 103, false).verdict"), "neutral,neutral,bad", "3% is the first that counts")
        XCTAssertEqual(value(context, "var z = perfDelta(0, 5, false); String(z.pct) + z.verdict + ',' + perfDelta(0, 0, false).verdict"), "nullbad,neutral")
        XCTAssertEqual(value(context, "String(perfDelta(null, 5, false)) + String(perfDelta(5, undefined, false))"), "nullnull")
        XCTAssertEqual(value(context, "var t = perfDelta(0.02, 0.03, false, 1); t.delta + ':' + t.pct + ':' + t.verdict"), "0:0:neutral", "what the table shows as equal is no change")
        XCTAssertEqual(value(context, "perfDelta(0.21, 0.24, false, 1).verdict + ',' + perfDelta(8.61, 7.32, false, 1).verdict"), "neutral,good")
        XCTAssertEqual(value(context, "[perfSigned(2.14, 1), perfSigned(-0.44, 1), perfSigned(-0.01, 1), perfSigned(null, 1), perfSigned(20, 0)].join()"), "+2.1,-0.4,0.0,–,+20")
    }

    func testTheCompareTableReadsEachStatAndLeavesMissingOnesEmpty() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var stat = (avg, p) => ({ count: 10, avg: avg, min: 0, p5: avg - 5, p50: avg, p95: p == null ? avg + 5 : p, max: 99 });
        var sumA = { seconds: 300, samples: 298, fps: stat(60), gpu: stat(30), cpu: stat(20), appEnergy: stat(10), appMemoryMB: stat(200) };
        var sumB = { seconds: 300, samples: 298, fps: stat(45), gpu: stat(30.5), cpu: stat(10), appCPU: stat(5), appEnergy: stat(12), appMemoryMB: stat(200) };
        var table = perfCompareTable(sumA, sumB);
        var rowOf = (key, st) => table.filter(r => r.key === key && r.stat === st)[0];
        var seg = perfCompareTable(sumA, sumB, PERF_SEGMENT_ROWS);
        """)
        XCTAssertEqual(value(context, "table.length"), "11")
        XCTAssertEqual(value(context, "var r = rowOf('fps', 'avg'); r.a + ',' + r.b + ',' + r.change.verdict"), "60,45,bad")
        XCTAssertEqual(value(context, "rowOf('fps', 'p5').a + ',' + rowOf('fps', 'p5').b"), "55,40")
        XCTAssertEqual(value(context, "rowOf('gpu', 'avg').change.verdict"), "neutral")
        XCTAssertEqual(value(context, "rowOf('cpu', 'avg').change.verdict + ',' + rowOf('appEnergy', 'avg').change.verdict"), "good,bad")
        XCTAssertEqual(value(context, "var m = rowOf('appCPU', 'avg'); String(m.a) + ',' + m.b + ',' + String(m.change)"), "null,5,null", "a stat one side lacks has no change")
        XCTAssertEqual(value(context, "seg.map(r => r.key + '.' + r.stat).join()"), "fps.avg,gpu.avg,cpu.avg,appCPU.avg,appEnergy.avg,appMemoryMB.max")
        XCTAssertEqual(value(context, "perfCompareTable(null, null)[0].a"), "null")
    }

    func testSegmentsArePairedByLabelAndTheRestIsListedApart() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var seg = (label) => ({ label: label });
        var m = perfMatchSegments([seg('Start'), seg('Effect open'), seg('Scroll'), seg('Start')], [seg('Start'), seg('Effect open'), seg('Done'), seg('Start')]);
        var none = perfMatchSegments(undefined, [seg('Start')]);
        """)
        XCTAssertEqual(value(context, "m.matched.map(p => p.label).join()"), "Start,Effect open,Start", "each label matches once, in A's order")
        XCTAssertEqual(value(context, "m.onlyA.map(s => s.label).join() + '|' + m.onlyB.map(s => s.label).join()"), "Scroll|Done")
        XCTAssertEqual(value(context, "none.matched.length + ',' + none.onlyB.length"), "0,1")
    }

    func testComparisonNotesNameWhatSkewsIt() throws {
        let context = try makeContext()
        context.evaluateScript("""
        var rec = (extra) => Object.assign({ device: { name: 'iPhone Air', osVersion: 'iOS 27.2.1', transport: 'localNetwork' }, app: 'com.example.app' }, extra || {});
        """)
        XCTAssertEqual(value(context, "perfCompareNotes(rec(), rec()).length"), "0")
        XCTAssertEqual(value(context, "perfCompareNotes(rec(), rec({ device: { name: 'iPhone 15', osVersion: 'iOS 26.0' } }))[0]"), "Different devices: A is iPhone Air iOS 27.2.1, B is iPhone 15 iOS 26.0.")
        XCTAssertEqual(value(context, "perfCompareNotes(rec(), rec({ app: null }))[0]"), "Different apps: A is com.example.app, B is none.")
        XCTAssertTrue(value(context, "perfCompareNotes(rec(), rec({ device: { name: 'iPhone Air', osVersion: 'iOS 27.2.1', transport: 'wired' } }))[0]").hasPrefix("B was recorded over cable"))
        XCTAssertTrue(value(context, "perfCompareNotes(rec({ device: { name: 'iPhone Air', osVersion: 'iOS 27.2.1', transport: 'wired' } }), rec({ device: { name: 'iPhone Air', osVersion: 'iOS 27.2.1', transport: 'wired' } }))[0]").hasPrefix("Both were recorded over cable"))
        XCTAssertEqual(value(context, "perfCompareNotes(rec({ device: null }), rec({ device: null })).length"), "0")
    }

    func testTheNearestSampleIsFoundWithinReach() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("var two = [s(1, 10), s(2, 20)];")
        XCTAssertEqual(value(context, "perfNearest(two, 18, 3).seq"), "2")
        XCTAssertEqual(value(context, "String(perfNearest(two, 15, 3))"), "null")
        XCTAssertEqual(value(context, "String(perfNearest([], 15, 3))"), "null")
    }

    func testTheCSVHasARowPerSampleAndPerMarkAndQuotesLabels() throws {
        let context = try makeContext()
        context.evaluateScript(perfSamples)
        context.evaluateScript("""
        var csv = perfCSV([full(1, 1796155952), s(2, 1796155953, { fps: 0 })], [{ id: 1, time: 1796155952.5, label: 'Open, "assistant"' }]);
        var lines = csv.split('\\n');
        """)
        XCTAssertEqual(value(context, "lines[0]"), "time,cpu_device_pct,app_cpu_pct,gpu_device_pct,fps,energy_total,energy_cpu,energy_gpu,energy_display,energy_networking,app_memory_mb,mark")
        XCTAssertEqual(value(context, "lines[1]"), "2026-12-01T20:12:32.000Z,20,10,40,60,10,6,2,1,0.5,100,")
        XCTAssertEqual(value(context, "lines[2]"), "2026-12-01T20:12:32.500Z,,,,,,,,,,,\"Open, \"\"assistant\"\"\"")
        XCTAssertEqual(value(context, "lines[3]"), "2026-12-01T20:12:33.000Z,,,,0,,,,,,,")
        XCTAssertEqual(value(context, "lines.length"), "5", "a trailing newline")
    }

    func testTheStatusLineSaysWhatTheDeviceIsDoing() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "perfStatusText(null)"), "Connecting to the device…")
        XCTAssertEqual(value(context, "perfStatusText({ supported: true, state: 'running', intervalSeconds: 1, sampling: true, app: null })"), "Sampling every second")
        XCTAssertEqual(value(context, "perfStatusText({ supported: true, state: 'idle', sampling: false, app: { bundleId: 'com.example.app', pid: 37 } })"), "Paused · com.example.app · pid 37")
        XCTAssertEqual(value(context, "perfStatusText({ supported: true, state: 'running', intervalSeconds: 1, app: { bundleId: 'com.example.app', pid: 37 } })"), "Sampling every second · com.example.app · pid 37")
        XCTAssertEqual(value(context, "perfStatusText({ supported: true, state: 'retrying', message: 'Lost the device', app: { bundleId: 'com.example.app', pid: null } })"), "Lost the device · com.example.app · not running")
        XCTAssertEqual(value(context, "perfStatusText({ supported: false, state: 'unavailable', message: 'Reads a physical device.' })"), "Reads a physical device.")
        XCTAssertEqual(value(context, "perfDefaultMarkLabel([{}, {}])"), "Mark 3")
    }

    // MARK: - Start an app with launch arguments

    private func json(_ context: JSContext, _ expression: String) -> String {
        context.evaluateScript("JSON.stringify(\(expression))")?.toString() ?? ""
    }

    func testLaunchArgumentsSplitLikeAShellWithoutTheShell() throws {
        let context = try makeContext()
        XCTAssertEqual(json(context, "splitLaunchArguments('-Verbose YES  -Name   x')"), #"["-Verbose","YES","-Name","x"]"#)
        XCTAssertEqual(json(context, #"splitLaunchArguments("-Name 'a b' \"c d\" e\\ f")"#), #"["-Name","a b","c d","e f"]"#)
        XCTAssertEqual(json(context, #"splitLaunchArguments('"say \\"hi\\" \\\\ x"')"#), #"["say \"hi\" \\ x"]"#)
        XCTAssertEqual(json(context, #"splitLaunchArguments("a '' \"\" b")"#), #"["a","","","b"]"#)
        XCTAssertEqual(json(context, #"splitLaunchArguments("a'b c'd")"#), #"["ab cd"]"#)
        XCTAssertEqual(json(context, #"splitLaunchArguments("'open end")"#), #"["open end"]"#)
        XCTAssertEqual(json(context, "splitLaunchArguments('   ')"), "[]")
        XCTAssertEqual(json(context, "splitLaunchArguments(null)"), "[]")
    }

    func testLaunchArgumentsRoundTripThroughTheField() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "formatLaunchArguments(['-Name', 'a b', '', 'q\"x'])"), #"-Name "a b" "" "q\"x""#)
        XCTAssertEqual(value(context, "JSON.stringify(splitLaunchArguments(formatLaunchArguments(['-Name', 'a b', '', 'q\"x', 'back\\\\slash', \"it's\"])))"),
                       value(context, "JSON.stringify(['-Name', 'a b', '', 'q\"x', 'back\\\\slash', \"it's\"])"))
    }

    func testALaunchPreviewIsCutWithAnEllipsisAndKeepsVariablesAsWritten() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "launchArgumentsPreview(['-Account', '${ACCOUNT}'])"), "-Account ${ACCOUNT}")
        XCTAssertEqual(value(context, "launchArgumentsPreview([])"), "")
        let cut = value(context, "launchArgumentsPreview(['-aaaaaaaaaa', '-bbbbbbbbbb', '-cccccccccc'], 20)")
        XCTAssertEqual(cut.count, 20)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertEqual(value(context, "launchArgumentsPreview(['-short'], 20)"), "-short")
    }

    func testLaunchEnvironmentIsKeyValuePerLine() throws {
        let context = try makeContext()
        XCTAssertEqual(json(context, "parseLaunchEnvironment('A=1\\n\\n# note\\n B = x=y \\r\\nEMPTY=')"), #"{"environment":{"A":"1","B":" x=y","EMPTY":""},"invalid":[]}"#)
        XCTAssertEqual(json(context, "parseLaunchEnvironment('novalue\\n=x\\n1BAD=2\\nOK=1').invalid"), #"["novalue","=x","1BAD=2"]"#)
        XCTAssertEqual(value(context, "formatLaunchEnvironment({ A: '1', B: '2' })"), "A=1\nB=2")
        XCTAssertEqual(value(context, "formatLaunchEnvironment(null)"), "")
    }

    func testARecentLaunchIsOneLine() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "launchEntryLabel({ profile: 'staging', arguments: ['-Verbose', 'YES'], environment: {} })"), "staging + -Verbose YES")
        XCTAssertEqual(value(context, "launchEntryLabel({ profile: 'staging', arguments: [], environment: {} })"), "staging")
        XCTAssertEqual(value(context, "launchEntryLabel({ profile: null, arguments: ['-UseProxy', 'YES'], environment: { LOG_LEVEL: 'debug', B: '1' } })"), "-UseProxy YES · 2 env")
        XCTAssertEqual(value(context, "launchEntryLabel({ profile: null, arguments: [], environment: {} })"), "No arguments")
        XCTAssertEqual(value(context, "launchEntryLabel({ profile: null, arguments: [], environment: { K: 'V' } })"), "No arguments · 1 env")
    }

    func testTheAgentsLaunchIsSpelledOutInFull() throws {
        let context = try makeContext()
        XCTAssertEqual(json(context, "launchEntryLines({ profile: null, arguments: ['-UITests', 'YES', '-Name', 'a b'], environment: { LOG: '1', API_URL: 'https://example.test/v1?x=1' } })"),
                       #"{"arguments":"-UITests YES -Name \"a b\"","environment":["API_URL=https://example.test/v1?x=1","LOG=1"]}"#)
        XCTAssertEqual(json(context, "launchEntryLines({ profile: 'staging', arguments: ['-Verbose'], environment: {} })"),
                       #"{"arguments":"profile staging + -Verbose","environment":[]}"#)
        XCTAssertEqual(json(context, "launchEntryLines({ profile: null, arguments: [], environment: {} })"),
                       #"{"arguments":"No arguments","environment":[]}"#)
        XCTAssertEqual(json(context, "launchEntryLines(null)"), #"{"arguments":"No arguments","environment":[]}"#)
    }

    func testTheAppFilterMatchesNameAndBundleIdByWords() throws {
        let context = try makeContext()
        context.evaluateScript("var app = { name: 'Example Debug', bundleId: 'com.example.app.debug' };")
        XCTAssertEqual(value(context, "launchAppMatches(app, '')"), "true")
        XCTAssertEqual(value(context, "launchAppMatches(app, 'EXAMPLE')"), "true")
        XCTAssertEqual(value(context, "launchAppMatches(app, 'app.debug')"), "true")
        XCTAssertEqual(value(context, "launchAppMatches(app, 'debug com')"), "true")
        XCTAssertEqual(value(context, "launchAppMatches(app, 'release')"), "false")
    }

    func testProfilesBelongToTheServedAppOrToEveryAppWhenThereIsNone() throws {
        let context = try makeContext()
        context.evaluateScript("var profiles = [{ name: 'staging' }];")
        XCTAssertEqual(json(context, "launchProfilesFor(profiles, 'com.a', 'com.a')"), #"[{"name":"staging"}]"#)
        XCTAssertEqual(json(context, "launchProfilesFor(profiles, 'com.a', 'com.b')"), "[]")
        XCTAssertEqual(json(context, "launchProfilesFor(profiles, null, 'com.b')"), #"[{"name":"staging"}]"#)
        XCTAssertEqual(json(context, "launchProfilesFor([], null, 'com.b')"), "[]")
    }

    func testTheCustomFormStartsFromTheLastLaunchWithoutAProfile() throws {
        let context = try makeContext()
        XCTAssertEqual(json(context, "lastCustomLaunch({ recent: [{ profile: 'p', arguments: ['x'] }, { profile: null, arguments: ['-A'] }, { profile: null, arguments: ['-B'] }] })"), #"{"profile":null,"arguments":["-A"]}"#)
        XCTAssertEqual(json(context, "lastCustomLaunch({ recent: [{ profile: 'p' }] })"), "null")
        XCTAssertEqual(json(context, "lastCustomLaunch({})"), "null")
    }

    func testLaunchTimesAreUnixSeconds() throws {
        let context = try makeContext()
        XCTAssertEqual(value(context, "launchAgo(1000000 - 300, 1000000 * 1000)"), "5 min ago")
        XCTAssertEqual(value(context, "launchAgo(1000000, 1000000 * 1000)"), "just now")
        XCTAssertEqual(value(context, "launchAgo(null, 0)"), "")
    }
}
