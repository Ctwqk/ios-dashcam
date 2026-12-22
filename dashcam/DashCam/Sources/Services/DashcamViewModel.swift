import SwiftUI
import UIKit
import Combine
import CoreLocation
import DashCamCore

@MainActor
final class DashcamViewModel: ObservableObject {
    // MARK: - Published State

    @Published var recordingState: RecordingState = .idle
    @Published var config: DashcamConfig
    @Published var currentSpeed: Double = 0 // km/h
    @Published var isLocationDenied = false
    @Published var currentGForce: Double = 0
    @Published var segmentCount: Int = 0
    @Published var bufferDuration: TimeInterval = 0
    @Published var availableStorageGB: Double = 0
    @Published var isStorageLow = false
    @Published var interruptionReason: String?
    @Published var cameraError: CameraError?
    @Published var collisionDetected = false
    @Published var protectedCount: Int = 0
    @Published var elapsedTime: TimeInterval = 0
    @Published var showSaveDialog = false
    @Published var saveStatusMessage: String?
    /// Footage that is not in Photos yet. Unlike `saveStatusMessage` it stays visible until that changes.
    @Published var footage = FootageStatus()

    // MARK: - Dependencies

    let cameraManager: CameraManager
    private let segmentRecorder: SegmentRecorder
    private let loopBuffer: LoopBufferManager
    private let collisionDetector: CollisionDetector
    private let fileProtection: FileProtectionManager
    private let storageManager: StorageManager
    private let autoRestart: AutoRestartService
    private let locationManager: SpeedTracker

    private var cancellables = Set<AnyCancellable>()
    private var recordingTimer: Timer?
    private var recordingStartTime: Date?
    private var delegateBridge: SegmentDelegateBridge?
    private var previousBrightness: CGFloat?
    private var isStarting = false
    private var isStopping = false
    private var statusGeneration = 0

    // Collision handling
    private var isHandlingCollision = false
    /// The clip the current collision is saved to; kept from being exported until the impact segment is in it.
    private var collisionClip: ProtectedClip?
    private var collisionGeneration = 0
    /// Give up waiting for the post-impact segment after this long, so one stuck
    /// collision cannot disable collision handling for the rest of the drive.
    private static let collisionSegmentTimeout: TimeInterval = 120

    /// Sensors keep running during a short pause (a phone call), but must not drain the battery all night.
    private static let pausedSensorTimeout: TimeInterval = 10 * 60
    private var pauseGeneration = 0

    // MARK: - Init

    init(config: DashcamConfig = DashcamConfig.load()) {
        self.config = config
        self.cameraManager = CameraManager()
        self.segmentRecorder = SegmentRecorder(cameraManager: cameraManager, config: config)
        self.loopBuffer = LoopBufferManager(config: config)
        self.collisionDetector = CollisionDetector(config: config)
        self.fileProtection = FileProtectionManager()
        self.storageManager = StorageManager()
        self.autoRestart = AutoRestartService(session: cameraManager.captureSession)
        self.locationManager = SpeedTracker()

        setupBindings()
        setupCallbacks()

        // Before anything is recorded: whatever is in the loop's directory now is from an earlier session.
        fileProtection.recoverSegments(from: LoopBufferManager.segmentsDirectory)
        fileProtection.exportPending()

        cameraManager.refreshAvailability()
        storageManager.updateStorageInfo() // show real free space before the first recording
    }

    // MARK: - Public Actions

