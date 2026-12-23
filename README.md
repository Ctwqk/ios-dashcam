# DashCam for iOS

[![CI](https://github.com/Ctwqk/ios-dashcam/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Ctwqk/ios-dashcam/actions/workflows/ci.yml)

A SwiftUI dashcam for iPhone: it records in a continuous loop, keeps only the last N minutes on disk, and when the
accelerometer detects an impact it saves the footage leading up to it to the Photos library.

<p align="center">
  <img src="docs/main.png" alt="DashCam HUD in the iOS Simulator (no camera available)" width="49%">
  <img src="docs/settings.png" alt="DashCam settings sheet in the iOS Simulator" width="49%">
</p>

*Real captures of the app running in the iOS Simulator, taken by the CI job (`scripts/capture-screenshots.sh`). The
simulator has no camera, so the live preview is replaced by the app's "camera unavailable" empty state. See
[What has and has not been verified](#what-has-and-has-not-been-verified).*

## Features

- **Loop recording**: 60-second QuickTime segments (720p, 30 fps, HEVC, `AVAssetWriter`). Only the newest 15 to 360 minutes
  (configurable) are kept; older segments are deleted as new ones arrive. Rotation hands the next incoming video frame to
  a fresh writer. Segments are fragmented movies (one fragment per second), meant to stay playable when a crash or a flat
  battery cuts them off. Encoder backpressure or capture overload can still drop frames; gap-free capture has not been verified.
- **Collision detection**: the accelerometer is sampled at 50 Hz. A sample whose magnitude reaches the threshold
  (1.5 to 6.0 g, default 3.0 g, adjustable in Settings) raises one event; further samples are ignored for 10 seconds.
  On a collision the **whole buffer** is protected at once, the current segment is closed half a second later and added to
  it, and the clip is then merged and saved to Photos while recording continues.
- **Protect first, save later**: a collision or manual save first *moves* the segments out of the loop's directory into
  `protected/`. That is a rename: instant, needs no space, and the loop can no longer delete them. They are only deleted
  after Photos has accepted the clip. A failed save is retried with a growing delay (30 seconds to 30 minutes), when the
  app comes to the foreground, at the next launch and with *Retry*; until then the HUD keeps showing what is waiting and why.
- **Recovery**: segments left behind by an earlier session (crash, flat battery, app closed) are never deleted at launch.
  They are moved to `protected/`, and the HUD offers to save or delete them. Those that belong to a collision or manual
  save join it. While a clip cannot be read, or has lost its manifest and waits for a decision, the other segments stay
  where they are, because they might be its. That also holds if the manifest is damaged only after it was read; if it can be
  read again later, the clip first gets the segments it names. Segments you have deleted are never offered again, nor added
  to another clip, even if the file could not be deleted at the time.
- **Incomplete clips**: if a segment of a save is gone, or its writer failed or got stuck, the rest stays protected. It
  is not saved as if it were everything: the HUD says that segments are missing, and offers to save the rest anyway or
  to delete it. A segment that comes late still joins its clip, which is then saved by itself, or is deleted if the clip
  was. After a relaunch no writer can finish its segment any more: what there is of it joins the clip, which stays
  incomplete. If nothing of a clip is there, because its only segment is gone, it is still listed, but can only be deleted.
- **Manual save**: tapping stop offers *Save to Photos*, *Discard*, or *Continue Recording*.
- **HUD**: recording state and elapsed time, GPS speed (CoreLocation), segments in the buffer, free disk space,
  live g-force, collision and low-storage banners.
- **Storage management**: a low-storage warning below 1 GiB; when free space drops below 512 MiB the loop is shortened
  (oldest footage first, never below 2 segments) and restored when space frees up. Protected footage is never deleted to
  make room.
- **Power and heat**: HDR and video stabilization are off, the screen dims while recording, and the frame rate is halved
  (minimum 15 fps) under serious thermal pressure.
- **Interruptions**: moving to the background, a phone call, another app taking the microphone, etc. pause recording
  (the current segment is finalized); it resumes automatically when the app is active again. After 10 minutes of pause
  GPS and motion sensing stop to save the battery, and at once if recording cannot be resumed. Repeated camera errors
  are retried with a growing delay (1 to 60 s).
- **Metadata**: saved clips get the start time of the footage as their creation date and, when GPS has a fix, its location.
- English and Simplified Chinese strings.

## Tech stack

Swift 5 language mode, SwiftUI, Combine, AVFoundation (`AVCaptureSession`, `AVAssetWriter`, `AVMutableComposition`,
`AVAssetExportSession`), CoreMotion, CoreLocation, Photos, `os.Logger`; a local Swift package (`DashCamCore`) with XCTest;
GitHub Actions on macOS runners; SwiftLint.

## Architecture

```mermaid
flowchart LR
    subgraph Capture
        CAM["CameraManager<br/>AVCaptureSession"] -- "video/audio frames<br/>(serial bufferQueue)" --> REC["SegmentRecorder"]
        REC --> WR["SegmentWriter<br/>AVAssetWriter, one MOV"]
    end

    subgraph Loop buffer
        WR -- "finished segment" --> LBM["LoopBufferManager<br/>(files on disk)"]
        LBM --- LB[["LoopBuffer<br/>eviction"]]
    end

    subgraph Event detector
        ACC["CollisionDetector<br/>CMMotionManager 50 Hz"] --- CP[["CollisionDetectionPolicy<br/>threshold + debounce"]]
    end

    subgraph Storage manager
        SM["StorageManager"] --- SP[["StoragePolicy<br/>low-space flag, shrink loop"]]
    end

    ACC -- "collision" --> VM["DashcamViewModel"]
    VM -- "rotate segment now" --> REC
    VM -- "protect" --> LBM
    LBM -- "move files" --> EXP["FileProtectionManager<br/>merge (AVMutableComposition) + save"]
    EXP --- PCS[["ProtectedFootage<br/>clips on disk, retries"]]
    EXP --> PH[("Photos library")]
    SM -- "free space samples" --> LBM
    GPS["SpeedTracker<br/>CoreLocation"] --> VM
    INT["AutoRestartService<br/>interruptions"] --> VM
    VM --> UI["SwiftUI views<br/>DashcamView, SettingsView"]
```

The double-bracket boxes are the pure, unit-tested types in the `DashCamCore` package; everything else is the app
layer that owns sensors, threads and files (`ProtectedClipStore` moves files, but needs only Foundation).

**Threading model.** Frames arrive on one serial queue (`bufferQueue`). The active `AVAssetWriter`, the "accepting
frames" flag and the sample-buffer callbacks are confined to that queue; stop and rotate requests are dispatched onto it,
and `SegmentWriter` guards its state with a lock so a buffer can never be appended after its input was marked finished.
Writer results are delivered in recording order, and stop waits for every pending finalization before saving or
discarding. Session configuration and thermal changes run on a separate session queue; UI state lives on the main actor.

**Exports never read the loop's files.** Merging a 6-hour buffer can take longer than a segment lasts, so the files are
moved to `protected/<clip>/` first and merged from there. From the start of a save until its end, segments that are
finished go straight into the clip, so a full or shrinking loop cannot drop any. A file that cannot be moved leaves the
loop as well, so that it is not deleted: `ProtectedFootage` keeps it with its clip, and nothing of the clip is saved
until a retry has moved the rest. The merged copy is written to the temporary directory.

**A clip knows what belongs to it.** `clip.json` next to the segments records the trigger, the start time, the location
and the name of every segment in playback order, and which of them are awaited (their writer has not said that they are
complete), pending (not moved yet), missing for good, or saved already. Whether a segment is empty, complete or lost is
up to its writer: a file that cannot be found is missing. The manifest is written before the first file is moved, and
nothing is moved if that fails. When the save has ended it is *sealed*: the list is final. Only a sealed clip with
nothing awaited, pending or missing is saved without asking. If the app is killed before that, or the manifest is lost,
the clip is found, but the user decides about it, even if only a damaged manifest is left of it. A writer gets 120
seconds to finish a segment; after that the clip ends without it, and the next collision can be handled.

**The order of recording is counted, not read off the clock.** Each segment gets the next number of `RecordingSequence`
when it starts, before its writer has anything to say. The loop, what falls off it, what a stuck writer or a gap is older
than, where a clip ends and the order of its segments all go by that number. So if the clock is set back while
recording, by the network or by the user, the segments recorded from then on are still the newest ones, and a late
writer still gets its place. The numbers are not written to disk: the count starts again with each launch, and footage
of an earlier session never gets into the loop.

**File names tell the order when nothing else is left.** `seg_20260319_142355123Z_AB12CD34.mov` starts with the time in
UTC, to the millisecond, so the order is known even without a manifest, across time zones, and if a slow writer finishes last. Names of earlier
versions are in local time, which jumps at time zone borders and when daylight saving time ends, so without a manifest
they never tell: those segments are saved to Photos one by one instead of being merged. So are segments whose name is
later than the last change of the file, because then the clock was set back.

**What the user deletes stays deleted.** A writer may still be busy with a segment of a deleted clip, and a file may
refuse to be deleted. Such segments are on a list, `deleted-segments.json` next to `segments/`, until their files are
gone. That includes a segment whose writer is stuck for so long that the loop has moved on past it: it never gets back
into the loop. When the writer is done, the file is deleted at once; the next launch deletes what is left on the list. No
clip waits for such a segment, and one whose manifest names it does not get it: there it counts as missing. If an earlier
version has moved it into a clip already, it is deleted there, and stays on the list until the manifest says that it is
missing. If a clip has no usable manifest, the whole list stays, because that manifest may name any of the segments. That
includes a clip without one of which nothing is left but a deleted segment whose file cannot be deleted. It also includes
a clip of which something was just saved, but whose manifest could not be written, for example on a full disk: the segments
in the loop's directory stay where they are, too, until there is a manifest again, or the clip's directory is gone. That it
cannot be looked at, or cleared, proves nothing. Both are tried again with a growing delay. Each clip has its own: nothing
that happens to another one, or to the list, makes it due sooner, only *Retry* does, because its manifest may just be out of
reach for a while. If that is back, it is used at once. After a relaunch, an empty directory that cannot be removed still
counts as such a clip, and the attempt at launch is the first one that its delay counts from. You can delete it, too. A
manifest that says that all is saved is never deleted before its directory is gone: it is only moved out of it for that
moment, and back if the directory stays, which works on a full disk as well. If it cannot be moved back, it counts where it
is, and that is tried again whenever the clip is looked at. Nor is a manifest deleted because it cannot be read: it may say
just that. If nothing is left of a clip because its segments turned out to be empty, its manifest is out of date, whatever it
says. It is replaced by one that says so, or goes together with the directory, but it is never deleted first: on a full disk
nothing else would tell what the clip was. Until one of the two has worked, that is tried again. A delay begins when
something fails, however long it took to get there, and until it is over the directory is not tried again. Then one attempt
is enough to write down what was saved if there is space, even if the directory stays.

**Nothing of an earlier session is saved before it is in order.** That takes the list of deleted segments and the clip's
directory: deleted segments are removed from the clip, and it gets those its manifest names. While the list cannot be read,
or makes no sense, such clips wait, even if the user wants to save them. A damaged list is never replaced by a new one. A
manifest may be readable again at any time, also while Photos is busy with what there was of the clip: then the clip stays,
with the segments that were not saved yet. If it names segments nobody knew of, the user decides again about a clip that is
incomplete; otherwise what the user has said still holds, and the rest is saved without asking. That includes a segment
that was in the clip already, even if its writer never said that it was complete. If the manifest is back only when the user
deletes what cannot be played, the segments it names are looked for first, and saved, or moved later, without *Retry*.

The list is written before anything of a clip is deleted. If that fails, for example on a full disk, the clip stays as it
is, and the HUD says that it could not be deleted. It still gets a segment that comes late, but it is not saved by itself
any more, not even after a relaunch: the HUD offers to delete it again or to save it after all.

## Permissions

| Permission | Why | If denied |
| --- | --- | --- |
| Camera (required) | record video | empty-state card with an *Open Settings* button |
| Microphone | record audio | footage is recorded without sound |
| Location, when in use | speed readout; location attached to saved clips | HUD shows "GPS off" |
| Photos, add only | save merged clips | the clip stays protected on the phone, and the HUD shows it as waiting |
| Motion | collision detection (usage string is declared; raw accelerometer data needs no prompt) | none needed |

The app declares the `location` and `processing` background modes. iOS does not allow camera capture in the
background, so recording pauses when the app is backgrounded.

## Build and run

Requirements: macOS with Xcode 16 or newer (the export API requires the iOS 18 SDK; CI uses Xcode 26.6).
The app still supports iOS 17 through an older export API at runtime.

```bash
# Build for the iOS Simulator without code signing (this is what CI does)
make build
# or: xcodebuild build -project dashcam/DashCam.xcodeproj -scheme DashCam \
#       -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

To run on a **device**, open `dashcam/DashCam.xcodeproj` in Xcode and choose your own signing team (the project still
contains the original author's team ID). The camera, motion sensors and GPS only exist on a real iPhone.

## Tests

The decision logic lives in the `dashcam/DashCamCore` Swift package (Foundation only, 276 XCTest cases).
Another 74 simulator tests exercise the production media and interruption adapters with generated samples and notifications.

```bash
make test-core        # swift test on the macOS host (also works on Linux: cd dashcam/DashCamCore && swift test)
make test-core-ios    # the same tests inside an iOS Simulator
make test-app-ios     # synthetic video writing/merging and interruption recovery in an iOS Simulator
make lint             # SwiftLint (config in .swiftlint.yml)
make screenshots      # build, launch in a simulator, write build/screenshots/*.png
```

What the tests cover: loop-buffer eviction order and limits, also when the clock is set back while recording, when a
writer is late, and with footage of an earlier session; collision threshold, de-duplication of one impact sampled
at 50 Hz, and the debounce window; storage quota maths (how many segments to drop for a given shortfall); protecting,
recovering and removing clips on disk, also when files cannot be moved, manifests cannot be written or are lost,
directories cannot be read (also only for a moment), or the app is killed in between; segments that are missing, late or
unfinished, and whose they are; deleted segments whose files stay, come back or are in a clip already; clips that could
not be deleted; recording order without a manifest; when
sensors stop during a pause; export order, retry delays and what waits for the user; file-name format, round-trip
parsing and rejection of foreign files; configuration persistence and range validation; encoder bit-rate based size
estimates; thermal frame-rate throttling; clip metadata; out-of-order and stuck writers, and stop barriers.
The simulator adapter tests verify playable H.264 output, a two-segment passthrough merge, rejection of corrupt input,
an unfinished segment that is still playable, protecting out of the loop (full, shrinking), the loop and its clips
after the clock was set back, clips whose impact segment
cannot be moved, failed, or comes after the timeout, after its clip was deleted or after the loop was discarded, segments
that are empty and ones that
cannot be found, segments in an uncertain order, partial saves that say so, recovery at launch, failed saves that keep
the footage and are retried, damaged segments and ones that cannot be read for a moment, overlapping interruptions,
cancelled restarts, observer registration, and runtime-error pausing and back-off.

## Project layout

```
dashcam/
  DashCam.xcodeproj
  DashCam/Sources/
    Camera/        CameraManager (session, permissions, thermal, runtime errors)
    Recording/     SegmentRecorder, SegmentWriter, LoopBufferManager, SampleBufferProcessor
    Detection/     CollisionDetector (sensor + threading around CollisionDetectionPolicy)
    Storage/       StorageManager, FileProtectionManager (protect, merge, save to Photos)
    Services/      DashcamViewModel, AutoRestartService, SpeedTracker
    Views/         DashcamView, SettingsView, CameraPreviewView
    Support/       Logging
  DashCamCore/     Swift package: pure logic + tests (Sources/, Tests/)
  DashCamIOTests/  Tests compiling production adapters, without a camera or Photos permission
scripts/           simulator selection and screenshot capture
docs/              screenshots captured by CI
.github/workflows/ci.yml   SwiftLint, core + adapter tests, app build, screenshots
```

## Design notes and trade-offs

- **Pure core, thin shell.** Anything that can be decided without a camera, UIKit or the file system (what to evict, when
  an impact counts, how much space the loop may use, what a file is called) lives in `DashCamCore`; the app
  layer only owns I/O and threads. That is what makes the logic testable in CI, which has no camera.
- **Whole-buffer export on collision.** On impact the entire loop (up to the configured length) is saved, not a window
  around the impact. It is simple and never cuts off the lead-up; the cost is long clips and a long merge for big loops.
- **Passthrough merge.** Segments are concatenated with `AVAssetExportPresetPassthrough` (no re-encode): fast and
  lossless, but it needs free space roughly equal to the clip. On a full disk the clip stays protected and waits.
- **Explicit bit rates.** The encoder is asked for fixed average bit rates (720p HEVC 2.5 Mbps, 1080p HEVC 5 Mbps,
  H.264 4 and 8 Mbps), and the size estimate in Settings is computed from the same numbers.
- **Sensor timestamps for debouncing.** The collision policy uses the sensor's monotonic timestamps instead of `Date()`,
  which keeps it deterministic and unit-testable.
- **Keep footage if the save fails.** Only segments that are in Photos are removed. A segment that cannot be played does
  not block the others: it is reported and stays on disk until the user deletes it. That is only possible once nothing else
  of the clip is left, so a segment that could not be moved yet, or comes late, is not deleted with it. An error that says nothing about the
  file itself (the media services were reset) is not damage: the whole clip is retried. A crash between saving and
  noting that can put a clip into Photos twice, but never loses it.

## Known limitations and roadmap

- Resolution, codec and segment length are fixed in code (Settings shows them read-only); only loop length and collision
  sensitivity can be changed.
- A segment whose writer *fails* while the app keeps running (for example on a full disk) is lost. A clip saved while the
  gap is in the loop is reported as incomplete.
- On a disk so full that not even `clip.json` can be written, a save waits (and the HUD says so) until there is space.
- If a segment of the loop is discarded while its writer is stuck, or its file cannot be deleted, and the list of deleted
  segments cannot be written either, the next launch may offer that segment again.
- If `deleted-segments.json` is damaged for good, footage of earlier sessions can only be deleted, not saved from the app.
- Footage of earlier sessions that is neither saved nor deleted accumulates and takes space.
- Saving a clip is not continued while the app is suspended in the background; it is retried in the foreground.
- No in-app clip browser; clips live in Photos. `Segment.isProtected` is a leftover and unused.
- Video is always written with rotation angle 0 (landscape right). Mounting the phone the other way up is not handled
  and may give upside-down footage (untested).
- The camera session keeps running after recording stops (the preview stays live).
- The interruption banner texts ("App in background", ...) are not localized yet.
- Without a manifest, the recording order relies on the phone's clock. If that was set back while recording, segments
  that are found at the next launch may be merged in the wrong order. A clip with its manifest, and the loop while the app
  runs, do not depend on the clock.
- Released under the [MIT License](LICENSE).

## What has and has not been verified

Verified in CI on a `macos-latest` runner (Xcode 26.6, iOS 26.5 Simulator), with protect-first saving, recovery and
the retries:

- the app builds for the iOS Simulator with code signing disabled;
- the then 263 `DashCamCore` tests pass, both with `swift test` on the macOS host and with `xcodebuild test` in an iOS
  Simulator (they also pass with Swift 6.3 on Linux);
- all of the then 67 simulator adapter tests pass, including generated video writing and merging. A second run of the
  same commit on a cold runner gave up on the first export after 5 seconds; the tests wait up to 20 seconds now;
- SwiftLint reports no violations;
- the app installs and launches in the simulator and renders the HUD and the Settings sheet (screenshots above).

The 13 core tests and 7 simulator tests added since then, about a clock that is set back while recording, have only run
on Linux so far, the latter against stand-ins for Apple's frameworks. Nothing has been tried with a real crash on a real
iPhone.

**Not verified on hardware.** Neither CI nor this review had an iPhone. Live camera/audio capture, HEVC encoding,
saving to Photos, accelerometer-based detection, GPS, thermal throttling and real background behavior have not been
exercised end to end. Synthetic H.264 video tests and simulated interruption notifications do not establish hardware
reliability. The older iOS 17 export fallback also needs a device/runtime check.
