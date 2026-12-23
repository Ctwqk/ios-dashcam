import AVFoundation
import DashCamCore
import UIKit
import XCTest

@MainActor
final class InterruptionTests: XCTestCase {
    private let center = NotificationCenter()
    private let session = AVCaptureSession()

    func testForegroundWaitsForCaptureInterruptionToEnd() async {
        var active = false
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.01, applicationIsActive: { active }
        )
        service.startObserving()
        service.setRecordingActive(true)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        interrupt(session, center: center)
        await flushNotifications()

        active = true
        let premature = expectation(description: "must not resume during camera interruption")
        premature.isInverted = true
        service.onShouldRestart = { premature.fulfill() }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [premature], timeout: 0.1)
        XCTAssertNotNil(service.interruptionReason)

        let resumed = expectation(description: "all interruptions ended")
        service.onShouldRestart = { resumed.fulfill() }
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await fulfillment(of: [resumed], timeout: 1)
        XCTAssertNil(service.interruptionReason)
    }

    func testCaptureRecoveryWaitsForForeground() async {
        var active = false
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.01, applicationIsActive: { active }
        )
        service.startObserving()
        service.setRecordingActive(true)
        interrupt(session, center: center)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await flushNotifications()
        XCTAssertNotNil(service.interruptionReason)
        XCTAssertFalse(service.isRecovering)

        active = true
        let resumed = expectation(description: "resume when foregrounded")
        service.onShouldRestart = { resumed.fulfill() }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [resumed], timeout: 1)
    }

    func testNewInterruptionCancelsScheduledRestart() async {
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.05, applicationIsActive: { true }
        )
        service.startObserving()
        service.setRecordingActive(true)
        interrupt(session, center: center)
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await flushNotifications()
        XCTAssertTrue(service.isRecovering)
        let premature = expectation(description: "stale restart cancelled")
        premature.isInverted = true
        service.onShouldRestart = { premature.fulfill() }
        interrupt(session, center: center)
        await fulfillment(of: [premature], timeout: 0.15)
        XCTAssertFalse(service.isRecovering)
    }

    func testManualStopCancelsScheduledRestart() async {
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.05, applicationIsActive: { true }
        )
        service.startObserving()
        service.setRecordingActive(true)
        interrupt(session, center: center)
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await flushNotifications()
        let restarted = expectation(description: "manual stop wins")
        restarted.isInverted = true
        service.onShouldRestart = { restarted.fulfill() }
        service.stopObserving()
        await fulfillment(of: [restarted], timeout: 0.15)
        XCTAssertFalse(service.isRecovering)
    }

    func testObserversDoNotStackAndIgnoreOtherSessions() async {
        let service = AutoRestartService(session: session, notificationCenter: center)
        var stops = 0
        service.onShouldStop = { stops += 1 }
        service.startObserving()
        service.startObserving()
        interrupt(AVCaptureSession(), center: center)
        await flushNotifications()
        XCTAssertEqual(stops, 0)
        interrupt(session, center: center)
        await flushNotifications()
        XCTAssertEqual(stops, 1)
        service.stopObserving()
    }

    func testRuntimeErrorStopsRecordingBeforeRetry() async {
        let service = AutoRestartService(session: session, notificationCenter: center)
        let stopped = expectation(description: "runtime error pauses writer")
        service.onShouldStop = { stopped.fulfill() }
        service.startObserving()
        service.setRecordingActive(true)
        postRuntimeError(session, center: center)
        await fulfillment(of: [stopped], timeout: 1)
        service.stopObserving()
    }

    func testRepeatedRuntimeErrorsWaitLongerUntilTheCameraWasStable() async {
        let clock = ManualClock()
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.5,
            runtimeBackoff: RetryBackoff(base: 0.1, cap: 0.4),
            now: { clock.now }, schedule: { clock.pending.append(($0, $1)) }, applicationIsActive: { true }
        )
        var restarts = 0
        service.onShouldRestart = { restarts += 1 }
        service.startObserving()
        service.setRecordingActive(true)

        // Seconds since the previous error, and the delay before the restart after this one.
        let errors: [(pause: TimeInterval, delay: TimeInterval)] = [
            (0, 0.1), (1, 0.2), (1, 0.4), (1, 0.4),
            (60, 0.4), // the retry came 0.4 s after the error, so the camera ran for less than a minute
            (61, 0.1), (1, 0.2)
        ]
        for (index, error) in errors.enumerated() {
            clock.now += error.pause
            postRuntimeError(session, center: center)
            await flushNotifications()
            XCTAssertEqual(clock.pending.map(\.delay), [error.delay], "error \(index)")
            XCTAssertNotNil(service.interruptionReason)

            clock.runPending()
            XCTAssertEqual(clock.pending.map(\.delay), [0.5], "the usual delay once nothing interrupts any more")
            XCTAssertEqual(restarts, index)
            clock.runPending()
            XCTAssertEqual(restarts, index + 1)
        }
        service.stopObserving()
    }

    func testANewRuntimeErrorReplacesTheScheduledRetry() async {
        let clock = ManualClock()
        let service = AutoRestartService(
            session: session, notificationCenter: center, runtimeBackoff: RetryBackoff(base: 0.1, cap: 0.4),
            now: { clock.now }, schedule: { clock.pending.append(($0, $1)) }, applicationIsActive: { true }
        )
        service.startObserving()
        service.setRecordingActive(true)
        postRuntimeError(session, center: center)
        postRuntimeError(session, center: center)
        await flushNotifications()
        XCTAssertEqual(clock.pending.map(\.delay), [0.1, 0.2])

        clock.pending.removeFirst().work()
        XCTAssertNotNil(service.interruptionReason, "the first retry is void")
        clock.pending.removeFirst().work()
        XCTAssertNil(service.interruptionReason)
        service.stopObserving()
    }

    /// Time passes only when a test says so.
    private final class ManualClock {
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var pending: [(delay: TimeInterval, work: () -> Void)] = []

        /// Runs what was scheduled so far, but not what that schedules.
        func runPending() {
            let due = pending
            pending = []
            due.forEach { $0.work() }
        }
    }

    private func postRuntimeError(_ session: AVCaptureSession, center: NotificationCenter) {
        let error = NSError(domain: AVFoundationErrorDomain, code: AVError.mediaServicesWereReset.rawValue)
        center.post(name: .AVCaptureSessionRuntimeError, object: session, userInfo: [AVCaptureSessionErrorKey: error])
    }

    private func interrupt(_ session: AVCaptureSession, center: NotificationCenter) {
        center.post(name: .AVCaptureSessionWasInterrupted, object: session, userInfo: [
            AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue
        ])
    }

    private func flushNotifications() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

