import Foundation
import AppKit
import FlyingFox
import FlyingSocks

/// Plays Spotify tracks through librespot running as a hidden Spotify Connect device.
///
/// Architecture:
/// 1. librespot is spawned with `--backend pipe`, emitting raw S16LE stereo
///    44.1 kHz PCM on stdout while acting as a Connect device named "NullPlayer".
/// 2. A loopback HTTP bridge (127.0.0.1:8919) wraps that PCM in an endless
///    WAV stream at `GET /spotify.wav`, which the existing StreamingAudioPlayer
///    plays like any radio stream.
/// 3. Track playback is commanded over the Web API (`PUT me/player/play`)
///    targeting the librespot device.
/// 4. librespot's `--onevent` hook curls `GET /librespot-event` on the bridge;
///    on end-of-track the WAV body is finished so the player EOFs and the
///    engine advances naturally.
/// 5. A keepalive task broadcasts silence when librespot produces no PCM
///    (device idle, pauses) so the HTTP stream never stalls out.
final class SpotifyPlaybackEngine {
    static let shared = SpotifyPlaybackEngine()

    static let bridgePort: UInt16 = 8919
    static let deviceName = "NullPlayer"

    // MARK: - State

    private let lock = NSLock()
    private var consumers: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var lastPCMDate = Date.distantPast
    /// Ignore stop/end events shortly after starting a track (librespot emits
    /// transient "stopped" events while switching tracks).
    private var ignoreStopUntil = Date.distantPast
    private var stderrLines: [String] = []

