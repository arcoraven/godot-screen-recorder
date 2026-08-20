// godot-screen-recorder — record a single macOS window with a synthetic cursor + system audio.
//
// Usage:
//   godot-screen-recorder --list
//   godot-screen-recorder --out ~/Desktop/take01.mov          # defaults to the "(DEBUG)" window, 60fps
//   godot-screen-recorder --match "Godot" --out take01.mov --fps 30 --radius 9
//   Ctrl-C to stop and finalize the file.

import AppKit
import AVFoundation
import ScreenCaptureKit

// MARK: - Options

struct Options {
    var match = "(DEBUG)"
    var output = URL(fileURLWithPath: "recording.mov")
    var fps: Int32 = 60
    var radius: CGFloat = 9      // cursor radius, in points
    var ring: CGFloat = 2        // dark outline width, 0 to disable
    var drawCursor = true
    var list = false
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
        let scale = matchingScreen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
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

        try setUpWriter(width: pxW, height: pxH)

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
              let src = CMSampleBufferGetImageBuffer(sb),
              let adaptor, let videoInput, let writer
        else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)

        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }
        guard videoInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }

        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else { return }

        // Copy SCKit's frame into our writable buffer.
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        if let sBase = CVPixelBufferGetBaseAddress(src),
           let dBase = CVPixelBufferGetBaseAddress(dst) {
            let sRow = CVPixelBufferGetBytesPerRow(src)
            let dRow = CVPixelBufferGetBytesPerRow(dst)
            let rows = min(CVPixelBufferGetHeight(src), CVPixelBufferGetHeight(dst))
            let bytes = min(sRow, dRow)
            if sRow == dRow {
                memcpy(dBase, sBase, rows * sRow)
            } else {
                for y in 0..<rows {
                    memcpy(dBase.advanced(by: y * dRow), sBase.advanced(by: y * sRow), bytes)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, .readOnly)

        drawCursor(into: dst)
        CVPixelBufferUnlockBaseAddress(dst, [])

        adaptor.append(dst, withPresentationTime: pts)
    }

    private func handleAudio(_ sb: CMSampleBuffer) {
        guard sessionStarted, let audioInput, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sb)
    }

    // MARK: Cursor compositing

    private func drawCursor(into pb: CVPixelBuffer) {
        guard opts.drawCursor else { return }

        // CGEvent location is already global, top-left origin — matches SCWindow.frame.
        guard let mouse = CGEvent(source: nil)?.location else { return }

        lock.lock(); let wf = windowFrame; lock.unlock()
        guard wf.width > 0, wf.height > 0 else { return }

        let relX = mouse.x - wf.minX
        let relY = mouse.y - wf.minY
        guard relX >= 0, relY >= 0, relX <= wf.width, relY <= wf.height else { return }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)

        // sourceRect is set to exactly the window's frame, so the buffer maps
        // 1:1 onto window-relative points at this scale — no dependence on
        // SCKit's contentRect/contentScale frame metadata, which is unreliable
        // when cropping a display filter with sourceRect.
        let sx = CGFloat(w) / wf.width
        let sy = CGFloat(h) / wf.height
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
        } else {
            FileHandle.standardError.write("Saved \(opts.output.path)\n".data(using: .utf8)!)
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

let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler { Task { await recorder.stop(); exit(0) } }
sigint.resume()
signal(SIGINT, SIG_IGN)

Task {
    do {
        try await recorder.start()
        FileHandle.standardError.write("Recording \u{2014} Ctrl-C to stop.\n".data(using: .utf8)!)
    } catch {
        FileHandle.standardError.write("Error: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }
}

RunLoop.main.run()
