import ReplayKit
import CoreMedia
import CoreVideo
import CoreGraphics
import QuartzCore

class SampleHandler: RPBroadcastSampleHandler {

    private var lastAnalyzedTime: CFTimeInterval = 0
    private var lastSentTime: CFTimeInterval = 0
    private var lastDetectedTime: CFTimeInterval = 0

    private let stateLock = NSLock()
    private var calibration: BoardCalibration = AppGroupStore.loadCalibration()
    private var shotType: ShotType = AppGroupStore.loadShotType()

    private let calReceiver = LocalUDPReceiver()
    private let shotReceiver = LocalUDPReceiver()

    private var bgGrid: [UInt8] = []
    private var bgNoise: [UInt8] = []
    private var gridW = 0
    private var gridH = 0

    // 2フレーム確認ゲート＆静止時平均化
    private var pendingDir: CGPoint?
    private var confirmCount: Int = 0
    private var accOrigin: CGPoint?
    private var accDir: CGPoint?
    private var stableFrames: Int = 0

    private struct ArrowCandidateResult {
        let origin: CGPoint
        let dir: CGPoint
        let score: Float
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        setCalibration(AppGroupStore.loadCalibration())
        setShotType(AppGroupStore.loadShotType())

        calReceiver.start(port: LocalUDPLink.calibrationPort) { [weak self] data in
            if let cal = try? JSONDecoder().decode(BoardCalibration.self, from: data) {
                self?.setCalibration(cal)
            }
        }
        shotReceiver.start(port: LocalUDPLink.shotTypePort) { [weak self] data in
            if let raw = data.first, let st = ShotType(rawValue: Int(raw)) {
                self?.setShotType(st)
            }
        }
    }

    override func broadcastFinished() {
        calReceiver.stop()
        shotReceiver.stop()
    }

    private func setCalibration(_ cal: BoardCalibration) {
        stateLock.lock()
        calibration = cal
        stateLock.unlock()
    }

    private func setShotType(_ st: ShotType) {
        stateLock.lock()
        shotType = st
        stateLock.unlock()
    }

    private func currentSettings() -> (BoardCalibration, ShotType) {
        stateLock.lock()
        let result = (calibration, shotType)
        stateLock.unlock()
        return result
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        let now = CACurrentMediaTime()
        guard now - lastAnalyzedTime >= 0.055 else { return }
        lastAnalyzedTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let state = detectArrowLine(from: pixelBuffer, now: now)

        if state.detected || (now - lastSentTime >= 0.20) {
            lastSentTime = now
            AppGroupStore.saveArrow(state)
        }
    }

    private func detectArrowLine(from pixelBuffer: CVPixelBuffer, now: CFTimeInterval) -> SharedArrowState {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let (cal, mode) = currentSettings()
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        let minX = max(0, Int(CGFloat(width) * cal.left))
        let maxX = min(width - 2, Int(CGFloat(width) * cal.right))
        let minY = max(0, Int(CGFloat(height) * cal.top))
        let maxY = min(height - 2, Int(CGFloat(height) * cal.bottom))
        guard maxX > minX + 20, maxY > minY + 20 else { return emptyState(aspect: 1.22) }

        let boardPxW = CGFloat(maxX - minX)
        let boardPxH = CGFloat(maxY - minY)
        let boardAspect = boardPxH / boardPxW
        let ballRadiusPx = Float(cal.ballRadiusNorm * boardPxW)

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

        // --- Stage 1: 粗スキャン＆選択撃種カラー限定の背景差分 ---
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
            bgNoise = [UInt8](repeating: 0, count: totalCells)
            gridW = curW
            gridH = curH
            resetTracking()
            return emptyState(aspect: boardAspect)
        }

        var arrowMask = [UInt8](repeating: 0, count: totalCells)
        var cellDiffs = [Int](repeating: 0, count: totalCells)
        var totalChanged = 0
        var candidateCount = 0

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
                cellDiffs[cell] = diff

