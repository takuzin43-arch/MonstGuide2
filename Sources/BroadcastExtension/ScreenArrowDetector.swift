import ReplayKit
import CoreMedia
import CoreVideo
import CoreGraphics
import QuartzCore

class SampleHandler: RPBroadcastSampleHandler {

    private var lastAnalyzedTime: CFTimeInterval = 0
    private var lastSentTime: CFTimeInterval = 0
    private let calLock = NSLock()
    private var calibration: BoardCalibration = AppGroupStore.loadCalibration()
    private let calReceiver = LocalUDPReceiver()

    private var bgGrid: [UInt8] = []
    private var gridW = 0
    private var gridH = 0

    private var accOrigin: CGPoint?
    private var accDir: CGPoint?
    private var stableFrames: Int = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        setCalibration(AppGroupStore.loadCalibration())
        calReceiver.start(port: LocalUDPLink.calibrationPort) { [weak self] data in
            if let cal = try? JSONDecoder().decode(BoardCalibration.self, from: data) {
                self?.setCalibration(cal)
            }
        }
    }

    override func broadcastFinished() {
        calReceiver.stop()
    }

    private func setCalibration(_ cal: BoardCalibration) {
        calLock.lock()
        calibration = cal
        calLock.unlock()
    }

    private func currentCalibration() -> BoardCalibration {
        calLock.lock()
        let cal = calibration
        calLock.unlock()
        return cal
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        let now = CACurrentMediaTime()
        guard now - lastAnalyzedTime >= 0.055 else { return } // 約18fps
        lastAnalyzedTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let state = detectArrowPrecision(from: pixelBuffer)

        // 矢印検出時は即時送信、待機中も0.2秒ごとに生存信号（受信中カウント）を送信
        if state.detected || (now - lastSentTime >= 0.20) {
            lastSentTime = now
            AppGroupStore.saveArrow(state)
        }
    }

    private func detectArrowPrecision(from pixelBuffer: CVPixelBuffer) -> SharedArrowState {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let cal = currentCalibration()
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        let minX = max(0, Int(CGFloat(width) * cal.left))
        let maxX = min(width - 2, Int(CGFloat(width) * cal.right))
        let minY = max(0, Int(CGFloat(height) * cal.top))
        let maxY = min(height - 2, Int(CGFloat(height) * cal.bottom))
        guard maxX > minX + 20, maxY > minY + 20 else { return emptyState(aspect: 1.35) }

        let boardPxW = CGFloat(maxX - minX)
        let boardPxH = CGFloat(maxY - minY)
        let boardAspect = boardPxH / boardPxW

        let isBiPlanar = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                          pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        let yBase = isBiPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self) : nil
        let uvBase = isBiPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) : nil
        let yStride = isBiPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) : 0
        let uvStride = isBiPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) : 0
        let bgraBase = isBiPlanar ? nil : CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self)
        let bgraStride = isBiPlanar ? 0 : CVPixelBufferGetBytesPerRow(pixelBuffer)

        @inline(__always)
        func readRGB(x: Int, y: Int) -> (Int, Int, Int) {
            if isBiPlanar, let yb = yBase, let uvb = uvBase {
                let yVal = Float(yb[y * yStride + x])
                let uvOff = (y >> 1) * uvStride + (x & ~1)
                let cb = Float(uvb[uvOff]) - 128.0
                let cr = Float(uvb[uvOff + 1]) - 128.0
                let r = Int(min(max(yVal + 1.402 * cr, 0), 255))
                let g = Int(min(max(yVal - 0.344136 * cb - 0.714136 * cr, 0), 255))
                let b = Int(min(max(yVal + 1.772 * cb, 0), 255))
                return (r, g, b)
            } else if let base = bgraBase {
                let off = y * bgraStride + x * 4
                return (Int(base[off + 2]), Int(base[off + 1]), Int(base[off]))
            }
            return (0, 0, 0)
        }

        // --- Stage 1: 粗スキャン＆背景差分 ---
        let step = max(4, width / 180)
        let curW = max(1, (maxX - minX + step - 1) / step)
        let curH = max(1, (maxY - minY + step - 1) / step)
        let totalCells = curW * curH

        var curGrid = [UInt8](repeating: 0, count: totalCells * 3)
        for gy in 0..<curH {
            let y = min(minY + gy * step, maxY - 1)
            for gx in 0..<curW {
                let x = min(minX + gx * step, maxX - 1)
                let (r, g, b) = readRGB(x: x, y: y)
                let idx = (gy * curW + gx) * 3
                curGrid[idx] = UInt8(r)
                curGrid[idx + 1] = UInt8(g)
                curGrid[idx + 2] = UInt8(b)
            }
        }

        if bgGrid.count != curGrid.count || gridW != curW || gridH != curH {
            bgGrid = curGrid
            gridW = curW
            gridH = curH
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        var arrowMask = [UInt8](repeating: 0, count: totalCells)
        var totalChanged = 0
        var candidateCount = 0
        let diffThreshold = 42

        for gy in 0..<curH {
            for gx in 0..<curW {
                let cell = gy * curW + gx
                let idx = cell * 3
                let r = Int(curGrid[idx])
                let g = Int(curGrid[idx + 1])
                let b = Int(curGrid[idx + 2])
                let diff = abs(r - Int(bgGrid[idx])) +
                           abs(g - Int(bgGrid[idx + 1])) +
                           abs(b - Int(bgGrid[idx + 2]))
                if diff > diffThreshold {
                    totalChanged += 1
                    if isArrowRGB(r: Float(r), g: Float(g), b: Float(b)) {
                        arrowMask[cell] = 1
                        candidateCount += 1
                    }
                }
            }
        }

        if Float(totalChanged) / Float(totalCells) > 0.35 {
            bgGrid = curGrid
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        guard candidateCount >= 16 else {
            for i in 0..<bgGrid.count {
                bgGrid[i] = UInt8((Int(bgGrid[i]) * 4 + Int(curGrid[i])) / 5)
            }
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        // --- 最大連結クラスタのみ抽出 ---
        var visited = [UInt8](repeating: 0, count: totalCells)
        var bestCluster: [(Int, Int)] = []
        var queue = [(Int, Int)]()
        queue.reserveCapacity(512)

        for gy in 0..<curH {
            for gx in 0..<curW {
                let startCell = gy * curW + gx
                if arrowMask[startCell] == 0 || visited[startCell] != 0 { continue }

                queue.removeAll(keepingCapacity: true)
                queue.append((gx, gy))
                visited[startCell] = 1
                var head = 0
                var cluster = [(Int, Int)]()

                while head < queue.count {
                    let (cx, cy) = queue[head]
                    head += 1
                    cluster.append((cx, cy))

                    for dy in -1...1 {
                        let ny = cy + dy
                        if ny < 0 || ny >= curH { continue }
                        for dx in -1...1 {
                            if dx == 0 && dy == 0 { continue }
                            let nx = cx + dx
                            if nx < 0 || nx >= curW { continue }
                            let nCell = ny * curW + nx
                            if arrowMask[nCell] == 1 && visited[nCell] == 0 {
                                visited[nCell] = 1
                                queue.append((nx, ny))
                            }
                        }
                    }
                }

                if cluster.count > bestCluster.count {
                    bestCluster = cluster
                }
            }
        }

        guard bestCluster.count >= 14 else {
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        var cMinGX = curW, cMaxGX = 0, cMinGY = curH, cMaxGY = 0
        for (gx, gy) in bestCluster {
            if gx < cMinGX { cMinGX = gx }
            if gx > cMaxGX { cMaxGX = gx }
            if gy < cMinGY { cMinGY = gy }
            if gy > cMaxGY { cMaxGY = gy }
        }

        let pad = step * 2
        let roiMinX = max(minX, minX + cMinGX * step - pad)
        let roiMaxX = min(maxX - 1, minX + cMaxGX * step + pad)
        let roiMinY = max(minY, minY + cMinGY * step - pad)
        let roiMaxY = min(maxY - 1, minY + cMaxGY * step + pad)

        // --- Stage 2: ROI内を1ピクセル単位でフル解像度スキャン ---
        var xs: [Float] = []
        var ys: [Float] = []
        xs.reserveCapacity(4096)
        ys.reserveCapacity(4096)

        for y in roiMinY...roiMaxY {
            let gy = min(curH - 1, max(0, (y - minY) / step))
            for x in roiMinX...roiMaxX {
                let gx = min(curW - 1, max(0, (x - minX) / step))
                let bgIdx = (gy * curW + gx) * 3
                let (r, g, b) = readRGB(x: x, y: y)
                let diff = abs(r - Int(bgGrid[bgIdx])) +
                           abs(g - Int(bgGrid[bgIdx + 1])) +
                           abs(b - Int(bgGrid[bgIdx + 2]))
                if diff > 38 && isArrowRGB(r: Float(r), g: Float(g), b: Float(b)) {
                    xs.append(Float(x))
                    ys.append(Float(y))
                }
            }
        }

        guard xs.count >= 120 else {
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        // --- Stage 3: 初期PCA ---
        let nPts = Float(xs.count)
        var meanX: Float = 0, meanY: Float = 0
        for i in 0..<xs.count { meanX += xs[i]; meanY += ys[i] }
        meanX /= nPts
        meanY /= nPts

        var sxx: Float = 0, syy: Float = 0, sxy: Float = 0
        for i in 0..<xs.count {
            let rx = xs[i] - meanX
            let ry = ys[i] - meanY
            sxx += rx * rx; syy += ry * ry; sxy += rx * ry
        }

        let trace = sxx + syy
        let det = sxx * syy - sxy * sxy
        let disc = sqrt(max(0, trace * trace * 0.25 - det))
        let lambda1 = trace * 0.5 + disc
        let lambda2 = max(1e-3, trace * 0.5 - disc)
        guard lambda1 / lambda2 >= 2.4 else {
            return emptyState(aspect: boardAspect)
        }

        let initAngle = 0.5 * atan2(2 * sxy, sxx - syy)
        var dx = cos(initAngle)
        var dy = sin(initAngle)

        var minU: Float = .greatestFiniteMagnitude
        var maxU: Float = -.greatestFiniteMagnitude
        for i in 0..<xs.count {
            let u = (xs[i] - meanX) * dx + (ys[i] - meanY) * dy
            if u < minU { minU = u }
            if u > maxU { maxU = u }
        }

        let uLen = maxU - minU
        guard uLen >= 22 else { return emptyState(aspect: boardAspect) }

        let lowCut = minU + uLen * 0.28
        let highCut = maxU - uLen * 0.28
        var lowSpread: Float = 0, highSpread: Float = 0
        var lowCount = 0, highCount = 0

        for i in 0..<xs.count {
            let rx = xs[i] - meanX
            let ry = ys[i] - meanY
            let u = rx * dx + ry * dy
            let perp = abs(-rx * dy + ry * dx)
            if u <= lowCut { lowSpread += perp; lowCount += 1 }
            else if u >= highCut { highSpread += perp; highCount += 1 }
        }

        let avgLow = lowCount > 0 ? lowSpread / Float(lowCount) : 0
        let avgHigh = highCount > 0 ? highSpread / Float(highCount) : 0
        if avgLow > avgHigh {
            dx = -dx
            dy = -dy
            let oldMin = minU
            minU = -maxU
            maxU = -oldMin
        }

        // --- Stage 4: シャフト断面中点＋Huber-IRLS ---
        let shaftStart = minU + uLen * 0.12
        let shaftEnd = minU + uLen * 0.68
        let sliceWidth: Float = 2.0
        let numBins = max(1, Int((shaftEnd - shaftStart) / sliceWidth) + 1)

        var vMin = [Float](repeating: .greatestFiniteMagnitude, count: numBins)
        var vMax = [Float](repeating: -.greatestFiniteMagnitude, count: numBins)
        var vCnt = [Int](repeating: 0, count: numBins)

        for i in 0..<xs.count {
            let rx = xs[i] - meanX
            let ry = ys[i] - meanY
            let u = rx * dx + ry * dy
            if u < shaftStart || u > shaftEnd { continue }
            let bin = min(numBins - 1, max(0, Int((u - shaftStart) / sliceWidth)))
            let v = -rx * dy + ry * dx
            if v < vMin[bin] { vMin[bin] = v }
            if v > vMax[bin] { vMax[bin] = v }
            vCnt[bin] += 1
        }

        var rawSlices: [(u: Float, v: Float, w: Float)] = []
        rawSlices.reserveCapacity(numBins)
        for b in 0..<numBins where vCnt[b] >= 3 {
            let w = vMax[b] - vMin[b]
            if w > 1.0 {
                let uMid = shaftStart + (Float(b) + 0.5) * sliceWidth
                rawSlices.append((u: uMid, v: (vMin[b] + vMax[b]) * 0.5, w: w))
            }
        }

        var refinedDx = dx
        var refinedDy = dy
        var linePointX = meanX
        var linePointY = meanY
        var shaftMedW: Float = 16.0

        if rawSlices.count >= 6 {
            let sortedW = rawSlices.map { $0.w }.sorted()
            shaftMedW = sortedW[sortedW.count / 2]

            let cleanSlices = rawSlices.filter { $0.w >= shaftMedW * 0.55 && $0.w <= shaftMedW * 1.45 }
            let slices = cleanSlices.count >= 6 ? cleanSlices : rawSlices
            let n = slices.count

            let meanU = slices.reduce(0) { $0 + $1.u } / Float(n)
            var weights = [Float](repeating: 1.0, count: n)
            var slope: Float = 0
            var intercept: Float = 0

            for _ in 0..<4 {
                var sw: Float = 0, swu: Float = 0, swv: Float = 0, swuu: Float = 0, swuv: Float = 0
                for i in 0..<n {
                    let w = weights[i]
                    let du = slices[i].u - meanU
                    let v = slices[i].v
                    sw += w; swu += w * du; swv += w * v
                    swuu += w * du * du; swuv += w * du * v
                }
                let denom = sw * swuu - swu * swu
                guard abs(denom) > 1e-5 else { break }
                slope = (sw * swuv - swu * swv) / denom
                intercept = (swv - slope * swu) / sw

                let huberDelta: Float = 1.25
                for i in 0..<n {
                    let pred = slope * (slices[i].u - meanU) + intercept
                    let resid = abs(slices[i].v - pred)
                    weights[i] = (resid <= huberDelta) ? 1.0 : (huberDelta / resid)
                }
            }

            let newX = dx - slope * dy
            let newY = dy + slope * dx
            let nLen = max(1e-5, hypot(newX, newY))
            refinedDx = newX / nLen
            refinedDy = newY / nLen

            linePointX = meanX + meanU * dx - intercept * dy
            linePointY = meanY + meanU * dy + intercept * dx
        }

        var minTailProj: Float = .greatestFiniteMagnitude
        let perpLimit = max(8.0, shaftMedW * 0.85)
        for i in 0..<xs.count {
            let rx = xs[i] - linePointX
            let ry = ys[i] - linePointY
            let perp = abs(-rx * refinedDy + ry * refinedDx)
            if perp <= perpLimit {
                let proj = rx * refinedDx + ry * refinedDy
                if proj < minTailProj { minTailProj = proj }
            }
        }
        if minTailProj == .greatestFiniteMagnitude { minTailProj = minU }

        let offsetPx = Float(cal.originOffsetNorm * boardPxW)
        let originPxX = linePointX + (minTailProj + offsetPx) * refinedDx
        let originPxY = linePointY + (minTailProj + offsetPx) * refinedDy

        let rawNormX = min(max((CGFloat(originPxX) - CGFloat(minX)) / boardPxW, 0.01), 0.99)
        let rawNormY = min(max((CGFloat(originPxY) - CGFloat(minY)) / boardPxH, 0.01), 0.99)
        let rawOrigin = CGPoint(x: rawNormX, y: rawNormY)
        let rawDir = CGPoint(x: CGFloat(refinedDx), y: CGFloat(refinedDy))

        // --- Stage 5: 静止時マルチフレーム平均化 ---
        let outOrigin: CGPoint
        let outDir: CGPoint
        if let prevO = accOrigin, let prevD = accDir {
            let dot = min(1.0, max(-1.0, prevD.x * rawDir.x + prevD.y * rawDir.y))
            let angleDiff = acos(dot)
            let originDiff = hypot(prevO.x - rawOrigin.x, prevO.y - rawOrigin.y)

            if angleDiff < 0.0113 && originDiff < 0.018 {
                stableFrames = min(stableFrames + 1, 12)
                let k = 1.0 / CGFloat(stableFrames)
                outOrigin = CGPoint(
                    x: prevO.x * (1 - k) + rawOrigin.x * k,
                    y: prevO.y * (1 - k) + rawOrigin.y * k
                )
                let nx = prevD.x * (1 - k) + rawDir.x * k
                let ny = prevD.y * (1 - k) + rawDir.y * k
                let nLen = max(1e-5, hypot(nx, ny))
                outDir = CGPoint(x: nx / nLen, y: ny / nLen)
            } else {
                stableFrames = 1
                outOrigin = rawOrigin
                outDir = rawDir
            }
        } else {
            stableFrames = 1
            outOrigin = rawOrigin
            outDir = rawDir
        }

        accOrigin = outOrigin
        accDir = outDir

        return SharedArrowState(
            detected: true,
            originX: outOrigin.x,
            originY: outOrigin.y,
            dirX: outDir.x,
            dirY: outDir.y,
            boardAspect: boardAspect,
            timestamp: Date().timeIntervalSince1970
        )
    }

    private func resetAccumulator() {
        accOrigin = nil
        accDir = nil
        stableFrames = 0
    }

    private func emptyState(aspect: CGFloat) -> SharedArrowState {
        SharedArrowState(
            detected: false,
            originX: 0,
            originY: 0,
            dirX: 0,
            dirY: 0,
            boardAspect: aspect,
            timestamp: Date().timeIntervalSince1970
        )
    }

    private func isArrowRGB(r: Float, g: Float, b: Float) -> Bool {
        let maxV = max(r, max(g, b))
        let minV = min(r, min(g, b))
        guard maxV > 195 else { return false }
        let delta = maxV - minV
        let sat = maxV > 0 ? (delta / maxV) : 0
        guard sat > 0.68 else { return false }

        var hue: Float = 0
        if delta > 0 {
            if maxV == r { hue = 60 * fmod((g - b) / delta, 6) }
            else if maxV == g { hue = 60 * ((b - r) / delta + 2) }
            else { hue = 60 * ((r - g) / delta + 4) }
            if hue < 0 { hue += 360 }
        }
        return (hue >= 170 && hue <= 225) || (hue <= 72 || hue >= 340)
    }
}
