import AVFoundation
import DashCamCore

/// Wraps a single AVAssetWriter to produce one QuickTime segment file.
/// Each instance is used once: create -> append buffers -> finish -> discard.
///
/// Thread safety: sample buffers are appended from `CameraManager.bufferQueue`, while
/// `finish` may be called from there too, but its completion runs on an arbitrary
/// AVFoundation queue. The writer state is therefore guarded by a lock, which also
/// guarantees that no buffer is appended after the inputs were marked as finished
/// (AVFoundation raises an exception in that case).
final class SegmentWriter {

    enum State {
        case idle       // created, not yet started
        case writing    // actively accepting sample buffers
        case finishing  // finishWriting called, waiting for completion
        case finished   // done, file is ready
        case failed(Error)
    }

    /// What became of the segment, unless it failed. Only the writer knows: a file that cannot be found says nothing about
    /// whether something was recorded into it.
    enum Outcome {
        /// The file is complete.
        case recorded(Segment)
        /// It never got a frame, so there is no file and nothing is missing.
        case empty(Segment)
    }

    enum WriterError: LocalizedError {
        case cannotAddVideoInput
        case startFailed
        case appendFailed
        case alreadyFinishing
        case cancelled

        var errorDescription: String? {
            switch self {
            case .cannotAddVideoInput: return "The video encoder settings are not supported on this device."
            case .startFailed: return "The asset writer could not start."
            case .appendFailed: return "Appending a sample buffer failed."
            case .alreadyFinishing: return "The segment is already being finalized."
            case .cancelled: return "Cancelled"
            }
        }
    }

    let outputURL: URL
    let segment: Segment

    private let lock = NSLock()
    private var stateStorage: State = .idle
    /// Whether anything went into the file.
    private var hasSamples = false

    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var audioInput: AVAssetWriterInput?

    var state: State { lock.withLock { stateStorage } }

    var hasFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    // MARK: - Init

    init(outputURL: URL,
         segment: Segment,
         config: DashcamConfig,
         videoFormatDescription: CMFormatDescription,
         audioFormatDescription: CMFormatDescription?) throws {

        self.outputURL = outputURL
        self.segment = segment

        // Remove existing file if any
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        // Write the index as the recording goes on instead of only at the end: a segment cut off by a crash or a flat
        // battery then stays playable up to its last second. Must be set before writing starts.
        writer.movieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)

        // --- Video input ---
        let codecType: AVVideoCodecType = config.codec == .hevc ? .hevc : .h264
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: config.resolution.width,
            AVVideoHeightKey: config.resolution.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: VideoQuality.videoBitRate(
                    resolution: config.resolution,
                    codec: config.codec
                )
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        vInput.transform = .identity

        guard writer.canAdd(vInput) else { throw WriterError.cannotAddVideoInput }
        writer.add(vInput)

        // --- Audio input (only when the microphone delivers samples) ---
        if audioFormatDescription != nil {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: VideoQuality.audioBitRate
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true

            if writer.canAdd(aInput) {
                writer.add(aInput)
                self.audioInput = aInput
            }
        }

        self.assetWriter = writer
        self.videoInput = vInput
    }

    // MARK: - Writing

    /// Appends a video sample buffer, starting the writing session on the first one.
    /// Returns false if the writer is not accepting buffers.
    @discardableResult
    func appendVideoBuffer(_ sampleBuffer: CMSampleBuffer) -> Bool {
        lock.withLock {
            refreshFailure()
            if case .idle = stateStorage {
                // First video buffer: start the writing session
                guard assetWriter.startWriting() else {
                    stateStorage = .failed(assetWriter.error ?? WriterError.startFailed)
                    return false
                }
                assetWriter.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                stateStorage = .writing
            }

            guard case .writing = stateStorage, videoInput.isReadyForMoreMediaData else { return false }
            if videoInput.append(sampleBuffer) {
                hasSamples = true
                return true
            }

            refreshFailure()
            return false
        }
    }

    /// Appends an audio sample buffer. Returns false if the writer is not accepting.
    @discardableResult
    func appendAudioBuffer(_ sampleBuffer: CMSampleBuffer) -> Bool {
        lock.withLock {
            refreshFailure()
            guard case .writing = stateStorage,
                  let audioInput, audioInput.isReadyForMoreMediaData else { return false }
            let appended = audioInput.append(sampleBuffer)
            if appended { hasSamples = true } else { refreshFailure() }
            return appended
        }
    }

    // MARK: - Finishing

    /// Finalizes the file. The completion is always called exactly once, on an arbitrary queue.
    /// A failed segment's partial file is removed. One that was offered frames but took none has failed, too.
    func finish(completion: @escaping (Result<Outcome, Error>) -> Void) {
        enum Action {
            case complete(Result<Outcome, Error>, removeFile: Bool)
            case finishWriting
        }

        let action: Action = lock.withLock {
            refreshFailure()
            switch stateStorage {
            case .idle:
                // Never received any buffers: there is no file to keep.
                stateStorage = .finished
                return .complete(.success(.empty(closedSegment())), removeFile: true)
            case .failed(let error):
                return .complete(.failure(error), removeFile: true)
            case .finishing:
                return .complete(.failure(WriterError.alreadyFinishing), removeFile: false)
            case .finished:
                let segment = closedSegment()
                return .complete(.success(hasSamples ? .recorded(segment) : .empty(segment)), removeFile: false)
            case .writing where !hasSamples:
                assetWriter.cancelWriting()
                stateStorage = .failed(WriterError.appendFailed)
                return .complete(.failure(WriterError.appendFailed), removeFile: true)
            case .writing:
                stateStorage = .finishing
                videoInput.markAsFinished()
                audioInput?.markAsFinished()
                return .finishWriting
            }
        }

        switch action {
        case .complete(let result, let removeFile):
            if removeFile {
                try? FileManager.default.removeItem(at: outputURL)
            }
            completion(result)

        case .finishWriting:
            assetWriter.finishWriting {
                if self.assetWriter.status != .completed {
                    let failure = self.assetWriter.error ?? WriterError.appendFailed
                    self.lock.withLock { self.stateStorage = .failed(failure) }
                    try? FileManager.default.removeItem(at: self.outputURL)
                    completion(.failure(failure))
                } else {
                    self.lock.withLock { self.stateStorage = .finished }
                    completion(.success(.recorded(self.closedSegment())))
                }
            }
        }
    }

    /// Cancels writing and removes the partial file.
    func cancel() {
        lock.withLock {
            if case .writing = stateStorage {
                assetWriter.cancelWriting()
            }
            stateStorage = .failed(WriterError.cancelled)
        }
        try? FileManager.default.removeItem(at: outputURL)
    }

    // MARK: - Private

    /// A writer can fail asynchronously or while appending audio. Inspect its status
    /// before readiness checks, which stay false once the writer has failed.
    private func refreshFailure() {
        if assetWriter.status == .failed || assetWriter.status == .cancelled {
            stateStorage = .failed(assetWriter.error ?? WriterError.appendFailed)
        }
    }

    private func closedSegment() -> Segment {
        var closed = segment
        closed.endTime = Date()
        return closed
    }
}