    func startRecording() {
        guard recordingState != .recording, !isStarting, !isStopping,
              UIApplication.shared.applicationState == .active,
              autoRestart.interruptionReason == nil else { return }
        isStarting = true

        cameraManager.configureAndStart(with: config) { [weak self] isRunning in
            guard let self else { return }
            self.isStarting = false

            guard isRunning else {
                let message = self.cameraManager.error?.message
                    ?? NSLocalizedString("camera.error.unavailable", comment: "")
                self.recordingState = .error(message)
                return
            }

            // Permission prompts/session setup can finish after the app was backgrounded.
            guard UIApplication.shared.applicationState == .active else {
                self.recordingState = .paused
                self.autoRestart.startObserving()
                self.autoRestart.setRecordingActive(true)
                self.stopSensorsIfPauseLasts()
                return
            }

            self.segmentRecorder.startRecording()
            self.collisionDetector.startMonitoring()
            self.storageManager.startMonitoring()
            self.autoRestart.startObserving()
            self.autoRestart.setRecordingActive(true)
            self.locationManager.startTracking()

            self.recordingState = .recording
            if self.recordingStartTime == nil {
                self.recordingStartTime = Date()
            }
            self.startElapsedTimer()
            self.dimScreen()
        }
    }

    func toggleRecording() {
        guard !isStopping else { return }
        if segmentRecorder.isRecording || recordingState == .paused {
            showSaveDialog = true
        } else {
            startRecording()
        }
    }

    /// Manual save: stop recording and move the whole buffer into protected storage, which cannot be lost any more;
    /// then merge it into one video and save that to Photos.
    func saveAndStopRecording() {
        stopSession { [weak self] in
            guard let self else { return }
            self.loopBuffer.protectSegments(
                trigger: .manual, location: self.locationManager.lastLocation, in: self.fileProtection
            )
            if !self.loopBuffer.segments.isEmpty {
                self.showStatus(NSLocalizedString("status.saveFailed", comment: ""))
            } else if self.fileProtection.status.waitingClips > 0 {
                self.showStatus(NSLocalizedString("status.merging", comment: ""))
            } else {
                self.showStatus(NSLocalizedString("status.noSegments", comment: ""))
            }
            self.fileProtection.retryExports()
        }
    }

    /// Discard all buffered segments and stop recording. Footage of a collision is protected and stays.
    func discardAndStopRecording() {
        // Runs after the last segment was delivered; otherwise that one would land in the buffer after the discard.
        stopSession { [weak self] in
            self?.loopBuffer.discardAllSegments()
        }
    }

    /// Tries again to save clips that are not in Photos yet.
    func retryExports() {
        fileProtection.retryExports()
    }

    func discardFailedFootage() {
        fileProtection.discardFailed()
    }

    func saveRecoveredFootage() {
        fileProtection.saveRecovered()
    }

    func discardRecoveredFootage() {
        fileProtection.discardRecovered()
    }

    func discardUnreadableFootage() {
        fileProtection.discardUnreadable()
    }

    /// Apply updated config (from settings). The loop length and collision sensitivity take
    /// effect immediately; resolution and codec are fixed.
    func applyConfig(_ newConfig: DashcamConfig) {
        config = newConfig
        config.save()
        loopBuffer.updateMaxSegments(newConfig.maxSegments)
        collisionDetector.updateThreshold(newConfig.collisionThreshold)
    }

    /// Re-checks camera availability and permission (for example after returning from Settings).
    func refreshCameraAvailability() {
        cameraManager.refreshAvailability()
    }

    // MARK: - Private

    /// Stops everything; `completion` runs once the last segment is in the buffer.
    private func stopSession(completion: @escaping () -> Void) {
        guard !isStopping else { return }
        isStopping = true
        tearDownSession()
        segmentRecorder.stopRecording { [weak self] in
            guard let self else { return }
            self.isStopping = false
            self.finishOpenCollision()
            completion()
        }
    }

    private func tearDownSession() {
        collisionDetector.stopMonitoring()
        storageManager.stopMonitoring()
        autoRestart.setRecordingActive(false)
        autoRestart.stopObserving()
        locationManager.stopTracking()

        recordingState = .idle
        stopElapsedTimer()
        restoreBrightness()
    }

