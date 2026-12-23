import AVFoundation
import Combine
import DashCamCore

protocol SegmentRecorderDelegate: AnyObject {
    func segmentRecorder(_ recorder: SegmentRecorder, didReport event: SegmentEvent)
}

/// Turns the camera's frame stream into back-to-back segment files.
///
/// Threading: `isRecording`, `currentSegment` and the rotation timer belong to the main
/// thread. `activeWriter` and `acceptingFrames` belong to `cameraManager.bufferQueue`, the
/// queue that also delivers the frames; every state change that affects them is dispatched
/// onto that queue, so writers are never swapped while a frame is being appended.
final class SegmentRecorder: ObservableObject {
    weak var delegate: SegmentRecorderDelegate?

    @Published private(set) var currentSegment: Segment?
    @Published private(set) var isRecording = false

    /// External processors that want to inspect video frames.
    /// Add/remove from the main thread before starting recording.
    var sampleBufferProcessors: [SampleBufferProcessor] = []

    private let cameraManager: CameraManager
    private let config: DashcamConfig
    private var segmentTimer: Timer?

    // MARK: Confined to cameraManager.bufferQueue

    /// The currently active writer accepting new sample buffers.
    private var activeWriter: SegmentWriter?
    private var acceptingFrames = false
    private let finalizations = OrderedCompletionQueue<Result<SegmentWriter.Outcome, Error>>()
    /// After a writer failure, wait before trying again so a persistent problem
    /// (for example a full disk) cannot spin at the frame rate.
    private var nextWriterAttempt = Date.distantPast
    private static let retryDelay: TimeInterval = 2
    /// Nothing waits longer than this for a writer to finish its file, so that a stuck one cannot block saving and
    /// collision handling for the rest of the drive. If it does finish later, its segment is still reported.
    private static let finalizationTimeout: TimeInterval = 120

    init(cameraManager: CameraManager, config: DashcamConfig) {
        self.cameraManager = cameraManager
        self.config = config
    }

    // MARK: - Public

    func startRecording() {
        guard !isRecording else { return }
        isRecording = true

        // The first SegmentWriter is created lazily on the first video buffer,
        // because we need videoFormatDescription to configure AVAssetWriter.
        cameraManager.setSampleBufferHandlers(
            video: { [weak self] buffer in self?.handleVideoSampleBuffer(buffer) },
            audio: { [weak self] buffer in self?.handleAudioSampleBuffer(buffer) }
        )
        cameraManager.bufferQueue.async { [weak self] in
            self?.acceptingFrames = true
            self?.nextWriterAttempt = .distantPast
        }
    }

