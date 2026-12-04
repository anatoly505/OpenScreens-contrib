import XCTest
@testable import RFBProtocol
@testable import RFBTransport
@testable import rootshellVNC

@MainActor
final class VNCFileTransferControllerTests: XCTestCase {
    private typealias P = AppleFileTransferProtocol

    // MARK: - Drag-out

    func testTargetAppearsOnlyWhenTheMacAnnouncesAFileDrag() {
        let controller = VNCFileTransferController()
        controller.updateSupport(upload: true, download: true)
        controller.observePointer(buttonMask: 1, x: 100, y: 100)
        controller.observePointer(buttonMask: 1, x: 160, y: 100)
        XCTAssertTrue(controller.remoteDragInProgress)
        XCTAssertFalse(controller.showsDragOutTarget, "A window drag is not a file drag")

        controller.handle(reply(paths: ["/Users/x/Desktop/a.txt"]))
        XCTAssertTrue(controller.showsDragOutTarget)
        XCTAssertEqual(controller.remoteDraggedNames, ["a.txt"])

        controller.observePointer(buttonMask: 0, x: 160, y: 100)
        XCTAssertFalse(controller.showsDragOutTarget)
        XCTAssertTrue(controller.remoteDraggedNames.isEmpty)
        XCTAssertTrue(controller.transfers.isEmpty, "Released outside the target")
    }

    func testReleaseOverTargetDownloadsWhicheverHandleTheMacUses() {
        let controller = VNCFileTransferController()
        controller.updateSupport(upload: true, download: true)
        controller.dragOutTarget = CGRect(x: 0, y: 0, width: 200, height: 50)
        controller.observePointer(buttonMask: 1, x: 300, y: 300)
        controller.observePointer(buttonMask: 1, x: 100, y: 20)
        controller.handle(reply(paths: ["/Users/x/a.txt"], handle: 1))
        controller.observePointer(buttonMask: 1, x: 100, y: 21)
        XCTAssertTrue(controller.remoteDragOverTarget)
        controller.observePointer(buttonMask: 0, x: 100, y: 21)

        // The Mac answers with its own handle; empty replies are skipped.
        controller.handle(reply(paths: [], handle: 1))
        XCTAssertTrue(controller.transfers.isEmpty)
        controller.handle(reply(paths: ["/Users/x/a.txt"], handle: 1))
        XCTAssertEqual(controller.transfers.map(\.direction), [.download])
        XCTAssertEqual(controller.transfers.first?.name, "a.txt")

        // Only the first reply after a request starts a download.
        controller.handle(reply(paths: ["/Users/x/a.txt"], handle: 1))
        XCTAssertEqual(controller.transfers.count, 1)
        controller.remove(controller.transfers[0].id)
    }

    // MARK: - Upload drag

