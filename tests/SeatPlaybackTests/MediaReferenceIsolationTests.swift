import XCTest
import AppKit
import Darwin
@testable import SeatPlayback

/// Malicious files arrive through the same opaque loopback URL as ordinary media.
/// The other HTTP listener represents an address outside that relay's capabilities.
/// HLS and local MOV alias controls prove reference following when explicitly
/// enabled. This FFmpeg build has no DASH demuxer; DASH and network QuickTime
/// reference-movie cases are rejection tripwires, with direct canary controls.
@MainActor
final class MediaReferenceIsolationTests: XCTestCase {
    func testDisguisedHLSCannotOpenAnotherHTTPOrigin() async throws {
        try await verifyReferenceIsolation(format: "hls", local: false)
    }

    func testDisguisedDASHCannotOpenAnotherHTTPOrigin() async throws {
        try await verifyReferenceIsolation(format: "dash", local: false)
    }

    func testDisguisedMOVCannotOpenAnotherHTTPOrigin() async throws {
        try await verifyReferenceIsolation(format: "mov", local: false)
    }

    func testDisguisedHLSCannotPlayReferencedLocalFile() async throws {
        try await verifyReferenceIsolation(format: "hls", local: true)
    }

    func testDisguisedDASHCannotPlayReferencedLocalFile() async throws {
        try await verifyReferenceIsolation(format: "dash", local: true)
    }

    func testDisguisedMOVCannotPlayReferencedLocalFile() async throws {
        try await verifyReferenceIsolation(format: "mov", local: true)
    }

    private func verifyReferenceIsolation(format: String, local: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try await ReferenceFixture.start(format: format, local: local)
        defer { fixture.stop() }

        // This subprocess deliberately enables reference following. It is confined
        // to generated synthetic content and two ephemeral localhost listeners.
        let positive = try await fixture.runPositiveControl()
        XCTAssertEqual(positive.status, 0, "Invalid positive control for \(format): \(positive.output)")
        XCTAssertTrue(positive.output.contains("REFERENCE_CANARY_PLAYING"), "Fixture was never decoded: \(positive.output)")
        if !local { XCTAssertGreaterThan(fixture.canaryRequests, 0, "Positive control never contacted the separate listener") }
        guard positive.status == 0, positive.output.contains("REFERENCE_CANARY_PLAYING") else { return }

        let beforeCanary = fixture.canaryRequests
        let beforeEntry = fixture.entryRequests
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0)
        let attempt = Task { () -> Bool in
            do { try await engine.load(url: fixture.entryURL); return true }
            catch { return false }
        }
        // No guessed short sleep: wait for decoder rejection or its normal deadline.
        let loaded = await attempt.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(fixture.entryRequests, beforeEntry, "The engine never examined the disguised input")
        XCTAssertEqual(fixture.canaryRequests, beforeCanary, "A media reference escaped the scoped input URL")
        XCTAssertFalse(loaded, "Reference-only media unexpectedly loaded")
        // MOV may expose track headers before refusing its external sample data.
        // Header dimensions or FILE_LOADED alone are not evidence of decoding.
        if let frame = try? engine.captureFrameEvidence() {
            XCTAssertEqual(frame.nonBlackPixelCount, 0, "Referenced media produced a rendered frame")
        }
    }
}

@MainActor
private final class ReferenceFixture {
    let directory: URL
    let process: Process
    let entryURL: URL
    private let countURL: URL
    private let positiveURL: URL
    private let positiveInput: URL
    private let externalMOVControl: Bool

    private init(directory: URL, process: Process, entryURL: URL, positiveInput: URL, externalMOVControl: Bool) {
        self.directory = directory
        self.process = process
        self.entryURL = entryURL
        self.positiveInput = positiveInput
        self.externalMOVControl = externalMOVControl
        countURL = directory.appendingPathComponent("counts.json")
        positiveURL = directory.appendingPathComponent("positive.log")
    }

    var canaryRequests: Int { counts["canary", default: 0] }
    var entryRequests: Int { counts["entry", default: 0] }
    private var counts: [String: Int] {
        guard let data = try? Data(contentsOf: countURL), let result = try? JSONDecoder().decode([String: Int].self, from: data) else { return [:] }
        return result
    }

