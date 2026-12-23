import XCTest
@testable import DashCamCore

/// Clips without a usable manifest of which only a part could be saved, or nothing is left but a deleted segment. What is
/// not certain about the rest is neither deleted nor given to another clip, and the user is not asked twice.
final class PartialSaveTests: FootageTestCase {
    // MARK: - A manifest that is back

    /// Photos takes the first segment, the third cannot be played. Meanwhile the manifest is back and names the second one,
    /// which cannot be moved right now. Nobody has looked at that yet.
    func testASegmentThatCouldNotBeMovedYetIsNotDeletedWithTheUnreadableOnes() throws {
        enum Way: CaseIterable { case partly, readAlready, listUnreadable, nothingPlayable }
        for way in Way.allCases {
            for isAwaited in [false, true] {
                let files = try writeSegments(4)
                let (id, manifest) = try makeClip(Array(files[..<3]), isAwaited: isAwaited)
                try damageManifest(of: id, "{")
                var footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(names(clip.files), names([files[0], files[2]]))

                faults.unmovable = Set(names([files[1]]))
                try manifest.write(to: self.manifest(of: id))
                if way == .listUnreadable { faults.unlistable = [root.lastPathComponent] }
                if way == .readAlready || way == .listUnreadable { footage.retryNow(now: time(0)) }
                if way == .nothingPlayable {
                    footage.failed(clip, .unreadable, message: "damaged", now: time(0))
                } else {
                    try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0))
                }
                if way != .listUnreadable {
                    XCTAssertEqual(footage.condition(of: id), .retrying)
                    XCTAssertEqual(footage.waitingClips, 1)
                    XCTAssertEqual(footage.waitingReason, "incomplete")
                    XCTAssertEqual(footage.nextRetry, way == .readAlready ? .distantPast : time(30))
                }

                // The fourth one is nobody's, but only the manifest and the list of deleted segments tell.
                let isOwnerKnown = way != .listUnreadable
                let rest = way == .nothingPlayable ? [files[0], files[2]] : [files[2]]
                for now in [0.0, 29] {
                    XCTAssertEqual(footage.unreadableSegments, 0, "that is not all there is of the clip")
                    try footage.discardUnreadable(now: time(now))
                    XCTAssertNil(footage.next(now: time(now)))
                    XCTAssertEqual(try contents(of: loop), names(isOwnerKnown ? [files[1]] : [files[1], files[3]]))
                    XCTAssertEqual(names(try reloaded(id).files), names(rest))
                    XCTAssertEqual(footage.recoveredSegments, isOwnerKnown ? 1 : 0)
                }

                faults.unmovable = []
                faults.unlistable = []
                var second = footage.next(now: time(100))
                if isAwaited {
                    XCTAssertNil(second, "what the user said was not about that one")
                    XCTAssertEqual(footage.incompleteClips, 1)
                    footage.approveIncomplete()
                    second = footage.next(now: time(100))
                }
                let found = try XCTUnwrap(second)
                XCTAssertEqual(found.id, id)
                XCTAssertEqual(Set(names(found.files)), Set(names(rest + [files[1]])))
                let moved = try XCTUnwrap(found.files.first { $0.lastPathComponent == files[1].lastPathComponent })
                try footage.saved([moved], of: found, unreadable: "damaged", now: time(100))

                // Now only what cannot be played is left.
                XCTAssertNil(footage.next(now: .distantFuture))
                XCTAssertEqual(footage.unreadableSegments, rest.count)
                XCTAssertEqual([footage.waitingClips, footage.incompleteClips, footage.recoveredSegments], [0, 0, 1])
                try footage.discardUnreadable(now: time(100))
                XCTAssertNil(footage.condition(of: id))
                XCTAssertEqual(footage.unreadableSegments, 0)
                try footage.discardRecovered(now: time(100))
                XCTAssertEqual(try contents(of: protected) + contents(of: loop), [])
            }
        }
    }

    /// While the rest is saved, the manifest cannot be read. It can be by the time the user deletes what cannot be played,
    /// but maybe the list of deleted segments cannot, so that nothing can be moved yet.
    func testUnreadableSegmentsAreNotDeletedOnceTheManifestNamesMore() throws {
        for (isAwaited, isPartlyPlayable, isListReadable) in [
            (false, true, true), (true, true, true), (false, false, true), (true, false, true),
            (false, true, false), (true, true, false), (false, false, false), (true, false, false)
        ] {
            let files = try writeSegments(3)
            let (id, manifest) = try makeClip(files, isAwaited: isAwaited)
            try damageManifest(of: id, "{")
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try manifest.write(to: self.manifest(of: id))
            faults.unlistable = [id]
            if isPartlyPlayable {
                XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0)))
            } else {
                footage.failed(clip, .unreadable, message: "damaged", now: time(0))
            }
            XCTAssertEqual(footage.unreadableSegments, isPartlyPlayable ? 1 : 2)

            faults.unlistable = isListReadable ? [] : [root.lastPathComponent]
            try footage.discardUnreadable(now: time(0))
            XCTAssertEqual(footage.unreadableSegments, 0)
            XCTAssertEqual(try contents(of: loop), isListReadable ? [] : names([files[1]]))
            faults.unlistable = []
            footage.retryNow(now: time(0))
            XCTAssertEqual(names(try reloaded(id).files), names(isPartlyPlayable ? Array(files[1...]) : files))
            XCTAssertEqual(footage.recoveredSegments, 0)
            try FileManager.default.removeItem(at: protected)
        }
    }

    /// The clip is of this session. Its writer is late, and the user does not want to wait.
    func testALateSegmentIsNotDeletedWithTheUnreadableOnes() throws {
        for isPartlyPlayable in [true, false] {
            let files = try writeSegments(3)
            var footage = makeFootage()
            let id = try XCTUnwrap(footage.protect(
                [.file(files[0]), .file(files[1]), .awaited(files[2])], metadata: metadata(), location: nil, now: time(0)
            ))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            if isPartlyPlayable {
                try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0))
            } else {
                footage.failed(clip, .unreadable, message: "damaged", now: time(0))
            }
            XCTAssertEqual(footage.incompleteClips, 1)
            try footage.discardUnreadable(now: time(0))

            XCTAssertTrue(footage.add([.file(files[2])], to: id, now: time(0)), "the clip is still there")
            let rest = try XCTUnwrap(footage.next(now: time(0)))
            let last = try XCTUnwrap(rest.files.last)
            XCTAssertEqual(last.lastPathComponent, files[2].lastPathComponent)
            try footage.saved([last], of: rest, unreadable: "damaged", now: time(0))
            XCTAssertEqual(footage.unreadableSegments, isPartlyPlayable ? 1 : 2)
            try footage.discardUnreadable(now: time(0))
            XCTAssertEqual(try contents(of: protected) + contents(of: loop), [])
        }
    }

    // MARK: - A manifest that was only written because a part was saved

    func testTheUserIsNotAskedAgainWhenTheSecondSegmentIsNotSavedAtOnce() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(2)
            let id = try makeGuessedClip(files, damage)
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual(footage.incompleteClips, 1)
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0))
            footage.failed(clip, .retryable, message: "Photos is busy", now: time(0))
            XCTAssertEqual(try reloaded(id).savedFiles, names([files[0]]))

            XCTAssertNil(footage.next(now: time(29)))
            XCTAssertEqual([footage.waitingClips, footage.incompleteClips], [1, 0])
            XCTAssertEqual(footage.waitingReason, "Photos is busy")
            XCTAssertEqual(footage.nextRetry, time(30))
            let rest = try XCTUnwrap(footage.next(now: time(30)))
            XCTAssertEqual(names(rest.files), names([files[1]]))
            try footage.saved(rest.files, of: rest, unreadable: nil, now: time(30))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    func testAnUnreadableSegmentIsNotOfferedAgainWhenTheOtherOneIsSaved() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(3)
            let id = try makeGuessedClip(Array(files[..<2]), damage)
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0))
            for now in [0.0, 100] {
                XCTAssertEqual(footage.unreadableSegments, 1)
                XCTAssertEqual([footage.waitingClips, footage.incompleteClips], [0, 0])
                XCTAssertNil(footage.next(now: time(now)))
                XCTAssertEqual(footage.recoveredSegments, 1, "the third one belongs to nobody")
                footage.retryNow(now: time(now))
            }
            try footage.discardUnreadable(now: time(100))
            XCTAssertNil(footage.condition(of: id))
            try footage.discardRecovered(now: time(100))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    // MARK: - A manifest that names nothing new

    /// The second segment got into the clip at an earlier launch, but its writer never said that it was complete. Photos takes
    /// the first one, and is busy when the second one comes. The manifest is back by then, or was never damaged.
    func testTheUserIsNotAskedAgainAboutAnUnfinishedSegmentThatWasHereAlready() throws {
        for damage in ["{", nil, "undamaged"] {
            for isReadAlready in [false, true] {
                let files = try writeSegments(2)
                let (id, manifest) = try makeClipWithAnUnfinishedSegment(files)
                _ = try writeSegments(1)
                if damage != "undamaged" { try damageManifest(of: id, damage) }
                var footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(names(clip.files), names(files))

                try manifest.write(to: self.manifest(of: id))
                if isReadAlready { footage.retryNow(now: time(0)) }
                try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0))
                footage.failed(clip, .retryable, message: "Photos is busy", now: time(0))
                XCTAssertNil(footage.next(now: time(29)))
                XCTAssertEqual([footage.waitingClips, footage.incompleteClips], [1, 0])
                XCTAssertEqual(footage.waitingReason, "Photos is busy")
                XCTAssertEqual(footage.nextRetry, time(30))
                XCTAssertEqual(try reloaded(id).awaitedFiles, names([files[1]]))

                let rest = try XCTUnwrap(footage.next(now: time(30)))
                XCTAssertEqual(names(rest.files), names([files[1]]))
                try footage.saved(rest.files, of: rest, unreadable: nil, now: time(30))
                XCTAssertNil(footage.condition(of: id))
                XCTAssertEqual(footage.recoveredSegments, 1, "the other one belongs to nobody")
                try FileManager.default.removeItem(at: protected)
            }
        }
    }

    /// The same, but the manifest also names a segment that is missing. Nobody could know that when the user decided. Or a
    /// writer of this session is still busy with one.
    func testTheUserIsAskedAgainIfThereIsMoreOfTheClipThanWhatWasHere() throws {
        for isLate in [false, true] {
            let files = try writeSegments(2)
            var footage = makeFootage()
            let last = isLate ? ClipPart.awaited(recording("seg_late.mov")) : .lost("seg_gone.mov")
            let id = try XCTUnwrap(footage.protect(
                files.map(ClipPart.file) + [last], metadata: metadata(), location: nil, now: time(0)
            ))
            let manifest = try Data(contentsOf: manifest(of: id))
            if !isLate {
                try damageManifest(of: id, "{")
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
            }
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try manifest.write(to: self.manifest(of: id))
            try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0))
            footage.failed(clip, .retryable, message: "Photos is busy", now: time(0))
            XCTAssertNil(footage.next(now: .distantFuture))
            XCTAssertEqual([footage.waitingClips, footage.incompleteClips], [0, 1])
            footage.approveIncomplete()
            XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names([files[1]]))
            try FileManager.default.removeItem(at: protected)
        }
    }

    // MARK: - Only a deleted segment is left

    /// The clip has a segment to save and a deleted one that cannot be deleted. The first one is saved, but the disk is full, so
    /// there still is no usable manifest. The lost one names another deleted segment, and one in the loop's directory.
    func testNothingIsLetGoWhileASavedClipHasNoUsableManifest() throws {
        enum Way: CaseIterable { case repaired, writable, deletable, relaunched }
        for way in Way.allCases {
            for (damage, hasRest) in [("{", false), ("{", true), (nil, false), (nil, true)] {
                let files = try writeSegments(hasRest ? 5 : 4)
                let deleted = Set(names(Array(files[1...2])))
                let (id, manifest) = try makeClip(files, unmoved: Array(files[2...3]))
                try damageManifest(of: id, damage)
                try tombstones.add(Array(deleted))
                faults.undeletable = [files[1].lastPathComponent]
                var footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(names(clip.files), names([files[0]] + files[4...]))

                faults.isDiskFull = true
                XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0)))
                if hasRest {
                    footage.failed(clip, .retryable, message: "Photos is busy", now: time(0))
                    try assertNothingIsLetGo(&footage, loop: [files[3]], deleted: deleted, now: 0)
                    let rest = try XCTUnwrap(footage.next(now: time(30)), "saving goes on, although the disk is full")
                    XCTAssertEqual(names(rest.files), names([files[4]]))
                    XCTAssertThrowsError(try footage.saved(rest.files, of: rest, unreadable: nil, now: time(30)))
                }
                try assertNothingIsLetGo(&footage, loop: [files[3]], deleted: deleted, now: 30)
                XCTAssertNotNil(footage.nextRetry, "nobody has to ask for it")

                switch way {
                case .repaired:
                    faults.isDiskFull = false
                    try manifest.write(to: self.manifest(of: id))
                    XCTAssertNil(footage.next(now: time(31)))
                    XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [0, 1], "it lacks deleted ones")
                    footage.approveIncomplete()
                    let last = try XCTUnwrap(footage.next(now: time(31)))
                    XCTAssertEqual([last.id] + names(last.files), [id] + names([files[3]]))
                case .writable, .deletable:
                    if way == .writable { faults.isDiskFull = false } else { faults.undeletable = [] }
                    XCTAssertNil(footage.next(now: time(300)))
                    XCTAssertNil(footage.condition(of: id))
                    XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
                case .relaunched:
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(300))
                    try assertNothingIsLetGo(&footage, loop: [files[3]], deleted: deleted, now: 300)
                    XCTAssertEqual(footage.incompleteClips, 1)
                }
                (faults.isDiskFull, faults.undeletable) = (false, [])
                try FileManager.default.removeItem(at: protected)
                try FileManager.default.removeItem(at: list)
                for name in try contents(of: loop) { try FileManager.default.removeItem(at: loop.appendingPathComponent(name)) }
            }
        }
    }

    /// Its manifest is lost, and the file cannot be deleted. The manifest may be back, and names another deleted segment and
    /// one that is still in the loop's directory.
    func testADeletedSegmentThatCannotBeDeletedKeepsTheOthersBack() throws {
        enum Way: CaseIterable { case repaired, repairedBeforeLaunch, deletable, discarded }
        for way in Way.allCases {
            for isAwaited in [false, true] {
                let files = try writeSegments(3)
                let deleted = names(Array(files[..<2]))
                faults.unmovable = Set(names(Array(files[1...])))
                var footage = makeFootage()
                let id = try XCTUnwrap(footage.protect(
                    [.file(files[0]), .file(files[1]), isAwaited ? .awaited(files[2]) : .file(files[2])],
                    metadata: metadata(), location: nil, now: time(0)
                ))
                faults.unmovable = []
                let manifest = try Data(contentsOf: manifest(of: id))
                try damageManifest(of: id, nil)
                try tombstones.add(deleted)
                faults.undeletable = [deleted[0]]
                for _ in 1...2 {
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(0))
                    footage.approveIncomplete()
                    XCTAssertNil(footage.next(now: .distantFuture))
                    XCTAssertEqual(try tombstones.names(), Set(deleted), "the manifest may name both")
                    XCTAssertEqual(try contents(of: loop), names([files[2]]), "it may belong to the clip")
                    XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [0, 1])
                }

                switch way {
                case .repaired, .repairedBeforeLaunch:
                    try manifest.write(to: self.manifest(of: id))
                    if way == .repairedBeforeLaunch {
                        footage = makeFootage()
                        try footage.recoverSegments(from: loop, now: time(0))
                    }
                    XCTAssertNil(footage.next(now: time(0)))
                    XCTAssertEqual(try manifestEntry("missing", of: id), deleted)
                    XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [0, 1])
                    footage.approveIncomplete()
                    XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names([files[2]]))
                case .deletable:
                    faults.undeletable = []
                    footage.retryNow(now: time(0))
                case .discarded:
                    try footage.discardIncomplete(now: time(0))
                }
                if way == .deletable || way == .discarded {
                    XCTAssertNil(footage.condition(of: id))
                    XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
                }
                faults.undeletable = []
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                XCTAssertEqual(try tombstones.names(), [], "nobody can ask for them any more")
                try FileManager.default.removeItem(at: protected)
            }
        }
    }
}

