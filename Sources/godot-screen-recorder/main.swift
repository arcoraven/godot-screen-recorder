// godot-screen-recorder — record a single macOS window with a synthetic cursor + system audio.
//
// Usage:
//   godot-screen-recorder --list
//   godot-screen-recorder --out ~/Desktop/take01.mov          # defaults to the "(DEBUG)" window, 60fps
//   godot-screen-recorder --match "Godot" --out take01.mov --fps 30 --radius 9
//   godot-screen-recorder --out take01.mov --no-crop           # keep editor chrome / letterboxing
//   Ctrl-C to stop and finalize the file.
//
// By default the recording is auto-cropped to just the game's own canvas, trimming
// any surrounding window chrome (title bar, toolbar) and letterboxing. This is
// detected from pixel data, not hardcoded to one editor layout: after a short
// warm-up it samples a frame and finds the rectangle of "real" content by treating
// large uniform dark/gray regions touching the edges as chrome, not game output.

import AppKit
import AVFoundation
import ScreenCaptureKit

/// Fire-and-forget audible cue so you get feedback without a UI to glance at.
func playCue(_ sound: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    p.arguments = ["/System/Library/Sounds/\(sound).aiff"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

// MARK: - Options

func defaultOutputURL() -> URL {
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd-HHmmss"
    return URL(fileURLWithPath: "recording-\(fmt.string(from: Date())).mov")
}

struct Options {
    var match = "(DEBUG)"
    var output = defaultOutputURL()
    var fps: Int32 = 60
    var radius: CGFloat = 9      // cursor radius, in points
    var ring: CGFloat = 2        // dark outline width, 0 to disable
    var drawCursor = true
    var list = false
    var autoCrop = true
}

func parseArgs() -> Options {
    var o = Options()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--list":     o.list = true
        case "--match":    o.match = it.next() ?? o.match
        case "--out":
            o.output = URL(fileURLWithPath:
                ((it.next() ?? "recording.mov") as NSString).expandingTildeInPath)
        case "--fps":      o.fps = Int32(it.next() ?? "60") ?? 60
        case "--radius":   o.radius = CGFloat(Double(it.next() ?? "9") ?? 9)
        case "--ring":     o.ring = CGFloat(Double(it.next() ?? "2") ?? 2)
        case "--no-cursor": o.drawCursor = false
        case "--no-crop":   o.autoCrop = false
        default: break
        }
    }
    return o
}