                let dynThreshold = max(38, Int(bgNoise[cell]) * 3 + 24)
                if diff > 42 {
                    totalChanged += 1
                }
                if diff > dynThreshold && tipScoreForMode(r: Float(r), g: Float(g), b: Float(b), mode: mode, strict: true) != nil {
                    arrowMask[cell] = 1
                    candidateCount += 1
                }
            }
        }

        // 画面遷移・バトル切替時は背景を即時リセット
        if Float(totalChanged) / Float(totalCells) > 0.36 {
            bgGrid = curGrid
            bgNoise = [UInt8](repeating: 0, count: totalCells)
            resetTracking()
            return emptyState(aspect: boardAspect)
        }

        // --- Stage 2: 連結クラスタ抽出（上位5候補を検証） ---
        var allClusters: [[(Int, Int)]] = []
        if candidateCount >= 14 {
            var visited = [UInt8](repeating: 0, count: totalCells)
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

                    if cluster.count >= 4 {
                        allClusters.append(cluster)
                    }
                }
            }
        }

        let sortedIndices = allClusters.indices.sorted { allClusters[$0].count > allClusters[$1].count }
        var bestResult: ArrowCandidateResult?

        for primaryIdx in sortedIndices.prefix(5) {
            if allClusters[primaryIdx].count < 10 { break }
            if let res = evaluateCandidate(
                primaryIdx: primaryIdx,
                allClusters: allClusters,
                mode: mode,
                minX: minX, maxX: maxX, minY: minY, maxY: maxY,
                boardPxW: boardPxW, boardPxH: boardPxH,
                ballRadiusPx: ballRadiusPx,
                step: step, curW: curW, curH: curH,
                readRGB: readRGB
            ) {
                if bestResult == nil || res.score > bestResult!.score {
                    bestResult = res
                }
            }
        }

        // 未検出時：直前0.4秒以内の1フレーム欠落だけ背景吸収を防ぎ、それ以降は通常通り背景＆動的ノイズを更新
        guard let found = bestResult else {
            if (now - lastDetectedTime) >= 0.40 {
                updateBackgroundAndNoise(curGrid: curGrid, cellDiffs: cellDiffs)
            }
            resetTracking()
            return emptyState(aspect: boardAspect)
        }

        // --- Stage 3: 2フレーム連続確認ゲート ---
        if accDir == nil {
            if let pDir = pendingDir {
                let dot = min(1.0, max(-1.0, pDir.x * found.dir.x + pDir.y * found.dir.y))
                if acos(dot) < 0.16 {
                    confirmCount += 1
                } else {
                    pendingDir = found.dir
                    confirmCount = 1
                }
            } else {
                pendingDir = found.dir
                confirmCount = 1
            }

            if confirmCount < 2 {
                return emptyState(aspect: boardAspect)
            }
        }

        lastDetectedTime = now

        // --- Stage 4: 静止狙い時のマルチフレーム平均化 ---
        let outOrigin: CGPoint
        let outDir: CGPoint
        if let prevO = accOrigin, let prevD = accDir {
            let dot = min(1.0, max(-1.0, prevD.x * found.dir.x + prevD.y * found.dir.y))
            let angleDiff = acos(dot)
            let originDiff = hypot(prevO.x - found.origin.x, prevO.y - found.origin.y)

            if angleDiff < 0.0113 && originDiff < 0.025 {
                stableFrames = min(stableFrames + 1, 12)
                let k = 1.0 / CGFloat(stableFrames)
                outOrigin = CGPoint(
                    x: prevO.x * (1 - k) + found.origin.x * k,
                    y: prevO.y * (1 - k) + found.origin.y * k
                )
                let nx = prevD.x * (1 - k) + found.dir.x * k
                let ny = prevD.y * (1 - k) + found.dir.y * k
                let nLen = max(1e-5, hypot(nx, ny))
                outDir = CGPoint(x: nx / nLen, y: ny / nLen)
            } else {
                stableFrames = 1
                outOrigin = found.origin
                outDir = found.dir
            }
        } else {
            stableFrames = 1
            outOrigin = found.origin
            outDir = found.dir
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

    private func evaluateCandidate(
        primaryIdx: Int,
        allClusters: [[(Int, Int)]],
        mode: ShotType,
        minX: Int, maxX: Int, minY: Int, maxY: Int,
        boardPxW: CGFloat, boardPxH: CGFloat,
        ballRadiusPx: Float,
        step: Int, curW: Int, curH: Int,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) -> ArrowCandidateResult? {
        let primaryCells = allClusters[primaryIdx]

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

        // 敵に遮られて分断された同一直線上の矢印パーツを結合
        var mergedCells = primaryCells
        let mergePerpLimit = max(32.0, Float(boardPxW * 0.085))
        let mergeLongPad = Float(boardPxH * 0.65)

        for (idx, cells) in allClusters.enumerated() where idx != primaryIdx {
            var ox: Float = 0, oy: Float = 0
            for (gx, gy) in cells {
                ox += Float(minX + gx * step)
                oy += Float(minY + gy * step)
            }
            ox /= Float(cells.count)
            oy /= Float(cells.count)

            let rx = ox - pMeanX
            let ry = oy - pMeanY
            let perp = abs(-rx * pDy + ry * pDx)
            let proj = rx * pDx + ry * pDy
            if perp <= mergePerpLimit && proj >= (pMinU - mergeLongPad) && proj <= (pMaxU + mergeLongPad) {
                mergedCells.append(contentsOf: cells)
            }
        }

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
        let corridorLimit = max(44.0, Float(boardPxW * 0.125))

        var xs: [Float] = []
        var ys: [Float] = []
        var tipScores: [Float] = []
        var tipCoreCount = 0
        xs.reserveCapacity(6000)
        ys.reserveCapacity(6000)
        tipScores.reserveCapacity(6000)

        let tipCoreThreshold: Float = (mode == .reflect) ? 0.50 : 0.68

        for y in roiMinY...roiMaxY {
            let gy = min(curH - 1, max(0, (y - minY) / step))
            for x in roiMinX...roiMaxX {
                let rx = Float(x) - pMeanX
                let ry = Float(y) - pMeanY
                if abs(-rx * pDy + ry * pDx) > corridorLimit { continue }

                let gx = min(curW - 1, max(0, (x - minX) / step))
                let bgIdx = (gy * curW + gx) * 3
                let (r, g, b) = readRGB(x, y)
                let diff = abs(r - Int(bgGrid[bgIdx])) +
                           abs(g - Int(bgGrid[bgIdx + 1])) +
                           abs(b - Int(bgGrid[bgIdx + 2]))
                if diff > 28, let ts = tipScoreForMode(r: Float(r), g: Float(g), b: Float(b), mode: mode, strict: false) {
                    xs.append(Float(x))
                    ys.append(Float(y))
                    tipScores.append(ts)
                    if ts >= tipCoreThreshold { tipCoreCount += 1 }
                }
            }
        }

        guard xs.count >= 130 else { return nil }
        // 矢印本来の先端色（反射なら純赤、貫通なら純青）が最低15%以上含まれていることを要求
        guard Float(tipCoreCount) / Float(xs.count) >= 0.15 else { return nil }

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
        guard lambda1 / lambda2 >= 2.8 else { return nil }

        let initAngle = 0.5 * atan2(2 * sxy, sxx - syy)
        var dx = cos(initAngle)
        var dy = sin(initAngle)

        // 壁ギミック除外：左右壁ギリギリ4.5%に張り付いた縦向きの発光体（ダメージウォール・氷の炎）を除外
        let edgeMargin = Float(boardPxW * 0.045)
        if (meanX - Float(minX) < edgeMargin || Float(maxX) - meanX < edgeMargin) && abs(dx) < 0.22 {
            return nil
        }

        let initData = buildSlices(xs: xs, ys: ys, tipScores: tipScores, meanX: meanX, meanY: meanY, dx: dx, dy: dy)
        let uLen = initData.maxU - initData.minU
        guard initData.slices.count >= 6, uLen >= Float(boardPxW * 0.13) else { return nil }

        let sortedW = initData.slices.map { $0.w }.sorted()
        let medW = sortedW[sortedW.count / 2]
        let p90W = sortedW[min(sortedW.count - 1, Int(Float(sortedW.count) * 0.90))]
        guard medW >= 4.0, p90W <= Float(boardPxW * 0.28) else { return nil }

        // --- 先端 vs 尻尾の正確な向き判定（180°反転バグを完全解消） ---
        // 1. 色グラデーション（反射:赤ほど高値・黄ほど低値 / 貫通:青ほど高値・緑黄ほど低値）
        let lowCut = initData.minU + uLen * 0.35
        let highCut = initData.maxU - uLen * 0.35
        var lowTipSum: Float = 0, highTipSum: Float = 0
        var lowCnt = 0, highCnt = 0

        // 2. 両端15%の細さ比較（モンストの矢印は先端側が針のように細く尖る）
        let lowEndCut = initData.minU + uLen * 0.16
        let highEndCut = initData.maxU - uLen * 0.16
        var lowEndWSum: Float = 0, highEndWSum: Float = 0
        var lowEndCnt = 0, highEndCnt = 0

        for s in initData.slices {
            if s.u <= lowCut { lowTipSum += s.meanTip; lowCnt += 1 }
            else if s.u >= highCut { highTipSum += s.meanTip; highCnt += 1 }

            if s.u <= lowEndCut { lowEndWSum += s.w; lowEndCnt += 1 }
            else if s.u >= highEndCut { highEndWSum += s.w; highEndCnt += 1 }
        }

        var hasClearColorGradient = false
        var shouldFlip = false
        if lowCnt >= 2 && highCnt >= 2 {
            let lowTip = lowTipSum / Float(lowCnt)
            let highTip = highTipSum / Float(highCnt)
            if abs(highTip - lowTip) >= 0.032 {
                hasClearColorGradient = true
                // tipScoreが高い側（反射=赤、貫通=青）が必ず先端(+u)
                shouldFlip = (lowTip > highTip)
            } else if lowEndCnt >= 1 && highEndCnt >= 1 {
                let lowEndW = lowEndWSum / Float(lowEndCnt)
                let highEndW = highEndWSum / Float(highEndCnt)
                // 単色時：先端の方が細く尖っている（幅が狭い側が先端）
                shouldFlip = (lowEndW < highEndW)
            }
        }

        if shouldFlip {
            dx = -dx
            dy = -dy
        }

        let finalData = shouldFlip
            ? buildSlices(xs: xs, ys: ys, tipScores: tipScores, meanX: meanX, meanY: meanY, dx: dx, dy: dy)
            : initData

        // --- シャフト本体の断面中点から中心線を対称Huber-IRLSで精密フィット ---
        let allCoreSlices = finalData.slices.filter {
            $0.u >= finalData.minU + uLen * 0.06 && $0.u <= finalData.maxU - uLen * 0.06
        }
        guard allCoreSlices.count >= 5 else { return nil }

        let coreMedW = allCoreSlices.map { $0.w }.sorted()[allCoreSlices.count / 2]
        let shaftSlices = allCoreSlices.filter { $0.w <= coreMedW * 1.35 && $0.w >= coreMedW * 0.40 }
        let fitSlices = shaftSlices.count >= 5 ? shaftSlices : allCoreSlices

        let us = fitSlices.map { $0.u }
        let mids = fitSlices.map { ($0.vMin + $0.vMax) * 0.5 }
        guard let midFit = fitSymmetricIRLS(us: us, vs: mids) else { return nil }

        var sqErrSum: Float = 0
        for i in 0..<fitSlices.count {
            let pred = midFit.slope * (us[i] - midFit.meanU) + midFit.intercept
            let e = mids[i] - pred
            sqErrSum += e * e
        }
        let rmsErr = sqrt(sqErrSum / Float(fitSlices.count))
        guard rmsErr <= max(9.0, Float(boardPxW * 0.028)) else { return nil }

        let avgFill = fitSlices.reduce(0) { $0 + $1.fill } / Float(fitSlices.count)
        guard avgFill >= 0.34 else { return nil }

        let newX = dx - midFit.slope * dy
        let newY = dy + midFit.slope * dx
        let nLen = max(1e-5, hypot(newX, newY))
        let refinedDx = newX / nLen
        let refinedDy = newY / nLen
        let linePointX = meanX + midFit.meanU * dx - midFit.intercept * dy
        let linePointY = meanY + midFit.meanU * dy + midFit.intercept * dx

        // 矢印の中心線上で後端(minTailProj)・先端(maxTipProj)を算出
        var minTailProj: Float = .greatestFiniteMagnitude
        var maxTipProj: Float = -.greatestFiniteMagnitude
        let tailPerpLimit = max(22.0, Float(boardPxW * 0.090))
        for i in 0..<xs.count {
            let rx = xs[i] - linePointX
            let ry = ys[i] - linePointY
            let perp = abs(-rx * refinedDy + ry * refinedDx)
            if perp <= tailPerpLimit {
                let proj = rx * refinedDx + ry * refinedDy
                if proj < minTailProj { minTailProj = proj }
                if proj > maxTipProj { maxTipProj = proj }
            }
        }
        if minTailProj == .greatestFiniteMagnitude { minTailProj = finalData.minU }
        if maxTipProj == -.greatestFiniteMagnitude { maxTipProj = finalData.maxU }

        // 矢印の幅が最大になる位置（矢じりの羽付近）を参考に、必ず第1壁の手前・中心線上の点を始点にする
        // （同一直線上の点であれば、1壁目以降のすべての反射座標はキャラ中心発射と完全に一致する）
        var headU = finalData.minU + uLen * 0.55
        var bestSmoothW: Float = 0
        let sc = finalData.slices.count
        for i in 0..<sc {
            let s = finalData.slices[i]
            if s.u < finalData.minU + uLen * 0.15 || s.u > finalData.maxU - uLen * 0.15 { continue }
            var wSum = s.w
            var wCnt: Float = 1
            if i > 0 { wSum += finalData.slices[i - 1].w; wCnt += 1 }
            if i + 1 < sc { wSum += finalData.slices[i + 1].w; wCnt += 1 }
            let sw = wSum / wCnt
            if sw > bestSmoothW {
                bestSmoothW = sw
                headU = s.u
            }
        }
        let headPxX = meanX + headU * dx
        let headPxY = meanY + headU * dy
        let headProj = (headPxX - linePointX) * refinedDx + (headPxY - linePointY) * refinedDy

        let span = max(1.0, maxTipProj - minTailProj)
        let backAnchor = minTailProj + span * 0.18
        let nearHead = headProj - ballRadiusPx * 1.4
        let originProj = min(max(backAnchor, nearHead), maxTipProj - ballRadiusPx * 1.2)

        let originPxX = linePointX + originProj * refinedDx
        let originPxY = linePointY + originProj * refinedDy

        let normX = (CGFloat(originPxX) - CGFloat(minX)) / boardPxW
        let normY = (CGFloat(originPxY) - CGFloat(minY)) / boardPxH

        let gradientBonus: Float = hasClearColorGradient ? 1.8 : 1.0
        let score = (uLen * avgFill * gradientBonus) / (1.0 + rmsErr)

        return ArrowCandidateResult(
            origin: CGPoint(x: normX, y: normY),
            dir: CGPoint(x: CGFloat(refinedDx), y: CGFloat(refinedDy)),
            score: score
        )
    }

    private func updateBackgroundAndNoise(curGrid: [UInt8], cellDiffs: [Int]) {
        for i in 0..<bgGrid.count {
            bgGrid[i] = UInt8((Int(bgGrid[i]) * 4 + Int(curGrid[i])) / 5)
        }
        for c in 0..<bgNoise.count {
            let perChan = min(255, cellDiffs[c] / 3)
            let prev = Int(bgNoise[c])
            if perChan > prev {
                bgNoise[c] = UInt8(min(255, (prev * 3 + perChan * 2) / 5))
            } else {
                bgNoise[c] = UInt8((prev * 19 + perChan) / 20)
            }
        }
    }

    private func buildSlices(
        xs: [Float], ys: [Float], tipScores: [Float],
        meanX: Float, meanY: Float,
        dx: Float, dy: Float
    ) -> (minU: Float, maxU: Float, slices: [(u: Float, vMin: Float, vMax: Float, w: Float, fill: Float, meanTip: Float)]) {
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
        var tSum = [Float](repeating: 0, count: numBins)
        var vCnt = [Int](repeating: 0, count: numBins)

        for i in 0..<xs.count {
            let rx = xs[i] - meanX
            let ry = ys[i] - meanY
            let u = rx * dx + ry * dy
            let v = -rx * dy + ry * dx
            let bin = min(numBins - 1, max(0, Int((u - minU) / sliceWidth)))
            if v < vMin[bin] { vMin[bin] = v }
            if v > vMax[bin] { vMax[bin] = v }
            tSum[bin] += tipScores[i]
            vCnt[bin] += 1
        }

        var slices: [(u: Float, vMin: Float, vMax: Float, w: Float, fill: Float, meanTip: Float)] = []
        slices.reserveCapacity(numBins)
        for b in 0..<numBins where vCnt[b] >= 3 {
            let w = vMax[b] - vMin[b]
            if w > 1.0 {
                let uMid = minU + (Float(b) + 0.5) * sliceWidth
                let area = max(1.0, (w + 1.0) * sliceWidth)
                let fill = min(1.0, Float(vCnt[b]) / area)
                slices.append((u: uMid, vMin: vMin[b], vMax: vMax[b], w: w, fill: fill, meanTip: tSum[b] / Float(vCnt[b])))
            }
        }
        return (minU, maxU, slices)
    }

    private func fitSymmetricIRLS(us: [Float], vs: [Float]) -> (slope: Float, intercept: Float, meanU: Float)? {
        let n = us.count
        guard n >= 4 else { return nil }
        let meanU = us.reduce(0, +) / Float(n)
        var weights = [Float](repeating: 1.0, count: n)
        var slope: Float = 0
        var intercept: Float = 0

        for _ in 0..<5 {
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

    private func resetTracking() {
        pendingDir = nil
        confirmCount = 0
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

    /// 選択中の撃種カラーのみを通過させ、「先端側ほど高くなるスコア(0.0~1.0)」を返す
    private func tipScoreForMode(r: Float, g: Float, b: Float, mode: ShotType, strict: Bool) -> Float? {
        let maxV = max(r, max(g, b))
        let minV = min(r, min(g, b))
        guard maxV >= (strict ? 168 : 130) else { return nil }
        let delta = maxV - minV
        guard delta > 1 else { return nil }
        let sat = delta / maxV

        switch mode {
        case .reflect:
            // 反射：赤・橙・黄のみ許可（青い壁の炎・重力バリア・PiPピンクを完全除外）
            guard r == maxV,
                  sat >= (strict ? 0.50 : 0.36),
                  (r - b) >= (strict ? 85 : 55),
                  g >= b - 12 else {
                return nil
            }
            // 純赤(先端)ほどG/Rが小さくスコア高、黄橙(尻尾)ほどG/Rが大きくスコア低
            return max(0, min(1.0, 1.0 - (g / max(1.0, r))))

        case .pierce:
            // 貫通：青・水色・緑・黄緑のみ許可（赤い敵数字・赤い炎を完全除外）
            var hue: Float = 0
            if maxV == r { hue = 60 * fmod((g - b) / delta, 6) }
            else if maxV == g { hue = 60 * ((b - r) / delta + 2) }
            else { hue = 60 * ((r - g) / delta + 4) }
            if hue < 0 { hue += 360 }

            if hue >= 198 && hue <= 245 {
                guard sat >= (strict ? 0.50 : 0.36),
                      (b - r) >= (strict ? 80 : 50),
                      r <= (strict ? 140 : 165) else { return nil }
                return min(1.0, hue / 245.0)
            }
            if hue >= 172 && hue < 198 {
                guard sat >= (strict ? 0.58 : 0.44),
                      r <= (strict ? 115 : 140),
                      (b - r) >= (strict ? 90 : 60) else { return nil }
                return hue / 245.0
            }
            if hue >= 52 && hue < 172 {
                guard sat >= (strict ? 0.40 : 0.30),
                      (g - minV) >= (strict ? 50 : 32) else { return nil }
                return hue / 245.0
            }
            return nil
        }
    }
}