private extension PartialSaveTests {
    func assertNothingIsLetGo(
        _ footage: inout ProtectedFootage, loop files: [URL], deleted: Set<String>, now: TimeInterval, line: UInt = #line
    ) throws {
        XCTAssertNil(footage.next(now: time(now)), line: line)
        try footage.discardRecovered(now: time(now))
        XCTAssertEqual(footage.recoveredSegments, 0, line: line)
        XCTAssertEqual(try contents(of: loop), names(files), "it may belong to the clip", line: line)
        XCTAssertEqual(try tombstones.names(), deleted, "the manifest may name both", line: line)
    }

    /// A clip of which some files could not be moved so far, and its manifest.
    func makeClip(_ files: [URL], unmoved: [URL]) throws -> (id: String, manifest: Data) {
        faults.unmovable = Set(names(unmoved))
        defer { faults.unmovable = [] }
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        return (id, try Data(contentsOf: manifest(of: id)))
    }

    /// A clip that got both files, although nobody knows whether the second one is complete, and its manifest.
    func makeClipWithAnUnfinishedSegment(_ files: [URL]) throws -> (id: String, manifest: Data) {
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(names(try reloaded(id).files), names(files))
        return (id, try Data(contentsOf: manifest(of: id)))
    }

    /// A clip of an earlier session of which only the files are known.
    func makeGuessedClip(_ files: [URL], _ damage: String?) throws -> String {
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        try damageManifest(of: id, damage)
        return id
    }
}