// MARK: - Recorder

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {

    private let opts: Options
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?

    private var sessionStarted = false
    private var finished = false
    private let lock = NSLock()

    /// Window frame in global, top-left-origin display points. Refreshed periodically
    /// so the cursor stays aligned if you drag the game window mid-take.
    private var windowFrame = CGRect.zero
    private var windowID: CGWindowID = 0
    private var displayFrame = CGRect.zero
    private var streamConfig: SCStreamConfiguration?
    private var refreshTask: Task<Void, Never>?

    /// Points-to-pixels scale factor for the display being captured.
    private var scale: CGFloat = 2.0
    /// Crop rectangle in pixel coordinates of the captured frame, once determined.
    private var cropRect: CGRect?
    private var firstFramePTS: CMTime?
    private let cropWarmupSeconds: Double = 0.6

    private let sampleQueue = DispatchQueue(label: "godot-screen-recorder.samples")

    init(options: Options) { self.opts = options }

    // MARK: Start

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true)

        let matches = content.windows.filter { w in
            let title = w.title ?? ""
            let app = w.owningApplication?.applicationName ?? ""
            let hit = title.localizedCaseInsensitiveContains(opts.match)
                || app.localizedCaseInsensitiveContains(opts.match)
            return hit && w.frame.width > 64 && w.frame.height > 64
        }

        guard let window = matches.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else {
            throw NSError(domain: "godot-screen-recorder", code: 1, userInfo: [
                NSLocalizedDescriptionKey:
                    "No on-screen window matching \"\(opts.match)\". Try --list."
            ])
        }

        windowID = window.windowID
        windowFrame = window.frame

        // Window-scoped SCContentFilter only taps app audio for apps that route
        // through the standard CoreAudio output path; Godot's audio backend doesn't,
        // so we capture the whole display (real system audio) and crop the video to
        // just the window via sourceRect instead.
        guard let display = content.displays.first(where: { $0.frame.contains(window.frame.origin) })
            ?? content.displays.first(where: { $0.frame.intersects(window.frame) })
        else {
            throw NSError(domain: "godot-screen-recorder", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Could not find the display containing \"\(window.title ?? "")\"."
            ])
        }
        displayFrame = display.frame

        let matchingScreen = NSScreen.screens.first {
            guard let num = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDirectDisplayID(num.uint32Value) == display.displayID
        }
        scale = matchingScreen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pxW = Int((window.frame.width * scale).rounded(.down)) & ~1   // keep even
        let pxH = Int((window.frame.height * scale).rounded(.down)) & ~1

        FileHandle.standardError.write(
            "Capturing \u{201c}\(window.title ?? "untitled")\u{201d} (\(window.owningApplication?.applicationName ?? "?")) \u{2014} \(pxW)x\(pxH)\n"
                .data(using: .utf8)!)

        // --- Stream config -------------------------------------------------
        let config = SCStreamConfiguration()
        config.width = pxW
        config.height = pxH
        config.sourceRect = CGRect(
            x: window.frame.minX - display.frame.minX,
            y: window.frame.minY - display.frame.minY,
            width: window.frame.width,
            height: window.frame.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false                 // <- kills the system arrow
        config.minimumFrameInterval = CMTime(value: 1, timescale: opts.fps)
        config.queueDepth = 8
        config.capturesAudio = true                // <- system audio, no kext needed
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        streamConfig = config

        if !opts.autoCrop {
            cropRect = CGRect(x: 0, y: 0, width: pxW, height: pxH)
            try setUpWriter(width: pxW, height: pxH)
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        try await s.startCapture()
        stream = s

        startWindowFrameRefresh()
    }

    private func startWindowFrameRefresh() {
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let content = try? await SCShareableContent
                    .excludingDesktopWindows(true, onScreenWindowsOnly: true),
                      let w = content.windows.first(where: { $0.windowID == self.windowID })
                else { continue }
                self.lock.lock()
                self.windowFrame = w.frame
                let df = self.displayFrame
                self.lock.unlock()

                if let config = self.streamConfig, let stream = self.stream {
                    config.sourceRect = CGRect(
                        x: w.frame.minX - df.minX,
                        y: w.frame.minY - df.minY,
                        width: w.frame.width,
                        height: w.frame.height)
                    try? await stream.updateConfiguration(config)
                }
            }
        }
    }

    // MARK: Writer

    private func setUpWriter(width: Int, height: Int) throws {
        try? FileManager.default.removeItem(at: opts.output)
        let w = try AVAssetWriter(outputURL: opts.output, fileType: .mov)

        let bitrate = min(40_000_000, max(8_000_000, width * height * Int(opts.fps) / 8))
        let vSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: Int(opts.fps) * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vIn.expectsMediaDataInRealTime = true

        let adapt = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vIn,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])

        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        aIn.expectsMediaDataInRealTime = true

        guard w.canAdd(vIn), w.canAdd(aIn) else {
            throw NSError(domain: "godot-screen-recorder", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "AVAssetWriter rejected inputs."])
        }
        w.add(vIn); w.add(aIn)
        guard w.startWriting() else { throw w.error ?? NSError(domain: "godot-screen-recorder", code: 3) }

        writer = w; videoInput = vIn; audioInput = aIn; adaptor = adapt
    }

    // MARK: Stream output

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard !finished, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        switch type {
        case .screen: handleVideo(sampleBuffer)
        case .audio:  handleAudio(sampleBuffer)
        @unknown default: break
        }
    }

    private func handleVideo(_ sb: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let raw = info[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let src = CMSampleBufferGetImageBuffer(sb)
        else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)

        // Auto-crop: wait a beat for the window to settle, then sample one frame
        // to find the game canvas before we know the output size / can start the writer.
        if writer == nil {
            if firstFramePTS == nil { firstFramePTS = pts }
            if CMTimeSubtract(pts, firstFramePTS!).seconds < cropWarmupSeconds { return }

            let detected = detectCropRect(in: src)
            cropRect = detected
            FileHandle.standardError.write(
                "Cropped to \(Int(detected.width))x\(Int(detected.height))\n".data(using: .utf8)!)
            do {
                try setUpWriter(width: Int(detected.width), height: Int(detected.height))
            } catch {
                FileHandle.standardError.write(
                    "Failed to start writer: \(error.localizedDescription)\n".data(using: .utf8)!)
                exit(1)
            }
        }

        guard let crop = cropRect, let adaptor, let videoInput, let writer else { return }

        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }
        guard videoInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }

        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else { return }

        // Copy the cropped region of SCKit's frame into our writable buffer.
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        copyCropped(src: src, dst: dst, crop: crop)
        CVPixelBufferUnlockBaseAddress(src, .readOnly)

        drawCursor(into: dst, crop: crop)
        CVPixelBufferUnlockBaseAddress(dst, [])

        adaptor.append(dst, withPresentationTime: pts)
    }

    /// Copies the `crop` sub-rectangle (in `src`'s pixel coordinates) into `dst`,
    /// which must already be sized to `crop`'s dimensions. Both buffers must be locked.
    private func copyCropped(src: CVPixelBuffer, dst: CVPixelBuffer, crop: CGRect) {
        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let dBase = CVPixelBufferGetBaseAddress(dst) else { return }
        let sRow = CVPixelBufferGetBytesPerRow(src)
        let dRow = CVPixelBufferGetBytesPerRow(dst)
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)

        let x0 = max(0, Int(crop.origin.x))
        let y0 = max(0, Int(crop.origin.y))
        let w = min(Int(crop.width), srcW - x0)
        let h = min(Int(crop.height), srcH - y0)
        guard w > 0, h > 0 else { return }

        let bytes = min(w * 4, dRow)
        for row in 0..<h {
            let sOffset = (y0 + row) * sRow + x0 * 4
            let dOffset = row * dRow
            memcpy(dBase.advanced(by: dOffset), sBase.advanced(by: sOffset), bytes)
        }
    }

    /// Finds the game canvas within a captured frame by treating large uniform
    /// dark/low-saturation regions touching the edges (window chrome, letterboxing)
    /// as non-content, and everything else as the game. Falls back to the full
    /// frame if detection doesn't find a plausible rectangle.
    private func detectCropRect(in pb: CVPixelBuffer) -> CGRect {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        let fallback = CGRect(x: 0, y: 0, width: w, height: h)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return fallback }
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        let step = 2
        let maxThresh = 58   // "dark" ceiling, 0-255
        let diffThresh = 12  // max channel spread to count as "gray"

        func isBorder(_ x: Int, _ y: Int) -> Bool {
            let o = y * rowBytes + x * 4   // BGRA
            let b = Int(ptr[o]), g = Int(ptr[o + 1]), r = Int(ptr[o + 2])
            let mx = max(r, max(g, b)), mn = min(r, min(g, b))
            return (mx - mn) <= diffThresh && mx <= maxThresh
        }

        var rowFrac = [Double](repeating: 1, count: h)
        for y in 0..<h {
            var n = 0, cnt = 0
            var x = 0
            while x < w { if isBorder(x, y) { n += 1 }; cnt += 1; x += step }
            rowFrac[y] = cnt > 0 ? Double(n) / Double(cnt) : 1
        }

        let thresh = 0.6
        let persist = 10
        let skipEdge = 3   // ignore a few px of capture-edge artifacts

        func firstRunBelow(_ frac: [Double], from: Int, to: Int, ascending: Bool) -> Int? {
            if ascending {
                var i = from
                while i <= to - persist {
                    if (i..<(i + persist)).allSatisfy({ frac[$0] < thresh }) { return i }
                    i += 1
                }
            } else {
                var i = from
                while i >= to + persist {
                    if ((i - persist + 1)...i).allSatisfy({ frac[$0] < thresh }) { return i }
                    i -= 1
                }
            }
            return nil
        }

        guard let top = firstRunBelow(rowFrac, from: skipEdge, to: h - 1 - skipEdge, ascending: true),
              let bottom = firstRunBelow(rowFrac, from: h - 1 - skipEdge, to: skipEdge, ascending: false),
              top < bottom
        else { return fallback }

        var colFrac = [Double](repeating: 1, count: w)
        for x in 0..<w {
            var n = 0, cnt = 0
            var y = top
            while y < bottom { if isBorder(x, y) { n += 1 }; cnt += 1; y += step }
            colFrac[x] = cnt > 0 ? Double(n) / Double(cnt) : 1
        }

        guard let left = firstRunBelow(colFrac, from: skipEdge, to: w - 1 - skipEdge, ascending: true),
              let right = firstRunBelow(colFrac, from: w - 1 - skipEdge, to: skipEdge, ascending: false),
              left < right
        else { return fallback }

        let cw = (right - left + 1) & ~1   // keep even
        let ch = (bottom - top + 1) & ~1
        guard cw >= 64, ch >= 64, left + cw <= w, top + ch <= h else { return fallback }
        return CGRect(x: left, y: top, width: cw, height: ch)
    }

    private func handleAudio(_ sb: CMSampleBuffer) {
        guard sessionStarted, let audioInput, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sb)
    }

    // MARK: Cursor compositing

    private func drawCursor(into pb: CVPixelBuffer, crop: CGRect) {
        guard opts.drawCursor else { return }

        // CGEvent location is already global, top-left origin — matches SCWindow.frame.
        guard let mouse = CGEvent(source: nil)?.location else { return }

        lock.lock(); let wf = windowFrame; lock.unlock()
        guard wf.width > 0, wf.height > 0 else { return }

        // sourceRect is set to exactly the window's frame, so before cropping the
        // buffer maps 1:1 onto window-relative points at `scale`. Shift/shrink that
        // by the crop rect (also in pixels) to get the frame the cropped buffer covers.
        let cropOriginPts = CGPoint(x: crop.origin.x / scale, y: crop.origin.y / scale)
        let cropSizePts = CGSize(width: crop.width / scale, height: crop.height / scale)
        let effWF = CGRect(
            origin: CGPoint(x: wf.minX + cropOriginPts.x, y: wf.minY + cropOriginPts.y),
            size: cropSizePts)

        let relX = mouse.x - effWF.minX
        let relY = mouse.y - effWF.minY
        guard relX >= 0, relY >= 0, relX <= effWF.width, relY <= effWF.height else { return }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)

        let sx = CGFloat(w) / effWF.width
        let sy = CGFloat(h) / effWF.height
        let px = relX * sx
        let py = relY * sy

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        guard let ctx = CGContext(
            data: base, width: w, height: h,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }

        let isDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        let radius = isDown ? opts.radius * 0.8 : opts.radius

        ctx.setShouldAntialias(true)
        let r = radius * sx
        let cy = CGFloat(h) - py                    // CGContext origin is bottom-left
        let box = CGRect(x: px - r, y: cy - r, width: r * 2, height: r * 2)

        if opts.ring > 0 {
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.45))
            ctx.fillEllipse(in: box.insetBy(dx: -opts.ring * sx,
                                            dy: -opts.ring * sy))
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: box)
    }

    // MARK: Stop

    func stop() async {
        guard !finished else { return }
        finished = true
        FileHandle.standardError.write("Finishing up...\n".data(using: .utf8)!)
        refreshTask?.cancel()
        try? await stream?.stopCapture()

        // Let in-flight samples drain.
        try? await Task.sleep(nanoseconds: 250_000_000)
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        await writer?.finishWriting()

        if let w = writer, w.status == .failed {
            FileHandle.standardError.write(
                "Write failed: \(w.error?.localizedDescription ?? "unknown")\n".data(using: .utf8)!)
            playCue("Basso")
        } else if writer == nil {
            FileHandle.standardError.write(
                "Stopped before the crop could be determined; nothing was saved. Try recording for longer, or pass --no-crop.\n"
                    .data(using: .utf8)!)
            playCue("Basso")
        } else {
            FileHandle.standardError.write("Saved \(opts.output.path)\n".data(using: .utf8)!)
            playCue("Pop")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        FileHandle.standardError.write(
            "Stream stopped: \(error.localizedDescription)\n".data(using: .utf8)!)
        Task { await self.stop(); exit(1) }
    }
}