// MARK: - Interrupted cleanup

/// What is left of a clip can be neither cleared away nor looked at for a while. The files here are not real videos.
final class InterruptedCleanupTests: XCTestCase {
    private final class Disk: @unchecked Sendable {
        let start = Date(timeIntervalSince1970: 1_773_930_235)
        /// What time it is, in seconds after `start`.
        var time: TimeInterval = 0
        /// How long it takes to list the protected directory the next time.
        var delay: TimeInterval = 0
        var isFull = false
        var isManifestUnreadable = false
        var undeletable: Set<String> = []
        /// The clips whose directory was to be removed, or whose manifest was to be moved out of it for that: one per attempt.
        var removals: [String] = []
        /// Called when a directory could not be removed.
        var onFailedRemoval: () throws -> Void = {}
    }

    @MainActor
    private func launch(
        _ directories: FootageDirectories, _ disk: Disk, isRecovering: Bool = true,
        save: @escaping (String) throws -> Void = { _ in }
    ) -> FileProtectionManager {
        let protected = directories.protected.lastPathComponent
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            fileSystem: ClipFileSystem(
                contents: { url in
                    if url.lastPathComponent == protected { (disk.time, disk.delay) = (disk.time + disk.delay, 0) }
                    return try ClipFileSystem.live.contents(url)
                },
                move: { file, destination in
                    let directory = file.deletingLastPathComponent().lastPathComponent
                    if file.lastPathComponent == "clip.json" { disk.removals.append(directory) }
                    try ClipFileSystem.live.move(file, destination)
                },
                write: { data, file in
                    if disk.isFull { throw CocoaError(.fileWriteOutOfSpace) }
                    try ClipFileSystem.live.write(data, file)
                },
                read: { file in
                    if disk.isManifestUnreadable { throw CocoaError(.fileReadNoPermission) }
                    return try ClipFileSystem.live.read(file)
                },
                remove: { file in
                    if disk.undeletable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
                    try ClipFileSystem.live.remove(file)
                },
                removeDirectory: { directory in
                    disk.removals.append(directory.lastPathComponent)
                    do { try ClipFileSystem.live.removeDirectory(directory) } catch {
                        try disk.onFailedRemoval()
                        throw error
                    }
                }
            ),
            now: { disk.start + disk.time }, inspect: { _ in true },
            saveToPhotos: { file, _, _ in try save(file.lastPathComponent) }
        )
        if isRecovering { protection.recoverSegments(from: directories.segments) }
        return protection
    }

    /// Without the permission to change it, nothing in the protected directory can be removed or moved.
    private func setProtected(_ isLocked: Bool, _ directories: FootageDirectories) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: directories.protected.path
        )
    }

    @MainActor
    private func assertIsRecovered(
        _ protection: FileProtectionManager, _ names: [String], _ directories: FootageDirectories, line: UInt = #line
    ) throws {
        XCTAssertEqual(protection.status, FootageStatus(recoveredSegments: names.count), line: line)
        XCTAssertTrue(protection.isIdle, line: line)
        XCTAssertEqual(try protectedNames(directories), names, line: line)
        XCTAssertEqual(videoFiles(in: directories.segments), [], line: line)
    }

    /// The only segment of a clip was empty. When the clip is closed, its manifest cannot be read, and the disk is full. Or the
    /// writer says so only then (`isLate`), after the clip was closed: the manifest still says that the segment is awaited,
    /// can be deleted or not, and can be read again a while before there is space.
    @MainActor
    func testTheManifestOfAnEmptyClipSurvivesWhileItCannotBeReplaced() async throws {
        let rounds = [(false, true, true), (false, false, true), (true, true, true), (true, true, false)]
        for (isLate, isHidden, isDeletable) in rounds {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let disk = Disk()
            let protection = launch(directories, disk, isRecovering: false)
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            let segment = Segment()
            loop.handle(.started(segment))
            loop.beginClip(.manual, location: nil, in: protection)
            let clip = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directories.protected.path).first)
            let directory = directories.protected.appendingPathComponent(clip)
            if isHidden { try Data().write(to: directory.appendingPathComponent(".hidden")) }
            if !isHidden { try setProtected(true, directories) }
            if isLate { loop.endClip(.manual) } else { loop.handle(.empty(segment)) }
            let manifest = directory.appendingPathComponent("clip.json")
            let recorded = try Data(contentsOf: manifest)

            (disk.isManifestUnreadable, disk.isFull) = (true, true)
            if !isDeletable { disk.undeletable = ["clip.json"] }
            if isLate { loop.handle(.empty(segment)) } else { loop.endClip(.manual) }
            XCTAssertEqual(try? Data(contentsOf: manifest), recorded)

            // Nothing else tells what the clip was. It stays until a new one is written, and that is tried until it works.
            for time in [30.0, 90] where isLate {
                (disk.isManifestUnreadable, disk.time) = (false, time)
                protection.exportPending()
                XCTAssertEqual(try? Data(contentsOf: manifest), recorded)
                XCTAssertFalse(protection.isIdle)
            }
            (disk.isManifestUnreadable, disk.isFull, disk.time) = (false, false, 210)
            try setProtected(false, directories)
            protection.exportPending()
            XCTAssertEqual(protection.status, FootageStatus(), "nothing is left of the clip")
            XCTAssertTrue(protection.isIdle)
            try Data([1]).write(to: directories.segments.appendingPathComponent("other.mov"))
            try assertIsRecovered(launch(directories, disk), ["other.mov"], directories)
        }
    }

    /// The app was killed while the manifest of a saved clip was next to its directory. It cannot be moved back at launch.
    @MainActor
    func testAManifestNextToItsDirectoryIsPutBackWithoutARelaunch() async throws {
        for (isHidden, isRequested) in [(true, true), (true, false), (false, true), (false, false)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let disk = Disk()
            let files = ["a.mov", "b.mov"].map(directories.segments.appendingPathComponent)
            for file in files { try Data([1]).write(to: file) }
            let metadata = ClipMetadata(trigger: .collision, startDate: disk.start, segmentCount: 1, duration: 1)
            var id = ""
            var protection = launch(directories, disk, isRecovering: false) { _ in
                try Data().write(to: directories.protected.appendingPathComponent(id).appendingPathComponent(".hidden"))
            }
            id = try XCTUnwrap(protection.protect([.file(files[0])], metadata: metadata, location: nil, isOpen: false))
            protection.exportPending()
            await waitUntil { protection.savedCount == 1 && !protection.status.isExporting }

            let clip = directories.protected.appendingPathComponent(id)
            let manifest = clip.appendingPathComponent("clip.json")
            let saved = try Data(contentsOf: manifest)
            try FileManager.default.moveItem(at: manifest, to: directories.protected.appendingPathComponent(".\(id).clip.json"))
            if !isHidden { try FileManager.default.removeItem(at: clip.appendingPathComponent(".hidden")) }
            try setProtected(true, directories)
            disk.isFull = true
            protection = launch(directories, disk)
            protection.exportPending()
            XCTAssertEqual(videoFiles(in: directories.segments), ["b.mov"])

            try setProtected(false, directories)
            disk.isFull = false
            disk.time += isRequested ? 1 : 30
            if isRequested { protection.retryExports() } else { protection.exportPending() }
            try assertIsRecovered(protection, ["b.mov"], directories)
            XCTAssertEqual(try? Data(contentsOf: manifest), saved)
        }
    }

    private struct Clip {
        /// Where its manifest was, and what it said.
        let manifest: URL, content: Data
        /// To be saved, deleted, still in the loop's directory.
        let names: [String]
        var directory: URL { manifest.deletingLastPathComponent() }
    }

    @MainActor
    private func makeClip(in directories: FootageDirectories) throws -> Clip {
        let names = ["a.mov", "b.mov", "c.mov"]
        let files = names.map(directories.segments.appendingPathComponent)
        for file in files { try Data([1]).write(to: file) }
        let (manifest, content) = try makeClip(of: files, lastIs: "pending", directories)
        try FileManager.default.removeItem(at: manifest)
        try SegmentTombstones(loopDirectory: directories.segments).add([names[1]])
        return Clip(manifest: manifest, content: content, names: names)
    }

    /// A saved clip is due just when the deleted segment in it can be deleted. Its directory cannot be removed at first, but
    /// could be a moment later, when the clip is to be written down.
    @MainActor
    func testADirectoryIsNotTriedTwiceAtTheSameTime() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let clip = try makeClip(in: directories)
        let disk = Disk()
        disk.undeletable = [clip.names[1]]
        let protection = launch(directories, disk) { _ in disk.isFull = true }
        protection.saveIncomplete()
        await waitUntil { protection.savedCount == 1 && !protection.status.isExporting }

        disk.undeletable = []
        try setProtected(true, directories)
        disk.onFailedRemoval = { try self.setProtected(false, directories) }
        disk.removals = []
        disk.time = 29
        protection.exportPending()
        XCTAssertEqual(videoFiles(in: clip.directory), [clip.names[1]])
        disk.time = 30
        protection.exportPending()
        XCTAssertEqual(videoFiles(in: directories.protected), [])
        XCTAssertEqual(protection.status, FootageStatus(), "it is saved, and the other segment may be its")
        XCTAssertFalse(protection.isIdle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.directory.path))
        XCTAssertEqual(disk.removals, [clip.directory.lastPathComponent])

        disk.onFailedRemoval = {}
        try setProtected(false, directories)
        disk.isFull = false
        try clip.content.write(to: clip.manifest)
        disk.time = 31
        protection.exportPending()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1))
        XCTAssertEqual(try protectedNames(directories), [clip.names[2]])
    }

    /// The disk has space again, but the directory still cannot be removed. The timer, or one tap on Retry, is enough to write
    /// down what was saved.
    @MainActor
    func testASavedClipIsWrittenDownAtTheFirstAttemptWithSpace() async throws {
        for isRequested in [true, false] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let clip = try makeClip(in: directories)
            let disk = Disk()
            disk.undeletable = [clip.names[1]]
            let protection = launch(directories, disk) { _ in disk.isFull = true }
            protection.saveIncomplete()
            await waitUntil { protection.savedCount == 1 && !protection.status.isExporting }

            (disk.undeletable, disk.isFull, disk.removals) = ([], false, [])
            try setProtected(true, directories)
            defer { try? setProtected(false, directories) }
            disk.time = 29.9
            protection.exportPending()
            XCTAssertFalse(FileManager.default.fileExists(atPath: clip.manifest.path))
            XCTAssertEqual(disk.removals, [])
            if isRequested {
                protection.retryExports()
            } else {
                disk.time = 30
                await waitUntil { protection.status.recoveredSegments == 1 }
            }
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: clip.manifest)) as? [String: Any]
            XCTAssertEqual(manifest?["saved"] as? [String], [clip.names[0]])
            XCTAssertEqual(videoFiles(in: clip.directory), [])
            XCTAssertLessThanOrEqual(disk.removals.filter { $0 == clip.directory.lastPathComponent }.count, 1)
            XCTAssertEqual([protection.status.recoveredSegments, protection.status.incompleteClips], [1, 0])

            // The other segment is a clip of its own now, with its own delay.
            try setProtected(false, directories)
            disk.time = 120
            protection.exportPending()
            try assertIsRecovered(protection, [clip.names[2]], directories)
        }
    }

    /// It takes two seconds to look through the disk before a directory cannot be removed: an empty one when the app is
    /// launched, or one with nothing but a deleted segment in it right after that.
    @MainActor
    func testTheDelayBeginsWhenTheDirectoryCannotBeRemoved() async throws {
        for isEmpty in [true, false] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let clip = try makeClip(in: directories)
            for name in clip.names.prefix(isEmpty ? 2 : 1) {
                try FileManager.default.removeItem(at: clip.directory.appendingPathComponent(name))
            }
            let disk = Disk()
            try setProtected(true, directories)
            if isEmpty { disk.delay = 2 }
            let protection = launch(directories, disk, isRecovering: false)
            if !isEmpty { disk.delay = 2 }
            protection.recoverSegments(from: directories.segments)
            XCTAssertEqual(disk.time, 2)
            try setProtected(false, directories)
            for time in [30, 31.5] {
                disk.time = time
                protection.exportPending()
                XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
                XCTAssertEqual(videoFiles(in: directories.segments), [clip.names[2]])
            }
            disk.time = 32
            protection.exportPending()
            XCTAssertFalse(FileManager.default.fileExists(atPath: clip.directory.path))
            try assertIsRecovered(protection, [clip.names[2]], directories)
        }
    }
}