    /// Stops recording and finishes the active writer.
    /// The optional `completion` is called on the main queue after the last segment is delivered, or has timed out.
    func stopRecording(completion: (() -> Void)? = nil) {
        isRecording = false
        segmentTimer?.invalidate()
        segmentTimer = nil

        // Unregister callbacks so no more buffers arrive
        cameraManager.setSampleBufferHandlers(video: nil, audio: nil)

        // Take the writer on the queue that appends to it, so we never finish it mid-append.
        cameraManager.bufferQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            self.acceptingFrames = false
            let writer = self.activeWriter
            self.activeWriter = nil

            if let writer {
                self.finish(writer)
            }
            // Include writers already finalizing from a rotation or an earlier stop.
            self.finalizations.barrier {
                DispatchQueue.main.async { completion?() }
            }
        }
    }

    /// Force-finishes the current segment and continues recording.
    /// The finished segment is delivered via delegate; a new segment starts immediately.
    /// `completion` is called on the main queue once all segments started so far are delivered, or have timed out. It gets
    /// a number of `RecordingSequence` that is greater than the `sequence` of each of them, and less than that of the new one.
    /// The time would not do: if the clock was set back since they started, it is earlier than their start times.
    func finishCurrentSegmentAndContinue(completion: @escaping (UInt64) -> Void) {
        segmentTimer?.invalidate()
        segmentTimer = nil

        cameraManager.bufferQueue.async { [weak self] in
            guard let self else { return }
            let end = RecordingSequence.next()
            // An interruption may have stopped the writer during the impact delay.
            if self.acceptingFrames { self.rotateWriter() }
            self.finalizations.barrier {
                DispatchQueue.main.async { completion(end) }
            }
        }
    }

    // MARK: - Sample buffer handling (runs on bufferQueue)

    private func handleVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        // Forward to external processors (per-frame processing capability)
        for processor in sampleBufferProcessors {
            processor.processVideoSampleBuffer(sampleBuffer)
        }

        guard acceptingFrames else { return }

        // Lazy-create the first writer once format descriptions are available
        if activeWriter == nil {
            guard cameraManager.videoFormatDescription != nil, Date() >= nextWriterAttempt else { return }
            createNewWriter()
        }

        guard let writer = activeWriter else { return }
        if !writer.appendVideoBuffer(sampleBuffer), writer.hasFailed {
            Log.recording.error("segment writer failed; starting a new segment")
            rotateWriter()
        }
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        for processor in sampleBufferProcessors {
            processor.processAudioSampleBuffer(sampleBuffer)
        }

        activeWriter?.appendAudioBuffer(sampleBuffer)
    }

    // MARK: - Writer management (must be called on bufferQueue)

    private func createNewWriter() {
        // Its place in the order of recording is settled here, and not when its writer is done, which may be after the next.
        let segment = Segment()
        let dir = LoopBufferManager.segmentsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outputURL = dir.appendingPathComponent(segment.filename)

        guard let videoFmt = cameraManager.videoFormatDescription else { return }

        do {
            let writer = try SegmentWriter(
                outputURL: outputURL,
                segment: segment,
                config: config,
                videoFormatDescription: videoFmt,
                audioFormatDescription: cameraManager.audioFormatDescription
            )
            activeWriter = writer

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.currentSegment = segment
                self.delegate?.segmentRecorder(self, didReport: .started(segment))
                self.scheduleRotationTimer()
            }
        } catch {
            nextWriterAttempt = Date().addingTimeInterval(Self.retryDelay)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.segmentRecorder(self, didReport: .lost(segment, error))
            }
        }
    }

    /// Swap the active writer: the current one becomes outgoing and a new one is created.
    /// The next incoming buffer goes to the new writer.
    private func rotateWriter() {
        guard acceptingFrames else { return }

        let outgoingWriter = activeWriter
        activeWriter = nil

        // Create the new writer immediately so the next buffer goes to it
        if outgoingWriter?.hasFailed == true {
            // The outgoing writer broke; avoid an immediate retry storm.
            nextWriterAttempt = Date().addingTimeInterval(Self.retryDelay)
        } else {
            createNewWriter()
        }

        if let outgoingWriter { finish(outgoingWriter) }
    }

    /// Completion order from AVFoundation is unspecified. Deliver in recording order, so that a barrier after an impact
    /// waits for the writer with the impact instead of whichever finishes first.
    private func finish(_ writer: SegmentWriter) {
        let ticket = finalizations.enqueue { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.delegate?.segmentRecorder(self, didReport: SegmentEvent(result, of: writer.segment))
            }
        }
        cameraManager.bufferQueue.asyncAfter(deadline: .now() + Self.finalizationTimeout) { [weak self] in
            self?.finalizations.expire(ticket)
        }
        writer.finish { [weak self] result in
            guard let self else { return }
            self.cameraManager.bufferQueue.async {
                self.finalizations.complete(ticket, with: result)
            }
        }
    }

    // MARK: - Main thread

    private func scheduleRotationTimer() {
        segmentTimer?.invalidate()
        segmentTimer = nil
        guard isRecording else { return }

        segmentTimer = Timer.scheduledTimer(
            withTimeInterval: config.segmentDuration,
            repeats: false
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.cameraManager.bufferQueue.async { [weak self] in
                self?.rotateWriter()
            }
        }
    }
}
