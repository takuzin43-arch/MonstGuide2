import UIKit
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo

final class PiPGuideController: NSObject,
                                AVPictureInPictureSampleBufferPlaybackDelegate,
                                AVPictureInPictureControllerDelegate {

    let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private(set) var shotType: ShotType = .reflect
    private let renderSize = CGSize(width: 340, height: 480)

    private let udpReceiver = LocalUDPReceiver()
    private var heartbeatTimer: Timer?
    private var latestArrow: SharedArrowState?
    private var rxCount: Int = 0
    private var lastRxTime: TimeInterval = 0

    override init() {
        super.init()
        configureAudioSession()
        setupTimebase()
        setupPiP()
        registerDarwinNotification()
        startUDPAndHeartbeat()
        renderFrame(arrow: nil)
    }

    deinit {
        heartbeatTimer?.invalidate()
        udpReceiver.stop()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        CFNotificationCenterRemoveEveryObserver(center, observer)
        SilentAudioKeepAlive.shared.stop()
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func setupTimebase() {
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        ) == noErr, let tb = timebase {
            CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(tb, rate: 1.0)
            displayLayer.controlTimebase = tb
        }
    }

    private func setupPiP() {
        displayLayer.videoGravity = .resizeAspect
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        pipController = AVPictureInPictureController(contentSource: contentSource)
        pipController?.delegate = self
        pipController?.canStartPictureInPictureAutomaticallyFromInline = true
    }

    private func startUDPAndHeartbeat() {
        udpReceiver.start(port: LocalUDPLink.arrowPort) { [weak self] data in
            guard let state = try? JSONDecoder().decode(SharedArrowState.self, from: data) else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.latestArrow = state
                self.rxCount += 1
                self.lastRxTime = Date().timeIntervalSince1970

                if self.rxCount == 1 || self.rxCount % 15 == 0 {
                    if let calData = try? JSONEncoder().encode(AppGroupStore.loadCalibration()) {
                        LocalUDPLink.send(calData, toPort: LocalUDPLink.calibrationPort)
                    }
                }
                self.renderFrame(arrow: state)
            }
        }

        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.renderFrame(arrow: self.latestArrow)
        }
        RunLoop.main.add(timer, forMode: .common)
        self.heartbeatTimer = timer
    }

    func startPiP() {
        guard let pip = pipController, !pip.isPictureInPictureActive else { return }
        SilentAudioKeepAlive.shared.start()
        renderFrame(arrow: latestArrow ?? AppGroupStore.loadArrow())
        pip.startPictureInPicture()
    }

    func toggleShotType() {
        shotType = (shotType == .reflect) ? .pierce : .reflect
        renderFrame(arrow: latestArrow ?? AppGroupStore.loadArrow())
    }

    private func registerDarwinNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let controller = Unmanaged<PiPGuideController>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    if let state = AppGroupStore.loadArrow() {
                        controller.latestArrow = state
                        controller.lastRxTime = Date().timeIntervalSince1970
                        controller.renderFrame(arrow: state)
                    }
                }
            },
            AppGroupStore.notifyName,
            nil,
            .deliverImmediately
        )
    }

    func renderFrame(arrow: SharedArrowState?) {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(renderSize.width),
            Int(renderSize.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard let buffer = pixelBuffer else { return }

        let cal = AppGroupStore.loadCalibration()
        let fallbackAspect = (cal.height * UIScreen.main.bounds.height) / max(1, cal.width * UIScreen.main.bounds.width)
        let targetAspect = max(0.5, min(2.5, (arrow?.boardAspect ?? 0) > 0.1 ? arrow!.boardAspect : fallbackAspect))
        let isReceiving = (Date().timeIntervalSince1970 - lastRxTime) < 2.5

        CVPixelBufferLockBaseAddress(buffer, [])
        if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(renderSize.width),
            height: Int(renderSize.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            ctx.translateBy(x: 0, y: renderSize.height)
            ctx.scaleBy(x: 1, y: -1)

            ctx.setFillColor(UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1).cgColor)
            ctx.fill(CGRect(origin: .zero, size: renderSize))

            let availRect = CGRect(x: 14, y: 44, width: renderSize.width - 28, height: renderSize.height - 58)
            let boardFrame: CGRect
            if availRect.height / availRect.width > targetAspect {
                let h = availRect.width * targetAspect
                boardFrame = CGRect(x: availRect.minX, y: availRect.minY + (availRect.height - h) * 0.5, width: availRect.width, height: h)
            } else {
                let w = availRect.height / targetAspect
                boardFrame = CGRect(x: availRect.minX + (availRect.width - w) * 0.5, y: availRect.minY, width: w, height: availRect.height)
            }

            // 基準グリッド（1/4間隔）
            ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.10).cgColor)
            ctx.setLineWidth(1)
            for i in 1...3 {
                let gx = boardFrame.minX + boardFrame.width * CGFloat(i) / 4.0
                let gy = boardFrame.minY + boardFrame.height * CGFloat(i) / 4.0
                ctx.move(to: CGPoint(x: gx, y: boardFrame.minY))
                ctx.addLine(to: CGPoint(x: gx, y: boardFrame.maxY))
                ctx.move(to: CGPoint(x: boardFrame.minX, y: gy))
                ctx.addLine(to: CGPoint(x: boardFrame.maxX, y: gy))
            }
            ctx.strokePath()

            // 壁枠（薄紫白）
            ctx.setStrokeColor(UIColor(red: 0.78, green: 0.76, blue: 1.0, alpha: 0.90).cgColor)
            ctx.setLineWidth(2.5)
            ctx.stroke(boardFrame)

            // 矢印の全色域と被らない安全色
            let modeColor = (shotType == .reflect)
                ? UIColor(red: 1.0, green: 0.25, blue: 0.85, alpha: 1) // 反射：マゼンタピンク
                : UIColor(red: 0.92, green: 0.88, blue: 1.0, alpha: 1) // 貫通：ラベンダーホワイト

            let slotLabel = SharedArrowState.slotText(arrow?.activeSlot ?? 0)
            var headerText = (shotType == .reflect) ? "● 反射" : "● 貫通"
            if let a = arrow, a.detected && isReceiving {
                let deg = atan2(-a.dirY, a.dirX) * 180.0 / .pi
                let lockBadge: String
                switch a.lockMode {
                case 2:
                    lockBadge = slotLabel.isEmpty ? " [軸✓]" : " [\(slotLabel)軸✓]"
                case 1:
                    lockBadge = slotLabel.isEmpty ? " [自動✓]" : " [\(slotLabel)✓]"
                default:
                    lockBadge = " [推定]"
                }
                headerText += String(format: " %.1f°%@", deg, lockBadge)
            } else if isReceiving {
                headerText += slotLabel.isEmpty ? " 受信中(\(rxCount))" : " 待機 [手番:\(slotLabel)]"
            } else {
                headerText += " 録画待機中"
            }

            UIGraphicsPushContext(ctx)
            (headerText as NSString).draw(
                at: CGPoint(x: 14, y: 12),
                withAttributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: 13.5, weight: .bold),
                    .foregroundColor: modeColor
                ]
            )
            UIGraphicsPopContext()

            let ballR = cal.ballRadiusNorm * boardFrame.width

            if let a = arrow, a.detected && isReceiving {
                let pathPoints = TrajectoryCalculator.calculate(
                    start: CGPoint(x: a.originX, y: a.originY),
                    dirX: a.dirX,
                    dirY: a.dirY,
                    aspectRatio: targetAspect,
                    ballRadiusNorm: cal.ballRadiusNorm,
                    shotType: shotType
                )

                if pathPoints.count >= 2 {
                    ctx.setStrokeColor(modeColor.cgColor)
                    ctx.setLineWidth(3.2)
                    ctx.setLineDash(phase: 0, lengths: [9, 6])

                    for (i, pt) in pathPoints.enumerated() {
                        let px = boardFrame.minX + pt.x * boardFrame.width
                        let py = boardFrame.minY + pt.y * boardFrame.height
                        if i == 0 { ctx.move(to: CGPoint(x: px, y: py)) }
                        else { ctx.addLine(to: CGPoint(x: px, y: py)) }
                    }
                    ctx.strokePath()

                    ctx.setLineDash(phase: 0, lengths: [])
                    for (i, pt) in pathPoints.enumerated() {
                        let px = boardFrame.minX + pt.x * boardFrame.width
                        let py = boardFrame.minY + pt.y * boardFrame.height
                        if i == 0 {
                            ctx.setFillColor(modeColor.withAlphaComponent(0.35).cgColor)
                            ctx.fillEllipse(in: CGRect(x: px - ballR, y: py - ballR, width: ballR * 2, height: ballR * 2))
                            ctx.setStrokeColor(modeColor.cgColor)
                            ctx.setLineWidth(2)
                            ctx.strokeEllipse(in: CGRect(x: px - ballR, y: py - ballR, width: ballR * 2, height: ballR * 2))
                        } else if i < pathPoints.count - 1 {
                            ctx.setStrokeColor(modeColor.withAlphaComponent(0.65).cgColor)
                            ctx.setLineWidth(1.5)
                            ctx.strokeEllipse(in: CGRect(x: px - ballR, y: py - ballR, width: ballR * 2, height: ballR * 2))
                            ctx.setFillColor(modeColor.cgColor)
                            ctx.fillEllipse(in: CGRect(x: px - 3.5, y: py - 3.5, width: 7, height: 7))
                        }
                    }
                }
            } else if let a = arrow, isReceiving, a.standbyX >= 0, a.standbyY >= 0 {
                // 待機中：識別済みの手番キャラ位置に点線の照準円を表示
                let px = boardFrame.minX + a.standbyX * boardFrame.width
                let py = boardFrame.minY + a.standbyY * boardFrame.height
                ctx.setStrokeColor(modeColor.withAlphaComponent(0.75).cgColor)
                ctx.setLineWidth(1.8)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.strokeEllipse(in: CGRect(x: px - ballR, y: py - ballR, width: ballR * 2, height: ballR * 2))
                ctx.setLineDash(phase: 0, lengths: [])
                ctx.setFillColor(modeColor.cgColor)
                ctx.fillEllipse(in: CGRect(x: px - 3, y: py - 3, width: 6, height: 6))
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        enqueue(pixelBuffer: buffer)
    }

    private func enqueue(pixelBuffer: CVPixelBuffer) {
        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard let desc = formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sb = sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
        }
        displayLayer.enqueue(sb)
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        SilentAudioKeepAlive.shared.start()
        renderFrame(arrow: latestArrow)
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        renderFrame(arrow: latestArrow)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        SilentAudioKeepAlive.shared.stop()
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        DispatchQueue.main.async { [weak self] in
            self?.renderFrame(arrow: self?.latestArrow)
        }
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        toggleShotType()
        completionHandler()
    }
}