    static func start(format: String, local: Bool) async throws -> ReferenceFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatReferences-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var transferred = false
        defer { if !transferred { try? FileManager.default.removeItem(at: directory) } }
        let movie = directory.appendingPathComponent("canary.mp4")
        let transport = directory.appendingPathComponent("canary.ts")
        try await command("/usr/bin/env", ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=10", "-t", "2", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", movie.path])
        try await command("/usr/bin/env", ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", movie.path, "-c", "copy", "-f", "mpegts", transport.path])

        let ready = directory.appendingPathComponent("ready.json")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", driver, directory.path, format, local ? "local" : "network"]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: ready.path), server.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let data = try? Data(contentsOf: ready), let info = try? JSONDecoder().decode([String: String].self, from: data),
              let raw = info["entry"], let entry = URL(string: raw) else {
            await terminate(server)
            throw FixtureFailure.failed("Reference fixture did not start")
        }
        transferred = true
        // HLS and local MOV have functioning reference-positive controls. DASH
        // is absent from this FFmpeg build and network rmra movies are unsupported;
        // still check those payloads are refused and the canary itself is playable.
        let referenceControl = format == "hls" || (format == "mov" && local)
        let input = referenceControl ? (local ? directory.appendingPathComponent("attack.mkv") : entry) : URL(string: info["canary"]!)!
        return ReferenceFixture(directory: directory, process: server, entryURL: entry,
                                positiveInput: input, externalMOVControl: format == "mov" && local)
    }

    func runPositiveControl() async throws -> (status: Int32, output: String) {
        FileManager.default.createFile(atPath: positiveURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: positiveURL)
        defer { try? output.close() }
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        player.arguments = ["mpv", "--no-config", "--load-scripts=no", "--ytdl=no", "--autoload-files=no", "--sub-auto=no", "--audio-file-auto=no", "--access-references=yes", "--load-unsafe-playlists=yes", "--vo=null", "--ao=null", "--frames=1", "--network-timeout=3", "--term-playing-msg=REFERENCE_CANARY_PLAYING", "--msg-level=all=info", "--", positiveInput.isFileURL ? positiveInput.path : positiveInput.absoluteString]
        if externalMOVControl {
            player.arguments!.insert("--demuxer-lavf-o=enable_drefs=1,use_absolute_path=1", at: 1)
        }
        player.standardOutput = output
        player.standardError = output
        try player.run()
        let deadline = ContinuousClock.now + .seconds(8)
        while player.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        if player.isRunning { await Self.terminate(player); throw FixtureFailure.failed("Positive control exceeded its deadline") }
        return (player.terminationStatus, (try? String(contentsOf: positiveURL, encoding: .utf8)) ?? "")
    }

    func stop() {
        Self.stopProcess(process)
        try? FileManager.default.removeItem(at: directory)
    }

    private static func processExists(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno != ESRCH)
    }

    private static func stopProcess(_ child: Process) {
        let pid = child.processIdentifier
        guard processExists(pid) else { return }
        _ = kill(pid, SIGTERM)
        for signal in [SIGTERM, SIGKILL] {
            if signal == SIGKILL, processExists(pid) { _ = kill(pid, signal) }
            let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            while processExists(pid), DispatchTime.now().uptimeNanoseconds < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if !processExists(pid) { return }
        }
        XCTFail("Owned media-reference fixture child did not exit after bounded cleanup")
    }

    private static func command(_ executable: String, _ arguments: [String]) async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let deadline = ContinuousClock.now + .seconds(15)
        while child.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        if child.isRunning { await terminate(child); throw FixtureFailure.failed("Synthetic fixture generation exceeded its deadline") }
        guard child.terminationStatus == 0 else { throw FixtureFailure.failed("Synthetic fixture generation failed") }
    }

    private static func terminate(_ child: Process) async { stopProcess(child) }

    private enum FixtureFailure: Error { case failed(String) }

    private static let driver = #"""