// MARK: - Entry point

let options = parseArgs()

if options.list {
    Task {
        do {
            let c = try await SCShareableContent.excludingDesktopWindows(
                true, onScreenWindowsOnly: true)
            for w in c.windows.sorted(by: { ($0.owningApplication?.applicationName ?? "")
                                            < ($1.owningApplication?.applicationName ?? "") }) {
                guard w.frame.width > 64 else { continue }
                let app = w.owningApplication?.applicationName ?? "?"
                print("\(app) \u{2014} \"\(w.title ?? "")\"  \(Int(w.frame.width))x\(Int(w.frame.height))")
            }
        } catch {
            print("Error: \(error.localizedDescription)")
        }
        exit(0)
    }
    RunLoop.main.run()
}

let recorder = Recorder(options: options)

var stopRequested = false
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler {
    // A second Ctrl-C while finishWriting() is still draining must not race
    // ahead and exit(0) before the first stop() call writes the moov atom.
    guard !stopRequested else { return }
    stopRequested = true
    Task { await recorder.stop(); exit(0) }
}
sigint.resume()
signal(SIGINT, SIG_IGN)

Task {
    do {
        try await recorder.start()
        FileHandle.standardError.write("Recording \u{2014} Ctrl-C to stop.\n".data(using: .utf8)!)
        playCue("Pop")
    } catch {
        FileHandle.standardError.write("Error: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }
}

RunLoop.main.run()