    private var process: Process?
    private var server: HTTPServer?
    private var serverTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stop()
        }
    }

    // MARK: - Public API

    /// Start playback of a Spotify track. Throws descriptive `SpotifyError`s
    /// for all failure modes (no Premium, missing scopes, no librespot, ...).
    func playTrack(_ track: SpotifyTrack) async throws {
        let manager = SpotifyManager.shared
        guard let client = manager.serverClient else {
            throw SpotifyError.notAuthenticated
        }
        if let product = manager.account?.product, product != "premium" {
            throw SpotifyError.premiumRequired
        }
        // Logins that predate playback support lack the streaming scopes;
        // the refresh flow keeps the original grant, so a re-login is needed.
        guard client.grantedScope?.contains("streaming") == true else {
            throw SpotifyError.playbackAuthorizationMissing
        }

        let token = try await client.validAccessToken()
        try await ensureRunning(accessToken: token)
        let deviceId = try await waitForDevice(client: client)

        lock.lock()
        ignoreStopUntil = Date().addingTimeInterval(4)
        lock.unlock()

        try await client.startPlayback(deviceId: deviceId, uris: ["spotify:track:\(track.id)"])

        // Fresh nonce per play so the audio player opens a new bridge connection
        let url = URL(string: "http://127.0.0.1:\(Self.bridgePort)/spotify.wav?n=\(UUID().uuidString)")!
        let playbackTrack = Track(
            url: url,
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: nil
        )
        await MainActor.run {
            WindowManager.shared.audioEngine.playNow([playbackTrack])
        }
    }

    /// Terminate librespot and close all bridge streams.
    func stop() {
        lock.lock()
        let proc = process
        process = nil
        let continuations = Array(consumers.values)
        consumers.removeAll()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        lock.unlock()

        proc?.terminationHandler = nil
        proc?.terminate()
        for continuation in continuations { continuation.finish() }
    }

    // MARK: - librespot Process

    private func ensureRunning(accessToken: String) async throws {
        try await startServerIfNeeded()

        lock.lock()
        let running = process?.isRunning ?? false
        lock.unlock()
        if running { return }

        let binary = try Self.findLibrespot()
        let supportDir = try appSupportDirectory()
        let cacheDir = supportDir.appendingPathComponent("librespot", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let eventScript = try writeEventScript(in: supportDir)

        let proc = Process()
        proc.executableURL = binary
        // NOTE: the access token appears in the process arguments (visible in
        // `ps`). It is short-lived (~1 hour) and this is a local single-user
        // app, so this is accepted for now.
        proc.arguments = [
            "--name", Self.deviceName,
            "--backend", "pipe",
            "--format", "S16",
            "--bitrate", "320",
            "--access-token", accessToken,
            "--system-cache", cacheDir.path,
            "--disable-discovery",
            "--onevent", eventScript.path
        ]

        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.broadcast(data)
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.appendStderr(text)
        }
        proc.terminationHandler = { [weak self] p in
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            NSLog("SpotifyPlaybackEngine: librespot exited (status %d)", p.terminationStatus)
            guard let self else { return }
            self.lock.lock()
            if self.process === p { self.process = nil }
            self.lock.unlock()
        }

        try proc.run()
        lock.lock()
        process = proc
        stderrLines.removeAll()
        lock.unlock()
        startKeepaliveIfNeeded()
        NSLog("SpotifyPlaybackEngine: launched librespot (pid %d) from %@", proc.processIdentifier, binary.path)
    }

    private static func findLibrespot() throws -> URL {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "librespot"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        for path in ["/opt/homebrew/bin/librespot", "/usr/local/bin/librespot"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        throw SpotifyError.librespotNotFound
    }

    private func appSupportDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = base.appendingPathComponent("NullPlayer", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Shell script passed to librespot `--onevent`; forwards player events
    /// to the loopback bridge.
    private func writeEventScript(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("librespot-event.sh")
        let script = """
        #!/bin/sh
        /usr/bin/curl -s -m 2 "http://127.0.0.1:\(Self.bridgePort)/librespot-event?event=${PLAYER_EVENT:-unknown}&track=${TRACK_ID}" >/dev/null 2>&1 || true
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func appendStderr(_ text: String) {
        NSLog("librespot: %@", text.trimmingCharacters(in: .whitespacesAndNewlines))
        lock.lock()
        stderrLines.append(contentsOf: text.split(separator: "\n").map(String.init))
        if stderrLines.count > 40 {
            stderrLines.removeFirst(stderrLines.count - 40)
        }
        lock.unlock()
    }

    private func stderrTailText() -> String {
        lock.lock()
        let tail = stderrLines.suffix(6).joined(separator: "\n")
        lock.unlock()
        return tail.isEmpty ? "librespot exited unexpectedly" : tail
    }

    // MARK: - Spotify Connect Device

    /// Poll the Web API until the librespot Connect device appears (~10 s).
    private func waitForDevice(client: SpotifyServerClient) async throws -> String {
        for attempt in 0..<10 {
            lock.lock()
            let running = process?.isRunning ?? false
            lock.unlock()
            if !running {
                throw SpotifyError.librespotFailed(stderrTailText())
            }
            if let devices = try? await client.getDevices(),
               let device = devices.first(where: { $0.name == Self.deviceName }),
               let id = device.id {
                return id
            }
            if attempt < 9 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        throw SpotifyError.connectDeviceNotFound
    }

    // MARK: - Loopback HTTP Bridge

    private func startServerIfNeeded() async throws {
        lock.lock()
        let existing = server
        lock.unlock()
        if existing != nil { return }

        let address = try sockaddr_in.inet(ip4: "127.0.0.1", port: Self.bridgePort)
        let newServer = HTTPServer(address: address)

        await newServer.appendRoute("GET /spotify.wav") { [weak self] _ in
            guard let self else { return HTTPResponse(statusCode: .notFound) }
            return self.makeWAVResponse()
        }
        await newServer.appendRoute("GET /librespot-event") { [weak self] request in
            let event = request.query["event"] ?? "unknown"
            self?.handlePlayerEvent(event)
            return HTTPResponse(statusCode: .ok)
        }

        lock.lock()
        server = newServer
        lock.unlock()
        serverTask = Task {
            do {
                try await newServer.run()
            } catch {
                NSLog("SpotifyPlaybackEngine: bridge server stopped: %@", error.localizedDescription)
            }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    private func makeWAVResponse() -> HTTPResponse {
        let id = UUID()
        let stream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(256)) { continuation in
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.consumers.removeValue(forKey: id)
                self.lock.unlock()
            }
            self.lock.lock()
            self.consumers[id] = continuation
            self.lock.unlock()
        }
        let body = HTTPBodySequence(from: PCMByteStream(header: Self.wavHeader(), chunks: stream))
        return HTTPResponse(
            statusCode: .ok,
            headers: [HTTPHeader("Content-Type"): "audio/wav"],
            body: body
        )
    }

    private func handlePlayerEvent(_ event: String) {
        NSLog("SpotifyPlaybackEngine: librespot event: %@", event)
        switch event {
        case "stopped", "end_of_track", "endoftrack":
            lock.lock()
            let ignore = Date() < ignoreStopUntil
            lock.unlock()
            guard !ignore else { return }
            finishAllConsumers()
        default:
            break
        }
    }

    private func broadcast(_ data: Data) {
        lock.lock()
        lastPCMDate = Date()
        let continuations = Array(consumers.values)
        lock.unlock()
        for continuation in continuations {
            continuation.yield(data)
        }
    }

    private func finishAllConsumers() {
        lock.lock()
        let continuations = Array(consumers.values)
        consumers.removeAll()
        lock.unlock()
        for continuation in continuations {
            continuation.finish()
        }
    }

    /// Broadcast silence when librespot is not producing PCM (idle/paused)
    /// so open WAV streams don't stall or time out.
    private func startKeepaliveIfNeeded() {
        lock.lock()
        let needed = keepaliveTask == nil
        lock.unlock()
        guard needed else { return }

        let task = Task { [weak self] in
            // 0.25 s of 16-bit stereo 44.1 kHz silence (4-byte frame aligned)
            let silence = Data(count: 44_100)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { return }
                self.lock.lock()
                let idle = Date().timeIntervalSince(self.lastPCMDate) > 0.55
                let continuations = idle ? Array(self.consumers.values) : []
                self.lock.unlock()
                for continuation in continuations {
                    continuation.yield(silence)
                }
            }
        }
        lock.lock()
        keepaliveTask = task
        lock.unlock()
    }

    // MARK: - WAV Header

    /// 44-byte RIFF/WAVE header for an endless (0xFFFFFFFF-sized) S16LE
    /// stereo 44.1 kHz PCM stream.
    private static func wavHeader() -> Data {
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE32(&data, 16)          // fmt chunk size
        appendLE16(&data, 1)           // PCM
        appendLE16(&data, 2)           // stereo
        appendLE32(&data, 44_100)      // sample rate
        appendLE32(&data, 176_400)     // byte rate
        appendLE16(&data, 4)           // block align
        appendLE16(&data, 16)          // bits per sample
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])
        return data
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8(value >> 8))
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    // MARK: - Byte Stream

    /// WAV header followed by relayed PCM chunks, exposed as the buffered
    /// byte sequence FlyingFox expects for a chunked response body.
    private struct PCMByteStream: AsyncBufferedSequence, @unchecked Sendable {
        typealias Element = UInt8

        let header: Data
        let chunks: AsyncStream<Data>

        func makeAsyncIterator() -> Iterator {
            Iterator(pending: header, chunks: chunks.makeAsyncIterator())
        }

        struct Iterator: AsyncBufferedIteratorProtocol {
            var pending: Data
            var chunks: AsyncStream<Data>.AsyncIterator

            mutating func next() async throws -> UInt8? {
                guard let buffer = try await nextBuffer(suggested: 1) else { return nil }
                return buffer.first
            }

            mutating func nextBuffer(suggested count: Int) async throws -> [UInt8]? {
                while pending.isEmpty {
                    guard let chunk = await chunks.next() else { return nil }
                    pending = chunk
                }
                let take = Swift.max(1, Swift.min(count, pending.count))
                let buffer = [UInt8](pending.prefix(take))
                pending.removeFirst(take)
                return buffer
            }
        }
    }
}
