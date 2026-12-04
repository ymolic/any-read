import XCTest
@testable import AnyDiagnostics

final class DiagnosticsTests: XCTestCase, @unchecked Sendable {
    func makeLogger(bytes: Int = 1024 * 1024) -> Diagnostics {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var cfg = DiagnosticConfiguration(appId: "anyread", root: root, appVersion: "1.2.3", appBuild: "42")
        cfg.chunkBytes = 2048; cfg.maximumBytes = bytes
        return Diagnostics(configuration: cfg)
    }
    func testLevelsPrivacyScopeAndAck() async throws {
        let logger = makeLogger(); defer { try? FileManager.default.removeItem(at: logger.configuration.root) }
        logger.configure(scope: "alice", minimum: .info, moduleLevels: ["player": .trace])
        logger.log(.debug, module: "network", event: "filtered")
        logger.log(.trace, module: "player", event: "state", fields: ["token": .string("do-not-save"), "message": .string("https://private.test/?key=value Bearer secret-token"), "http_status": .integer(503)])
        logger.log(.critical, module: "player", event: "failed")
        let result = try await logger.nextBatch(scope: "alice")
        let (batch, file) = try XCTUnwrap(result)
        XCTAssertEqual(batch.events.count, 2)
        XCTAssertEqual(batch.events[0].level, .trace)
        XCTAssertNil(batch.events[0].fields["token"])
        let json = String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)
        XCTAssertFalse(json.contains("private.test")); XCTAssertFalse(json.contains("secret-token"))
        let bob = try await logger.nextBatch(scope: "bob"); XCTAssertNil(bob)
        try await logger.acknowledge(file)
        let after = try await logger.nextBatch(scope: "alice"); XCTAssertNil(after)
        let files = try await logger.files(scope: "alice"); XCTAssertTrue(files[0].uploaded)
        XCTAssertEqual(batch.events[0].appBuild, "42")
    }
    func testRotationQuotaRetentionAndRecovery() async throws {
        let logger = makeLogger(bytes: 8000); let root = logger.configuration.root
        defer { try? FileManager.default.removeItem(at: root) }
        logger.configure(scope: "alice", minimum: .trace)
        for i in 0..<60 { logger.log(.debug, module: "test", event: "rotation", fields: ["count": .integer(Int64(i))]) }
        try await logger.flush()
        let files = try await logger.files(scope: "alice")
        XCTAssertGreaterThan(files.count, 1); XCTAssertLessThanOrEqual(files.reduce(0) { $0 + $1.bytes }, 8000)
        let old = root.appendingPathComponent(DiagnosticCalendar.day(Date().addingTimeInterval(-7 * 86400)))
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: old.appendingPathComponent("old"))
        try await logger.flush(); XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        let good = try XCTUnwrap(files.last)
        let open = good.url.deletingPathExtension().appendingPathExtension("open")
        try FileManager.default.moveItem(at: good.url, to: open)
        let h = try FileHandle(forWritingTo: open); try h.seekToEnd(); try h.write(contentsOf: Data("{partial".utf8)); try h.close()
        let restarted = Diagnostics(configuration: logger.configuration)
        let recovered = try await restarted.nextBatch(scope: "alice"); XCTAssertNotNil(recovered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: open.path))
    }
    func testCalendarAndLevels() {
        let midnight = Date(timeIntervalSince1970: 1795795200) // invariant boundary checked by offset
        XCTAssertEqual(DiagnosticCalendar.day(midnight), DiagnosticCalendar.day(midnight.addingTimeInterval(1)))
        XCTAssertEqual(DiagnosticLevel.allCases.sorted(), [.trace, .debug, .info, .warning, .error, .critical])
        XCTAssertEqual(DiagnosticPrivacy.fields(["Authorization": .string("abc")]), [:])
    }
    @MainActor func testRetryAndReceipt() async throws {
        let logger = makeLogger(); defer { try? FileManager.default.removeItem(at: logger.configuration.root) }
        logger.configure(scope: "alice"); logger.log(module: "test", event: "upload")
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let transport = MockTransport()
        let uploader = DiagnosticUploader(logger: logger, transport: transport, defaults: defaults)
        let creds = DiagnosticCredentials(scope: "alice", bearer: "test-only")
        let failed = try await uploader.upload(credentials: { creds }); XCTAssertEqual(failed, 0)
        let retained = try await logger.nextBatch(scope: "alice"); XCTAssertNotNil(retained)
        await transport.succeed()
        let backedOff = try await uploader.upload(credentials: { creds }); XCTAssertEqual(backedOff, 0)
        let sent = try await uploader.upload(force: true, credentials: { creds }); XCTAssertEqual(sent, 1)
        let empty = try await logger.nextBatch(scope: "alice"); XCTAssertNil(empty)
    }
    @MainActor func testAccountSwitchDuringUploadKeepsOriginalBatch() async throws {
        let logger = makeLogger(); defer { try? FileManager.default.removeItem(at: logger.configuration.root) }
        logger.configure(scope: "alice"); logger.log(module: "test", event: "upload")
        let transport = PausedTransport()
        let uploader = DiagnosticUploader(logger: logger, transport: transport, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let identity = TestIdentity()
        let task = Task { try await uploader.upload(credentials: { identity.current }) }
        await transport.waitForSend()
        identity.current = DiagnosticCredentials(scope: "bob", bearer: "bob-test")
        logger.configure(scope: "bob")
        await transport.resume()
        do { _ = try await task.value; XCTFail("Changed identity must cancel acknowledgement") }
        catch is CancellationError {}
        let alice = try await logger.nextBatch(scope: "alice"); XCTAssertNotNil(alice)
        let bob = try await logger.nextBatch(scope: "bob"); XCTAssertNil(bob)
    }
    @MainActor func testWrongReceiptNeverAcknowledges() async throws {
        let logger = makeLogger(); defer { try? FileManager.default.removeItem(at: logger.configuration.root) }
        logger.configure(scope: "alice"); logger.log(module: "test", event: "upload")
        let uploader = DiagnosticUploader(logger: logger, transport: WrongReceiptTransport(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
        do {
            _ = try await uploader.upload(credentials: { DiagnosticCredentials(scope: "alice", bearer: "test") })
            XCTFail("Wrong batch receipt must fail")
        } catch {}
        let pending = try await logger.nextBatch(scope: "alice"); XCTAssertNotNil(pending)
    }
}
@MainActor private final class TestIdentity {
    var current = DiagnosticCredentials(scope: "alice", bearer: "alice-test")
}
private actor PausedTransport: DiagnosticTransport {
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var response: CheckedContinuation<Void, Never>?
    func waitForSend() async {
        if !started { await withCheckedContinuation { waiter = $0 } }
    }
    func resume() { response?.resume(); response = nil }
    func send(_ batch: DiagnosticBatch, bearer: String) async throws -> DiagnosticUploadResult {
        await withCheckedContinuation { continuation in
            response = continuation; started = true; waiter?.resume(); waiter = nil
        }
        return DiagnosticUploadResult(status: 201, acknowledgedBatch: batch.batchId)
    }
}
private struct WrongReceiptTransport: DiagnosticTransport {
    func send(_ batch: DiagnosticBatch, bearer: String) async throws -> DiagnosticUploadResult {
        DiagnosticUploadResult(status: 201, acknowledgedBatch: "wrong-batch")
    }
}
private actor MockTransport: DiagnosticTransport {
    var success = false
    func succeed() { success = true }
    func send(_ batch: DiagnosticBatch, bearer: String) async throws -> DiagnosticUploadResult {
        DiagnosticUploadResult(status: success ? 200 : 503, acknowledgedBatch: success ? batch.batchId : nil)
    }
}