    /// Called when the camera is interrupted or the app goes to the background:
    /// finish the current segment (with a background task so it can complete) and wait.
    private func pauseForInterruption() {
        guard segmentRecorder.isRecording else { return }
        recordingState = .paused

        let application = UIApplication.shared
        let task = BackgroundTask(application: application, name: "dashcam.finalize-segment")
        segmentRecorder.stopRecording { [weak self] in
            self?.finishOpenCollision()
            task.end()
        }
        stopSensorsIfPauseLasts()
    }

    /// `startRecording()` starts them again.
    private func stopSensorsIfPauseLasts() {
        pauseGeneration += 1
        let generation = pauseGeneration
        // Wall clock: the time the device sleeps counts too.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + Self.pausedSensorTimeout) { [weak self] in
            guard let self, self.pauseGeneration == generation, self.recordingState == .paused else { return }
            self.collisionDetector.stopMonitoring()
            self.storageManager.stopMonitoring()
            self.locationManager.stopTracking()
        }
    }

    private func setupBindings() {
        collisionDetector.$currentGForce
            .receive(on: DispatchQueue.main)
            .assign(to: &$currentGForce)

        loopBuffer.$segments
            .map(\.count)
            .receive(on: DispatchQueue.main)
            .assign(to: &$segmentCount)

        loopBuffer.$totalBufferDuration
            .receive(on: DispatchQueue.main)
            .assign(to: &$bufferDuration)

        storageManager.$availableStorageGB
            .receive(on: DispatchQueue.main)
            .assign(to: &$availableStorageGB)

        storageManager.$isStorageLow
            .receive(on: DispatchQueue.main)
            .assign(to: &$isStorageLow)

        autoRestart.$interruptionReason
            .receive(on: DispatchQueue.main)
            .assign(to: &$interruptionReason)

        fileProtection.$savedCount
            .receive(on: DispatchQueue.main)
            .assign(to: &$protectedCount)

        fileProtection.$status
            .receive(on: DispatchQueue.main)
            .assign(to: &$footage)

        locationManager.$currentSpeed
            .receive(on: DispatchQueue.main)
            .assign(to: &$currentSpeed)

        locationManager.$isLocationDenied
            .receive(on: DispatchQueue.main)
            .assign(to: &$isLocationDenied)

        cameraManager.$error
            .receive(on: DispatchQueue.main)
            .assign(to: &$cameraError)
    }

    private func setupCallbacks() {
        let bridge = SegmentDelegateBridge { [weak self] segment in
            guard let self else { return }
            self.loopBuffer.addSegment(segment)
            // A finished segment proves the writer works again after an earlier failure.
            if case .error = self.recordingState, self.segmentRecorder.isRecording {
                self.recordingState = .recording
            }
        } onError: { [weak self] error in
            guard let self, self.segmentRecorder.isRecording else { return }
            self.recordingState = .error(error.localizedDescription)
        }
        self.delegateBridge = bridge
        segmentRecorder.delegate = bridge

        collisionDetector.onCollisionDetected = { [weak self] in
            self?.handleCollision()
        }

        fileProtection.onExportFinished = { [weak self] clip, savedSegments in
            // A failure is part of `footage`, which does not disappear by itself.
            guard let self, savedSegments > 0 else { return }
            let format = clip.trigger == .collision
                ? NSLocalizedString("status.collisionSavedCount %lld", comment: "")
                : NSLocalizedString("status.savedCount %lld", comment: "")
            self.showStatus(String(format: format, savedSegments))
        }

        storageManager.onSample = { [weak self] sample in
            self?.loopBuffer.enforceQuota(freeBytes: sample.freeBytes, bufferBytes: sample.bufferBytes)
        }

        autoRestart.onShouldRestart = { [weak self] in
            Task { @MainActor in
                guard self?.recordingState == .paused else { return }
                self?.startRecording()
            }
        }

        autoRestart.onShouldStop = { [weak self] in
            Task { @MainActor in
                self?.pauseForInterruption()
            }
        }
    }

    /// Everything recorded so far is protected right at the impact; the segment with the impact follows once finished.
    private func handleCollision() {
        guard segmentRecorder.isRecording, !isHandlingCollision else { return }
        isHandlingCollision = true
        collisionDetected = true
        collisionGeneration += 1
        let generation = collisionGeneration
        protectCollisionFootage()

        // Delay 0.5s so the video includes a brief moment after impact
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isHandlingCollision, self.collisionGeneration == generation else { return }

            self.segmentRecorder.finishCurrentSegmentAndContinue { [weak self] in
                // Also after the timeout below: the segment is then protected as a clip of its own.
                guard let self, self.collisionGeneration == generation else { return }
                self.finishCollision()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.collisionSegmentTimeout) { [weak self] in
            guard let self, self.isHandlingCollision, self.collisionGeneration == generation else { return }
            Log.recording.error("timed out waiting for the post-collision segment")
            self.finishCollision()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.collisionDetected = false
        }
    }

    /// Moves all finished segments into the clip of the current collision.
    private func protectCollisionFootage() {
        guard let clip = loopBuffer.protectSegments(
            trigger: .collision, location: locationManager.lastLocation, addingTo: collisionClip, in: fileProtection
        ) else { return }
        fileProtection.hold(clip)
        collisionClip = clip
    }

    /// Adds the impact segment to the clip and starts saving it. From here on the next collision can be handled.
    private func finishCollision() {
        protectCollisionFootage()
        if let clip = collisionClip {
            fileProtection.release(clip)
            showStatus(NSLocalizedString("status.collisionSaving", comment: ""))
        } else if loopBuffer.segments.isEmpty {
            showStatus(NSLocalizedString("status.collisionNoSegments", comment: ""))
        } else {
            showStatus(NSLocalizedString("status.collisionSaveFailed", comment: ""))
        }
        collisionClip = nil
        isHandlingCollision = false
        fileProtection.exportPending()
    }

    /// Recording stopped, so the segment with the impact is finished already.
    private func finishOpenCollision() {
        guard isHandlingCollision else { return }
        finishCollision()
        collisionGeneration += 1
    }

    /// Shows a message for a few seconds.
    private func showStatus(_ message: String) {
        saveStatusMessage = message
        statusGeneration += 1
        let generation = statusGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.statusGeneration == generation else { return }
            self.saveStatusMessage = nil
        }
    }

    private func startElapsedTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.recordingStartTime else { return }
                self.elapsedTime = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopElapsedTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        elapsedTime = 0
        recordingStartTime = nil
    }

    private func dimScreen() {
        // Remember the user's brightness only once; resuming after a pause must not
        // overwrite it with the already-dimmed value.
        if previousBrightness == nil {
            previousBrightness = UIScreen.main.brightness
        }
        UIScreen.main.brightness = 0.1
    }

    private func restoreBrightness() {
        if let previous = previousBrightness {
            UIScreen.main.brightness = previous
            previousBrightness = nil
        }
    }
}

// MARK: - Background task

/// Keeps the app alive for the few seconds a segment needs to be finalized after the
/// app moves to the background.
private final class BackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private let application: UIApplication

    @MainActor
    init(application: UIApplication, name: String) {
        self.application = application
        identifier = application.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    @MainActor
    func end() {
        guard identifier != .invalid else { return }
        application.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

// MARK: - Bridge for delegate

private final class SegmentDelegateBridge: SegmentRecorderDelegate {
    let onFinish: (Segment) -> Void
    let onError: (Error) -> Void

    init(onFinish: @escaping (Segment) -> Void, onError: @escaping (Error) -> Void) {
        self.onFinish = onFinish
        self.onError = onError
    }

    func segmentRecorder(_ recorder: SegmentRecorder, didFinishSegment segment: Segment) {
        onFinish(segment)
    }

    func segmentRecorder(_ recorder: SegmentRecorder, didFailWithError error: Error) {
        onError(error)
    }
}
