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

    override init() {
        super.init()
        configureAudioSession()
        setupPiP()
        registerDarwinNotification()
        renderFrame(arrow: nil)
    }

    deinit {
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

    func startPiP() {
        guard let pip = pipController, !pip.isPictureInPictureActive else { return }
        renderFrame(arrow: AppGroupStore.loadArrow())
        pip.startPictureInPicture()
    }

    func toggleShotType() {
        shotType = (shotType == .reflect) ? .pierce : .reflect
        renderFrame(arrow: AppGroupStore.loadArrow())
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
                    controller.renderFrame(arrow: AppGroupStore.loadArrow())
                }
            },
            AppGroupStore.notifyName,
            nil,
            .deliverImmediately
        )
    }

    /// 実機と同一アスペクト比で盤面と反射軌道を描画
    func renderFrame(arrow: SharedArrowState?) {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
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

            // 背景
            ctx.setFillColor(UIColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1).cgColor)
            ctx.fill(CGRect(origin: .zero, size: renderSize))

            // 実機と完全に一致する縦横比の盤面枠を配置
            let availRect = CGRect(x: 14, y: 42, width: renderSize.width - 28, height: renderSize.height - 56)
            let boardFrame: CGRect
            if availRect.height / availRect.width > targetAspect {
                let h = availRect.width * targetAspect
                boardFrame = CGRect(x: availRect.minX, y: availRect.minY + (availRect.height - h) * 0.5, width: availRect.width, height: h)
            } else {
                let w = availRect.height / targetAspect
                boardFrame = CGRect(x: availRect.minX + (availRect.width - w) * 0.5, y: availRect.minY, width: w, height: availRect.height)
            }

            // 基準グリッド（1/4間隔）
            ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.08).cgColor)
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

            // 壁枠
            ctx.setStrokeColor(UIColor(red: 0.0, green: 0.9, blue: 0.55, alpha: 0.9).cgColor)
            ctx.setLineWidth(2)
            ctx.stroke(boardFrame)

            let modeColor = (shotType == .reflect)
                ? UIColor(red: 1.0, green: 0.35, blue: 0.18, alpha: 1)
                : UIColor(red: 0.0, green: 0.82, blue: 1.0, alpha: 1)

            var headerText = (shotType == .reflect) ? "● 反射" : "● 貫通"
            if let a = arrow, a.detected {
                let deg = atan2(-a.dirY, a.dirX) * 180.0 / .pi
                headerText += String(format: "  %.1f°", deg)
            } else {
                headerText += "  (矢印待機中)"
            }

            UIGraphicsPushContext(ctx)
            (headerText as NSString).draw(
                at: CGPoint(x: 16, y: 12),
                withAttributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .bold),
                    .foregroundColor: modeColor
                ]
            )
            UIGraphicsPopContext()

            // 軌道計算・描画
            if let a = arrow, a.detected {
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
                    ctx.setLineWidth(3.0)
                    ctx.setLineDash(phase: 0, lengths: [9, 6])

                    for (i, pt) in pathPoints.enumerated() {
                        let px = boardFrame.minX + pt.x * boardFrame.width
                        let py = boardFrame.minY + pt.y * boardFrame.height
                        if i == 0 { ctx.move(to: CGPoint(x: px, y: py)) }
                        else { ctx.addLine(to: CGPoint(x: px, y: py)) }
                    }
                    ctx.strokePath()

                    // 実寸比率のボール円（始点と各壁反射点）
                    let ballR = cal.ballRadiusNorm * boardFrame.width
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
            duration: .invalid,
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

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sb)
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        SilentAudioKeepAlive.shared.start()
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

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    /// PiP小窓の「15秒進む／戻る」ボタンで反射⇔貫通を切替
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        toggleShotType()
        completionHandler()
    }
}
