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
        guard now - lastAnalyzedTime >= 0.055 else { return }
        lastAnalyzedTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let state = detectArrowPrecision(from: pixelBuffer)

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

        // --- Stage 1: 粗スキャン＆背景差分（青系=1 / 暖色SS系=2 を分離） ---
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
        let diffThreshold = 38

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
                    let cType = arrowColorType(r: Float(r), g: Float(g), b: Float(b), minVal: 175, minSat: 0.56)
                    if cType != 0 {
                        arrowMask[cell] = cType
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

        guard candidateCount >= 14 else {
            for i in 0..<bgGrid.count {
                bgGrid[i] = UInt8((Int(bgGrid[i]) * 4 + Int(curGrid[i])) / 5)
            }
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        // --- Stage 2: 同色クラスタ抽出 ＋ 敵で分断された同一直線パーツを結合 ---
        var visited = [UInt8](repeating: 0, count: totalCells)
        var allClusters: [(colorType: UInt8, cells: [(Int, Int)])] = []
        var queue = [(Int, Int)]()
        queue.reserveCapacity(512)

        for gy in 0..<curH {
            for gx in 0..<curW {
                let startCell = gy * curW + gx
                let cType = arrowMask[startCell]
                if cType == 0 || visited[startCell] != 0 { continue }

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
                            if arrowMask[nCell] == cType && visited[nCell] == 0 {
                                visited[nCell] = 1
                                queue.append((nx, ny))
                            }
                        }
                    }
                }

                if cluster.count >= 3 {
                    allClusters.append((colorType: cType, cells: cluster))
                }
            }
        }

        guard let bestIdx = allClusters.indices.max(by: { allClusters[$0].cells.count < allClusters[$1].cells.count }),
              allClusters[bestIdx].cells.count >= 12 else {
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        let targetColorType = allClusters[bestIdx].colorType
        let primaryCells = allClusters[bestIdx].cells

        // 主クラスタの仮軸を算出
        var pMeanX: Float = 0, pMeanY: Float = 0
        for (gx, gy) in primaryCells {
            pMeanX += Float(minX + gx * step)
            pMeanY += Float(minY + gy * step)
        }
        pMeanX /= Float(primaryCells.count)
        pMeanY /= Float(primaryCells.count)

        var psxx: Float = 0, psyy: Float = 0, psxy: Float = 0
        for (gx, gy) in primaryCells {
            let rx = Float(minX + gx * step) - pMeanX
            let ry = Float(minY + gy * step) - pMeanY
            psxx += rx * rx; psyy += ry * ry; psxy += rx * ry
        }
        let pAngle = 0.5 * atan2(2 * psxy, psxx - psyy)
        let pDx = cos(pAngle)
        let pDy = sin(pAngle)

        var pMinU: Float = .greatestFiniteMagnitude
        var pMaxU: Float = -.greatestFiniteMagnitude
        for (gx, gy) in primaryCells {
            let u = (Float(minX + gx * step) - pMeanX) * pDx + (Float(minY + gy * step) - pMeanY) * pDy
            if u < pMinU { pMinU = u }
            if u > pMaxU { pMaxU = u }
        }

        // 敵キャラで分断された同色・同一直線上の矢印パーツをすべて結合
        var mergedCells = primaryCells
        let mergePerpLimit = max(36.0, Float(boardPxW * 0.095))
        let mergeLongPad = Float(boardPxH * 0.65)

        for (idx, item) in allClusters.enumerated() where idx != bestIdx && item.colorType == targetColorType {
            var ox: Float = 0, oy: Float = 0
            for (gx, gy) in item.cells {
                ox += Float(minX + gx * step)
                oy += Float(minY + gy * step)
            }
            ox /= Float(item.cells.count)
            oy /= Float(item.cells.count)

            let rx = ox - pMeanX
            let ry = oy - pMeanY
            let perp = abs(-rx * pDy + ry * pDx)
            let proj = rx * pDx + ry * pDy
            if perp <= mergePerpLimit && proj >= (pMinU - mergeLongPad) && proj <= (pMaxU + mergeLongPad) {
                mergedCells.append(contentsOf: item.cells)
            }
        }

        // --- Stage 3: 結合ROI内を1ピクセル単位でフル解像度スキャン ---
        var cMinGX = curW, cMaxGX = 0, cMinGY = curH, cMaxGY = 0
        for (gx, gy) in mergedCells {
            if gx < cMinGX { cMinGX = gx }
            if gx > cMaxGX { cMaxGX = gx }
            if gy < cMinGY { cMinGY = gy }
            if gy > cMaxGY { cMaxGY = gy }
        }

        let pad = step * 3
        let roiMinX = max(minX, minX + cMinGX * step - pad)
        let roiMaxX = min(maxX - 1, minX + cMaxGX * step + pad)
        let roiMinY = max(minY, minY + cMinGY * step - pad)
        let roiMaxY = min(maxY - 1, minY + cMaxGY * step + pad)
        let corridorLimit = max(44.0, Float(boardPxW * 0.115))

        var xs: [Float] = []
        var ys: [Float] = []
        xs.reserveCapacity(6000)
        ys.reserveCapacity(6000)

        for y in roiMinY...roiMaxY {
            let gy = min(curH - 1, max(0, (y - minY) / step))
            for x in roiMinX...roiMaxX {
                let rx = Float(x) - pMeanX
                let ry = Float(y) - pMeanY
                if abs(-rx * pDy + ry * pDx) > corridorLimit { continue }

                let gx = min(curW - 1, max(0, (x - minX) / step))
                let bgIdx = (gy * curW + gx) * 3
                let (r, g, b) = readRGB(x: x, y: y)
                let diff = abs(r - Int(bgGrid[bgIdx])) +
                           abs(g - Int(bgGrid[bgIdx + 1])) +
                           abs(b - Int(bgGrid[bgIdx + 2]))
                if diff > 32 && arrowColorType(r: Float(r), g: Float(g), b: Float(b), minVal: 165, minSat: 0.48) == targetColorType {
                    xs.append(Float(x))
                    ys.append(Float(y))
                }
            }
        }

        guard xs.count >= 110 else {
            resetAccumulator()
            return emptyState(aspect: boardAspect)
        }

        // --- Stage 4: クサビ形の前後判定（広い側＝根元、細い側＝先端）と左右エッジ独立フィット ---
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
        guard lambda1 / lambda2 >= 2.3 else {
            return emptyState(aspect: boardAspect)
        }

        let initAngle = 0.5 * atan2(2 * sxy, sxx - syy)
        var dx = cos(initAngle)
        var dy = sin(initAngle)

        let initSlices = buildSlices(xs: xs, ys: ys, meanX: meanX, meanY: meanY, dx: dx, dy: dy)
        guard initSlices.slices.count >= 4, (initSlices.maxU - initSlices.minU) >= 20 else {
            return emptyState(aspect: boardAspect)
        }

        // モンストの矢印は「根元が太く、先端ほど細く尖る」ため、幅が狭まる側を進行方向(+u)とする
        let wSlope = linearSlope(us: initSlices.slices.map { $0.u }, vs: initSlices.slices.map { $0.w })
        let shouldFlip: Bool
        if abs(wSlope) > 0.008 {
            shouldFlip = (wSlope > 0)
        } else {
            let k = max(1, initSlices.slices.count / 3)
            let lowW = initSlices.slices.prefix(k).reduce(0) { $0 + $1.w } / Float(k)
            let highW = initSlices.slices.suffix(k).reduce(0) { $0 + $1.w } / Float(k)
            shouldFlip = (highW > lowW)
        }

        if shouldFlip {
            dx = -dx
            dy = -dy
        }

        let finalData = shouldFlip
            ? buildSlices(xs: xs, ys: ys, meanX: meanX, meanY: meanY, dx: dx, dy: dy)
            : initSlices
        let uLen = finalData.maxU - finalData.minU

        // 根元V字切れ込み(8%)と先端(5%)を除いたクサビ本体で左右エッジを個別にフィット
        let edgeSlices = finalData.slices.filter {
            $0.u >= finalData.minU + uLen * 0.08 && $0.u <= finalData.maxU - uLen * 0.05
        }

        var refinedDx = dx
        var refinedDy = dy
        var linePointX = meanX
        var linePointY = meanY

        if edgeSlices.count >= 6 {
            let us = edgeSlices.map { $0.u }
            let rightFit = fitEdgeIRLS(us: us, vs: edgeSlices.map { $0.vMax }, inwardIsPositive: false)
            let leftFit = fitEdgeIRLS(us: us, vs: edgeSlices.map { $0.vMin }, inwardIsPositive: true)

            if let l = leftFit, let r = rightFit,
               (l.slope - r.slope) > -0.05,
               abs(l.slope) < 0.45, abs(r.slope) < 0.45 {
                let slope = 0.5 * (l.slope + r.slope)
                let intercept = 0.5 * (l.intercept + r.intercept)
                let newX = dx - slope * dy
                let newY = dy + slope * dx
                let nLen = max(1e-5, hypot(newX, newY))
                refinedDx = newX / nLen
                refinedDy = newY / nLen
                linePointX = meanX + l.meanU * dx - intercept * dy
                linePointY = meanY + l.meanU * dy + intercept * dx
            } else {
                // フォールバック：断面中点のロバスト直線フィット
                let mids = edgeSlices.map { ($0.vMin + $0.vMax) * 0.5 }
                if let midFit = fitSymmetricIRLS(us: us, vs: mids) {
                    let newX = dx - midFit.slope * dy
                    let newY = dy + midFit.slope * dx
                    let nLen = max(1e-5, hypot(newX, newY))
                    refinedDx = newX / nLen
                    refinedDy = newY / nLen
                    linePointX = meanX + midFit.meanU * dx - midFit.intercept * dy
                    linePointY = meanY + midFit.meanU * dy + midFit.intercept * dx
                }
            }
        }

        // --- Stage 5: 敵の遮蔽と半透明根元を跨いでキャラ中心まで後方トレース ---
        var minTailProj: Float = .greatestFiniteMagnitude
        let tailPerpLimit = max(24.0, Float(boardPxW * 0.09))
        for i in 0..<xs.count {
            let rx = xs[i] - linePointX
            let ry = ys[i] - linePointY
            let perp = abs(-rx * refinedDy + ry * refinedDx)
            if perp <= tailPerpLimit {
                let proj = rx * refinedDx + ry * refinedDy
                if proj < minTailProj { minTailProj = proj }
            }
        }
        if minTailProj == .greatestFiniteMagnitude { minTailProj = finalData.minU }

        let tailStartX = linePointX + minTailProj * refinedDx
        let tailStartY = linePointY + minTailProj * refinedDy

        let maxBackDist = Float(boardPxW * 0.65)
        let maxOcclusionGap = Float(boardPxW * 0.26)
        let tailCorridorHalf = max(16.0, Float(boardPxW * 0.06))

        var bestBackS: Float = 0
        var gap: Float = 0
        var s: Float = 2.0

        while s <= maxBackDist && gap <= maxOcclusionGap {
            let cx = tailStartX - s * refinedDx
            let cy = tailStartY - s * refinedDy
            if cx < Float(minX) || cx >= Float(maxX) || cy < Float(minY) || cy >= Float(maxY) {
                break
            }

            var hits = 0
            var p: Float = -tailCorridorHalf
            while p <= tailCorridorHalf {
                let sx = Int(cx - p * refinedDy)
                let sy = Int(cy + p * refinedDx)
                if sx >= minX && sx < maxX && sy >= minY && sy < maxY {
                    let gx = min(curW - 1, max(0, (sx - minX) / step))
                    let gy = min(curH - 1, max(0, (sy - minY) / step))
                    let bgIdx = (gy * curW + gx) * 3
                    let (r, g, b) = readRGB(x: sx, y: sy)
                    let diff = abs(r - Int(bgGrid[bgIdx])) +
                               abs(g - Int(bgGrid[bgIdx + 1])) +
                               abs(b - Int(bgGrid[bgIdx + 2]))
                    if diff > 24 && arrowColorType(r: Float(r), g: Float(g), b: Float(b), minVal: 120, minSat: 0.28) == targetColorType {
                        hits += 1
                    }
                }
                p += 2.0
            }

            if hits >= 3 {
                bestBackS = s
                gap = 0
            } else {
                gap += 2.0
            }
            s += 2.0
        }

        let offsetPx = Float(cal.originOffsetNorm * boardPxW)
        let originPxX = tailStartX - bestBackS * refinedDx + offsetPx * refinedDx
        let originPxY = tailStartY - bestBackS * refinedDy + offsetPx * refinedDy

        let rawNormX = min(max((CGFloat(originPxX) - CGFloat(minX)) / boardPxW, 0.01), 0.99)
        let rawNormY = min(max((CGFloat(originPxY) - CGFloat(minY)) / boardPxH, 0.01), 0.99)
        let rawOrigin = CGPoint(x: rawNormX, y: rawNormY)
        let rawDir = CGPoint(x: CGFloat(refinedDx), y: CGFloat(refinedDy))

        // --- Stage 6: 静止狙い時のマルチフレーム平均化 ---
        let outOrigin: CGPoint
        let outDir: CGPoint
        if let prevO = accOrigin, let prevD = accDir {
            let dot = min(1.0, max(-1.0, prevD.x * rawDir.x + prevD.y * rawDir.y))
            let angleDiff = acos(dot)
            let originDiff = hypot(prevO.x - rawOrigin.x, prevO.y - rawOrigin.y)

            if angleDiff < 0.0113 && originDiff < 0.020 {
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

    // MARK: - 幾何フィッティング補助関数

    private func buildSlices(
        xs: [Float], ys: [Float],
        meanX: Float, meanY: Float,
        dx: Float, dy: Float
    ) -> (minU: Float, maxU: Float, slices: [(u: Float, vMin: Float, vMax: Float, w: Float)]) {
        var minU: Float = .greatestFiniteMagnitude
        var maxU: Float = -.greatestFiniteMagnitude
        for i in 0..<xs.count {
            let u = (xs[i] - meanX) * dx + (ys[i] - meanY) * dy
            if u < minU { minU = u }
            if u > maxU { maxU = u }
        }
        let uLen = max(1.0, maxU - minU)
        let sliceWidth: Float = 3.0
        let numBins = max(1, Int(uLen / sliceWidth) + 1)

        var vMin = [Float](repeating: .greatestFiniteMagnitude, count: numBins)
        var vMax = [Float](repeating: -.greatestFiniteMagnitude, count: numBins)
        var vCnt = [Int](repeating: 0, count: numBins)

        for i in 0..<xs.count {
            let rx = xs[i] - meanX
            let ry = ys[i] - meanY
            let u = rx * dx + ry * dy
            let v = -rx * dy + ry * dx
            let bin = min(numBins - 1, max(0, Int((u - minU) / sliceWidth)))
            if v < vMin[bin] { vMin[bin] = v }
            if v > vMax[bin] { vMax[bin] = v }
            vCnt[bin] += 1
        }

        var slices: [(u: Float, vMin: Float, vMax: Float, w: Float)] = []
        slices.reserveCapacity(numBins)
        for b in 0..<numBins where vCnt[b] >= 3 {
            let w = vMax[b] - vMin[b]
            if w > 1.0 {
                let uMid = minU + (Float(b) + 0.5) * sliceWidth
                slices.append((u: uMid, vMin: vMin[b], vMax: vMax[b], w: w))
            }
        }
        return (minU, maxU, slices)
    }

    private func linearSlope(us: [Float], vs: [Float]) -> Float {
        let n = us.count
        guard n >= 2 else { return 0 }
        let meanU = us.reduce(0, +) / Float(n)
        let meanV = vs.reduce(0, +) / Float(n)
        var num: Float = 0, den: Float = 0
        for i in 0..<n {
            let du = us[i] - meanU
            num += du * (vs[i] - meanV)
            den += du * du
        }
        return abs(den) > 1e-5 ? (num / den) : 0
    }

    /// 敵の遮蔽による「内側への凹み」を強く除外してクサビ外縁をフィット
    private func fitEdgeIRLS(us: [Float], vs: [Float], inwardIsPositive: Bool) -> (slope: Float, intercept: Float, meanU: Float)? {
        let n = us.count
        guard n >= 5 else { return nil }
        let meanU = us.reduce(0, +) / Float(n)
        var weights = [Float](repeating: 1.0, count: n)
        var slope: Float = 0
        var intercept: Float = 0

        for _ in 0..<6 {
            var sw: Float = 0, swu: Float = 0, swv: Float = 0, swuu: Float = 0, swuv: Float = 0
            for i in 0..<n {
                let w = weights[i]
                let du = us[i] - meanU
                let v = vs[i]
                sw += w; swu += w * du; swv += w * v
                swuu += w * du * du; swuv += w * du * v
            }
            let denom = sw * swuu - swu * swu
            guard abs(denom) > 1e-5 else { return nil }
            slope = (sw * swuv - swu * swv) / denom
            intercept = (swv - slope * swu) / sw

            let delta: Float = 1.2
            for i in 0..<n {
                let pred = slope * (us[i] - meanU) + intercept
                let resid = vs[i] - pred
                let isInward = inwardIsPositive ? (resid > delta) : (resid < -delta)
                if isInward {
                    weights[i] = 0.20 * delta / abs(resid)
                } else if abs(resid) > delta {
                    weights[i] = delta / abs(resid)
                } else {
                    weights[i] = 1.0
                }
            }
        }
        return (slope, intercept, meanU)
    }

    private func fitSymmetricIRLS(us: [Float], vs: [Float]) -> (slope: Float, intercept: Float, meanU: Float)? {
        let n = us.count
        guard n >= 4 else { return nil }
        let meanU = us.reduce(0, +) / Float(n)
        var weights = [Float](repeating: 1.0, count: n)
        var slope: Float = 0
        var intercept: Float = 0

        for _ in 0..<4 {
            var sw: Float = 0, swu: Float = 0, swv: Float = 0, swuu: Float = 0, swuv: Float = 0
            for i in 0..<n {
                let w = weights[i]
                let du = us[i] - meanU
                let v = vs[i]
                sw += w; swu += w * du; swv += w * v
                swuu += w * du * du; swuv += w * du * v
            }
            let denom = sw * swuu - swu * swu
            guard abs(denom) > 1e-5 else { return nil }
            slope = (sw * swuv - swu * swv) / denom
            intercept = (swv - slope * swu) / sw

            let delta: Float = 1.25
            for i in 0..<n {
                let resid = abs(vs[i] - (slope * (us[i] - meanU) + intercept))
                weights[i] = resid <= delta ? 1.0 : (delta / resid)
            }
        }
        return (slope, intercept, meanU)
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

    /// 1: 通常矢印（シアン〜深いロイヤルブルー）, 2: SS発動矢印（赤〜橙〜黄）, 0: 対象外
    private func arrowColorType(r: Float, g: Float, b: Float, minVal: Float, minSat: Float) -> UInt8 {
        let maxV = max(r, max(g, b))
        let minV = min(r, min(g, b))
        guard maxV > minVal else { return 0 }
        let delta = maxV - minV
        let sat = maxV > 0 ? (delta / maxV) : 0
        guard sat > minSat else { return 0 }

        var hue: Float = 0
        if delta > 0 {
            if maxV == r { hue = 60 * fmod((g - b) / delta, 6) }
            else if maxV == g { hue = 60 * ((b - r) / delta + 2) }
            else { hue = 60 * ((r - g) / delta + 4) }
            if hue < 0 { hue += 360 }
        }

        if hue >= 185 && hue <= 245 {
            return 1 // 青系（通常矢印）
        }
        if hue <= 58 || hue >= 342 {
            return 2 // 暖色系（SS矢印）
        }
        return 0
    }
}