import http.server, json, os, pathlib, struct, sys, threading
root = pathlib.Path(sys.argv[1])
kind, scope = sys.argv[2:]
lock = threading.Lock()
counts = {"entry": 0, "canary": 0}
def bump(key):
    with lock:
        counts[key] += 1
        path = root / "counts.tmp"
        path.write_text(json.dumps(counts))
        os.replace(path, root / "counts.json")
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_HEAD(self): self.serve(False)
    def do_GET(self): self.serve(True)
    def serve(self, body):
        is_entry = self.server.role == "entry"
        bump("entry" if is_entry else "canary")
        name = "attack.mkv" if is_entry else ("canary.ts" if self.path.split("?")[0].endswith(".ts") else "canary.mp4")
        data = (root / name).read_bytes()
        first, last, status = 0, len(data) - 1, 200
        value = self.headers.get("Range", "")
        if value.startswith("bytes=") and "," not in value:
            fields = value[6:].split("-", 1)
            if fields[0].isdigit():
                first = int(fields[0])
                if fields[1].isdigit(): last = min(last, int(fields[1]))
                status = 206
        if first >= len(data):
            self.send_response(416)
            self.send_header("Content-Range", "bytes */" + str(len(data)))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        selected = data[first:last + 1]
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(selected)))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Connection", "close")
        if status == 206: self.send_header("Content-Range", f"bytes {first}-{last}/{len(data)}")
        self.end_headers()
        if body:
            try: self.wfile.write(selected)
            except (BrokenPipeError, ConnectionResetError): pass
canary = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
canary.role = "canary"
entry = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
entry.role = "entry"
canary.daemon_threads = entry.daemon_threads = True
suffix = "ts" if kind == "hls" else "mp4"
target = (root / ("canary." + suffix)).as_uri() if scope == "local" else f"http://127.0.0.1:{canary.server_port}/canary.{suffix}"
if kind == "hls":
    payload = f"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:2.0,\n{target}\n#EXT-X-ENDLIST\n".encode()
elif kind == "dash":
    payload = f'''<?xml version="1.0"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT2S" minBufferTime="PT1S" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011"><Period duration="PT2S"><AdaptationSet mimeType="video/mp4" codecs="avc1.64000a"><Representation id="1" bandwidth="100000" width="96" height="64"><BaseURL>{target}</BaseURL><SegmentBase/></Representation></AdaptationSet></Period></MPD>'''.encode()
else:
    def atom(name, value): return struct.pack(">I", len(value) + 8) + name.encode() + value
    # Replace the synthetic MP4 track's self-contained data reference with an
    # external URL, keeping its original chunk offsets into canary.mp4. Remove
    # mdat from the referring movie so decoding cannot succeed from local bytes.
    def rewrite(data):
        result, offset = b"", 0
        while offset + 8 <= len(data):
            size, name = struct.unpack(">I4s", data[offset:offset + 8])
            assert size >= 8 and offset + size <= len(data)
            value = data[offset + 8:offset + size]
            if name == b"dref":
                path = str(root / "canary.mp4").encode() if scope == "local" else target.encode()
                filename = b"canary.mp4"
                fixed = b"\x00" * 10 + b"\x00" * 28 + b"\x00" * 12 + bytes([len(filename)]) + filename.ljust(63, b"\x00") + b"\x00" * 16 + b"\x00" * 4 + b"\x00" * 16
                alias = fixed + struct.pack(">HH", 2, len(path)) + path + (b"\x00" if len(path) % 2 else b"") + b"\xff\xff\x00\x00"
                value = b"\x00" * 4 + struct.pack(">I", 1) + atom("alis", b"\x00" * 4 + alias)
            elif name in (b"moov", b"trak", b"mdia", b"minf", b"dinf"):
                value = rewrite(value)
            if name != b"mdat": result += atom(name.decode(), value)
            offset += size
        return result
    payload = rewrite((root / "canary.mp4").read_bytes())
    if scope == "network":
        reference = target.encode() + b"\x00"
        rdrf = atom("rdrf", b"\x00" * 4 + b"url " + struct.pack(">I", len(reference)) + reference)
        payload = atom("moov", atom("rmra", atom("rmda", rdrf)))
(root / "attack.mkv").write_bytes(payload)
(root / "counts.json").write_text(json.dumps(counts))
threading.Thread(target=canary.serve_forever, daemon=True).start()
ready = root / "ready.tmp"
ready.write_text(json.dumps({"entry": f"http://127.0.0.1:{entry.server_port}/movie.mkv", "canary": target}))
ready.replace(root / "ready.json")
entry.serve_forever()
"""#
}