    func testCancelledUploadDragLeavesNothingBehind() {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: true)
        XCTAssertTrue(controller.beginUploadDrag(names: ["a.txt"], x: 10, y: 10))
        XCTAssertEqual(controller.transfers.first?.state, .dragging)
        XCTAssertFalse(controller.beginUploadDrag(names: ["b.txt"], x: 10, y: 10), "One drag at a time")
        controller.cancelUploadDrag()
        XCTAssertTrue(controller.transfers.isEmpty)
    }

    func testUploadRequestForAnotherDragIsIgnored() {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)
        XCTAssertTrue(controller.beginUploadDrag(names: ["a.txt"], x: 10, y: 10))
        controller.dropUpload(itemProviders: [], x: 10, y: 10)
        controller.handle(P.UploadRequest(handle: 0, destinationPath: "/Users/x/Desktop"))
        XCTAssertNil(controller.transfers.first?.remoteFolder)
        controller.remove(controller.transfers[0].id)
    }

    // MARK: - Upload survival across a reconnect

    /// A dropped socket while files are copying must not fail the copy when
    /// the session intends to come back. Before this, `transportDidEnd` marked
    /// every active upload `.failed("The connection closed.")` the instant the
    /// socket died — the screen reconnected a moment later and the user was
    /// left with a dead transfer and a "Cancelled" duplicate beside it.
    func testUploadWaitsForReconnectInsteadOfFailing() throws {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)
        let file = try temporaryFile(named: "report.txt", bytes: 4096)
        controller.startUploadForTesting([file], destination: "/Users/x/Desktop")
        let transfer = try XCTUnwrap(controller.transfers.first)
        XCTAssertTrue(controller.hasActiveTransfers)

        session.simulateReconnectingForTesting()
        controller.transportDidEnd()

        let parked = try XCTUnwrap(controller.transfers.first)
        XCTAssertEqual(parked.id, transfer.id)
        XCTAssertTrue(parked.isActive, "An upload that can resume must stay active")
        XCTAssertEqual(parked.state, .preparing)
        XCTAssertFalse(controller.canUpload, "Capabilities are re-learned on the new session")
    }

    /// The replacement session's ServerInit re-announces file transfer, and
    /// that is what restarts the parked upload.
    func testParkedUploadResumesWhenCapabilitiesReturn() throws {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)
        let file = try temporaryFile(named: "report.txt", bytes: 4096)
        controller.startUploadForTesting([file], destination: "/Users/x/Desktop")
        session.simulateReconnectingForTesting()
        controller.transportDidEnd()
        XCTAssertTrue(controller.transfers.first?.isActive == true)

        controller.updateSupport(upload: true, download: false)

        // The session is still reconnecting, so there is still nowhere to send:
        // the job is picked up by `updateSupport` and put back to waiting.
        XCTAssertEqual(controller.transfers.first?.state, .preparing)
        XCTAssertTrue(controller.transfers.first?.isActive == true)
    }

    /// With no reconnect coming, an upload has nowhere to go and must say so
    /// rather than hang.
    func testUploadFailsWhenNoReconnectIsComing() throws {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)
        let file = try temporaryFile(named: "report.txt", bytes: 4096)
        controller.startUploadForTesting([file], destination: "/Users/x/Desktop")

        controller.transportDidEnd()

        XCTAssertEqual(controller.transfers.first?.state, .failed("The connection closed."))
    }

    /// A parked upload is still the user's to cancel, and cancelling it must
    /// not leave a job behind waiting for a session that never restarts it.
    func testCancellingAParkedUploadFinishesIt() throws {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)
        let file = try temporaryFile(named: "report.txt", bytes: 4096)
        controller.startUploadForTesting([file], destination: "/Users/x/Desktop")
        session.simulateReconnectingForTesting()
        controller.transportDidEnd()

        controller.cancel(controller.transfers[0].id)

        XCTAssertEqual(controller.transfers.first?.state, .cancelled)
        controller.updateSupport(upload: true, download: false)
        XCTAssertEqual(controller.transfers.first?.state, .cancelled)
    }

    /// A mid-write NWError 89 ("Send error: ... Operation canceled") or closed
    /// socket must be classified as a transport interruption so the upload can
    /// park for reconnect rather than failing before `transportDidEnd()` runs.
    func testSendIOErrorsAreClassifiedAsTransportInterruptions() {
        XCTAssertTrue(VNCFileTransferController.isTransportInterruption(
            VNCProtocolError.ioError("Send error: The operation couldn’t be completed. (Network.NWError error 89 - Operation canceled)")))
        XCTAssertTrue(VNCFileTransferController.isTransportInterruption(
            VNCProtocolError.connectionClosed))
        XCTAssertTrue(VNCFileTransferController.isTransportInterruption(
            VNCProtocolError.timeout))
        XCTAssertFalse(VNCFileTransferController.isTransportInterruption(
            VNCProtocolError.protocolViolation("Bad frame")))
        XCTAssertFalse(VNCFileTransferController.isTransportInterruption(
            CocoaError(.fileReadNoSuchFile)))
    }

    /// Reproduces the race where `tcp.close()` cancels an in-flight write with
    /// NWError 89 before `transportDidEnd()` reaches the main actor: the upload
    /// must park for reconnect instead of failing with `I/O error: Send error`.
    func testMidWriteNWError89ParksUploadUntilReconnect() async throws {
        let connection = FailingAfterWritesRFBConnection(
            failAfterWriteCount: 2,
            error: VNCProtocolError.ioError(
                "Send error: The operation couldn’t be completed. (Network.NWError error 89 - Operation canceled)"))
        let transport = TransportSession(
            host: "apple.test", port: 5900, password: "",
            preferredEncodings: [.raw], connection: connection)
        let session = VNCSession()
        session.setTransportForTesting(transport)
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)

        let fileA = try temporaryFile(named: "Кириллица один.png", bytes: 96 * 1024)
        let fileB = try temporaryFile(named: "Кириллица два.png", bytes: 96 * 1024)
        controller.upload([fileA, fileB], toRemoteFolder: "/Users/x/Desktop")

        // Wait until the worker hits the injected NWError 89 send failure.
        let hitFailure = await Self.waitUntil { await connection.didFail }
        XCTAssertTrue(hitFailure)
        // Let runUpload's catch block run on @MainActor BEFORE transportDidEnd.
        for _ in 0..<10 {
            if controller.transfers.first?.state == .preparing { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let transfer = try XCTUnwrap(controller.transfers.first)
        XCTAssertEqual(transfer.state, .preparing, "NWError 89 mid-write must park the upload, not fail it")
        XCTAssertTrue(transfer.isActive)

        // Now handleDisconnected() arrives on @MainActor with reconnect enabled.
        session.simulateReconnectingForTesting()
        session.setTransportForTesting(nil)
        controller.transportDidEnd()

        XCTAssertEqual(controller.transfers.first?.state, .preparing)
        XCTAssertTrue(controller.transfers.first?.isActive == true)
    }

    private static func waitUntil(seconds: Double = 3, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    // MARK: - Download writer

    func testWriterRecreatesTreePermissionsAndLinks() async throws {
        let folder = try temporaryFolder()
        let events = WriterEvents()
        let writer = DownloadWriter(folder: folder) { events.append($0) }
        writer.addSession(1)
        feed(writer, [
            .item(session: 1, .init(kind: .folder, name: "top", level: 0)),
            .item(session: 1, .init(kind: .file, name: "run.sh", level: 1, dataSize: 3, mode: 0o100755)),
            .fileData(session: 1, Data("ok\n".utf8)),
            .item(session: 1, .init(kind: .symbolicLink, name: "link", level: 1, symbolicLinkTarget: "run.sh")),
            .item(session: 1, .init(kind: .file, name: "empty", level: 1)),
            .end(session: 1, status: 0),
        ])
        let finished = try await events.finished()
        XCTAssertNil(finished.error)
        let top = try XCTUnwrap(finished.url)
        XCTAssertEqual(try String(contentsOf: top.appendingPathComponent("run.sh"), encoding: .utf8), "ok\n")
        let mode = try FileManager.default.attributesOfItem(
            atPath: top.appendingPathComponent("run.sh").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o755)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: top.appendingPathComponent("link").path),
            "run.sh")
        XCTAssertTrue(FileManager.default.fileExists(atPath: top.appendingPathComponent("empty").path))
    }

    /// An escaping link (absolute or relative `..` outside the download tree)
    /// must be skipped rather than created, and a subsequent file of the same
    /// name must never write outside the download folder.
    func testWriterNeverWritesThroughALink() async throws {
        let folder = try temporaryFolder()
        let outside = try temporaryFolder().appendingPathComponent("escaped")
        let events = WriterEvents()
        let writer = DownloadWriter(folder: folder) { events.append($0) }
        writer.addSession(1)
        feed(writer, [
            .item(session: 1, .init(kind: .folder, name: "top", level: 0)),
            .item(session: 1, .init(kind: .symbolicLink, name: "x", level: 1, symbolicLinkTarget: outside.path)),
            .item(session: 1, .init(kind: .symbolicLink, name: "escape", level: 1, symbolicLinkTarget: "../../etc/passwd")),
            .item(session: 1, .init(kind: .file, name: "x", level: 1, dataSize: 4)),
            .fileData(session: 1, Data("evil".utf8)),
            .end(session: 1, status: 0),
        ])
        let finished = try await events.finished()
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
        let top = try XCTUnwrap(finished.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: top.appendingPathComponent("escape").path))
        XCTAssertEqual(try String(contentsOf: top.appendingPathComponent("x"), encoding: .utf8), "evil")
        XCTAssertNotNil(finished.error)
    }

    func testWriterReportsMacErrors() async throws {
        let events = WriterEvents()
        let writer = DownloadWriter(folder: try temporaryFolder()) { events.append($0) }
        writer.addSession(1)
        feed(writer, [.end(session: 1, status: 0xffff_ffd5)])
        let finished = try await events.finished()
        XCTAssertNil(finished.url)
        XCTAssertNotNil(finished.error)
    }

    // MARK: - Helpers

    private func reply(paths: [String], handle: UInt32 = 1) -> P.DragOutReply {
        P.DragOutReply(handle: handle, paths: paths, dragImagePNG: nil)
    }

    private func feed(_ writer: DownloadWriter, _ messages: [P.ServerMessage]) {
        for message in messages { writer.handle(message) {} }
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rootshell-transfer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func temporaryFile(named name: String, bytes: Int) throws -> URL {
        let url = try temporaryFolder().appendingPathComponent(name)
        try Data(repeating: 0x5a, count: bytes).write(to: url)
        return url
    }
}

@MainActor
private final class WriterEvents {
    private var events: [DownloadWriter.Event] = []

    func append(_ event: DownloadWriter.Event) { events.append(event) }

    func finished() async throws -> (url: URL?, error: String?) {
        for _ in 0..<200 {
            for event in events {
                if case .finished(_, let url, let error) = event { return (url, error) }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        struct Timeout: Error {}
        XCTFail("Writer never finished")
        throw Timeout()
    }
}

private actor FailingAfterWritesRFBConnection: RFBConnection {
    private let failAfterWriteCount: Int
    private let error: VNCProtocolError
    private var writes = 0
    private(set) var didFail = false

    init(failAfterWriteCount: Int, error: VNCProtocolError) {
        self.failAfterWriteCount = failAfterWriteCount
        self.error = error
    }

    func connect() async throws {}
    func read(exactly _: Int) async throws -> Data { throw VNCProtocolError.connectionClosed }
    func read(upTo _: Int) async throws -> Data { throw VNCProtocolError.connectionClosed }
    func send(_: Data) async throws {
        writes += 1
        if writes > failAfterWriteCount {
            didFail = true
            throw error
        }
    }
    func close() {}
    func setDisconnectHandler(_: (@Sendable (VNCProtocolError) -> Void)?) {}
}
