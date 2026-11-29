import ReplayKit
import CoreMedia
import CoreVideo
import CoreGraphics
import QuartzCore

class SampleHandler: RPBroadcastSampleHandler {

    private var lastAnalyzedTime: CFTimeInterval = 0
    private var lastSentTime: CFTimeInterval = 0
    private var lastAllyScanTime: CFTimeInterval = 0
    private var lastDetectedTime: CFTimeInterval = 0
    private let calLock = NSLock()
    private var calibration: BoardCalibration = AppGroupStore.loadCalibration()
    private let calReceiver = LocalUDPReceiver()

    private var bgGrid: [UInt8] = []
    private var bgNoise: [UInt8] = []
    private var gridW = 0
    private var gridH = 0

    // HUD手番スロット（補助スコア用）
    private var hudSlotScores: [Float] = [0, 0, 0, 0]
    private var activeSlot: Int = 0 // 0:未特定, 1:1st, 2:2nd, 3:3rd, 4:4th

    // 待機中に捕捉・維持する盤面の味方キャラ候補（最大4体）
    private struct TrackedAlly {
        var cx: Float             // 実ピクセルX（キャラ中心）
        var cy: Float             // 実ピクセルY（キャラ中心）
        var normX: CGFloat
        var normY: CGFloat
        var digitScores: [Float]  // [1st, 2nd, 3rd, 4th] の一致度
        var auraScore: Float      // 足元白金リング・脈動強度 (0~1)
        var lastSeen: CFTimeInterval
    }

    private var trackedAllies: [TrackedAlly] = []
    private var standbyOrigin: CGPoint?
    private var standbyOriginPx: CGPoint?

    // 矢印の回転軸（ピボット交点）算出用（同一ターン中は指を離しても保持）
    private struct ArrowLineObs {
        let nx: Float // 法線X (-dy)
        let ny: Float // 法線Y (dx)
        let c: Float  // nx*px + ny*py
        let dx: Float
        let dy: Float
    }
    private var pivotLines: [ArrowLineObs] = []
    private var lockedPivotPx: CGPoint?
    private var initialAnchorPx: CGPoint? // 引っ張り始めの短い矢印位置

    // 矢印トラッキング＆静止平均化
    private var pendingDir: CGPoint?
    private var confirmCount: Int = 0
    private var accOrigin: CGPoint?
    private var accDir: CGPoint?
    private var stableFrames: Int = 0

    private struct ArrowCandidateResult {
        let origin: CGPoint
        let dir: CGPoint
        let score: Float
        let lockMode: Int // 0:推定, 1:キャラ識別, 2:回転軸ピボット完全ロック
        let linePointX: Float
        let linePointY: Float
        let dx: Float
        let dy: Float
        let headProj: Float
        let minTailProj: Float
        let maxTipProj: Float
    }

    private struct ColorSample {
        let hueProg: Float
        let sat: Float
        let isRedSide: Bool
        let isBlueSide: Bool
    }

    // 8x10 の「1」「2」「3」「4」軽量テンプレート
    private static let digitTemplates: [[Float]] = [
        // 1
        [
            0,0,0,1,1,0,0,0,
            0,0,1,1,1,0,0,0,
            0,1,1,1,1,0,0,0,
            0,0,0,1,1,0,0,0,
            0,0,0,1,1,0,0,0,
            0,0,0,1,1,0,0,0,
            0,0,0,1,1,0,0,0,
            0,0,0,1,1,0,0,0,
            0,0,1,1,1,1,0,0,
            0,1,1,1,1,1,1,0
        ],
        // 2
        [
            0,1,1,1,1,1,0,0,
            1,1,1,1,1,1,1,0,
            1,1,0,0,0,1,1,0,
            0,0,0,0,1,1,0,0,
            0,0,0,1,1,0,0,0,
            0,0,1,1,0,0,0,0,
            0,1,1,0,0,0,0,0,
            1,1,1,0,0,0,0,0,
            1,1,1,1,1,1,1,1,
            1,1,1,1,1,1,1,1
        ],
        // 3
        [
            0,1,1,1,1,1,0,0,
            1,1,1,1,1,1,1,0,
            0,0,0,0,0,1,1,0,
            0,0,0,1,1,1,0,0,
            0,0,1,1,1,1,0,0,
            0,0,0,0,1,1,1,0,
            0,0,0,0,0,1,1,1,
            1,1,0,0,0,1,1,1,
            1,1,1,1,1,1,1,0,
            0,1,1,1,1,1,0,0
        ],
        // 4
        [
            0,0,0,0,1,1,0,0,
            0,0,0,1,1,1,0,0,
            0,0,1,1,1,1,0,0,
            0,1,1,0,1,1,0,0,
            1,1,0,0,1,1,0,0,
            1,1,1,1,1,1,1,0,
            1,1,1,1,1,1,1,0,
            0,0,0,0,1,1,0,0,
            0,0,0,0,1,1,0,0,
            0,0,0,0,1,1,0,0
        ]
    ]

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
        let state = detectArrowAndOrigin(from: pixelBuffer, now: now)

        if state.detected || (now - lastSentTime >= 0.20) {
            lastSentTime = now
            AppGroupStore.saveArrow(state)
        }
    }

    private func detectArrowAndOrigin(from pixelBuffer: CVPixelBuffer, now: CFTimeInterval) -> SharedArrowState {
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

        // --- Step 0: 下HUDから手番スロットを補助取得 ---
        updateActiveHudSlot(
            width: width, height: height,
            minX: minX, maxY: maxY, boardPxW: boardPxW,
            readRGB: readRGB
        )

        // --- Stage 1: 粗スキャン＋動的ノイズ抑制付き背景差分 ---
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
            clearTurnState()
            resetAllTracking()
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
                if diff > dynThreshold && sampleArrowColor(r: Float(r), g: Float(g), b: Float(b), strict: true) != nil {
                    arrowMask[cell] = 1
                    candidateCount += 1
                }
            }
        }

        // ショット発射・敵行動・ステージ遷移など盤面全体が大きく動いたらターン状態をリセット
        let changedFrac = Float(totalChanged) / Float(totalCells)
        if changedFrac > 0.34 {
            bgGrid = curGrid
            bgNoise = [UInt8](repeating: 0, count: totalCells)
            clearTurnState()
            resetAllTracking()
            return emptyState(aspect: boardAspect)
        }

        // --- Stage 2: 連結クラスタ抽出（上位6候補を厳格検証） ---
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

        for primaryIdx in sortedIndices.prefix(6) {
            let primary = allClusters[primaryIdx]
            if primary.count < 10 { break }

            if let res = evaluateCandidate(
                primaryIdx: primaryIdx,
                allClusters: allClusters,
                minX: minX, maxX: maxX, minY: minY, maxY: maxY,
                boardPxW: boardPxW, boardPxH: boardPxH,
                ballRadiusPx: ballRadiusPx,
                step: step, curW: curW, curH: curH,
                cal: cal,
                now: now,
                readRGB: readRGB
            ) {
                if bestResult == nil || res.score > bestResult!.score {
                    bestResult = res
                }
            }
        }

        // 矢印未検出時の処理：背景学習＋味方4体位置の記憶（ピボットは同一ターン中保持）
        guard let found = bestResult else {
            let likelyAiming = (candidateCount >= 22) || ((now - lastDetectedTime) < 0.35)
            if !likelyAiming {
                updateBackgroundAndNoise(curGrid: curGrid, cellDiffs: cellDiffs)
                // 弾き動作などで非矢印の変化が大きい場合はピボットを解除
                if changedFrac > 0.14 && (now - lastDetectedTime) > 0.6 {
                    resetPivot()
                }
                if now - lastAllyScanTime >= 0.25 {
                    lastAllyScanTime = now
                    refreshTrackedAllies(
                        minX: minX, maxX: maxX, minY: minY, maxY: maxY,
                        boardPxW: boardPxW, boardPxH: boardPxH,
                        ballRadiusPx: ballRadiusPx,
                        step: step, curW: curW, curH: curH,
                        now: now,
                        readRGB: readRGB
                    )
                }
            }
            resetAllTracking()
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

        // 引っ張り開始直後（短い矢印）の位置を初期アンカーとして記録
        let arrowLen = found.maxTipProj - found.minTailProj
        if initialAnchorPx == nil && arrowLen <= Float(boardPxW * 0.45) {
            let ax = found.linePointX + found.headProj * found.dx
            let ay = found.linePointY + found.headProj * found.dy
            initialAnchorPx = CGPoint(x: CGFloat(ax), y: CGFloat(ay))
        }

        // --- Stage 4: 【最優先】矢印の回転軸（最小二乗ピボット交点）ソルバー ---
        // 角度を6°以上動かすだけで、色・表記・HUDに頼らず数学的にキャラ中心を一意確定
        updateRotationPivot(
            linePointX: found.linePointX,
            linePointY: found.linePointY,
            dx: found.dx,
            dy: found.dy,
            headProj: found.headProj,
            minTailProj: found.minTailProj,
            maxTipProj: found.maxTipProj,
            minX: minX, maxX: maxX, minY: minY, maxY: maxY,
            ballRadiusPx: ballRadiusPx
        )

        var resolvedOrigin = found.origin
        var resolvedLockMode = found.lockMode

        if let pivot = lockedPivotPx {
            let rx = Float(pivot.x) - found.linePointX
            let ry = Float(pivot.y) - found.linePointY
            let perp = abs(-rx * found.dy + ry * found.dx)
            let proj = rx * found.dx + ry * found.dy

            // ピボット点が現在の矢印中心線上（誤差0.85R以内）にあれば無条件で完全ロック採用
            if perp <= ballRadiusPx * 0.85 &&
               abs(proj - found.headProj) <= ballRadiusPx * 4.5 {
                let ox = Float(pivot.x)
                let oy = Float(pivot.y)
                resolvedOrigin = CGPoint(
                    x: (CGFloat(ox) - CGFloat(minX)) / boardPxW,
                    y: (CGFloat(oy) - CGFloat(minY)) / boardPxH
                )
                resolvedLockMode = 2
                // 待機中マーカーもピボット位置へ同期
                standbyOriginPx = pivot
                standbyOrigin = resolvedOrigin
            } else if perp > ballRadiusPx * 2.2 {
                // 別キャラへ切り替わった場合はピボットをリセット
                resetPivot()
            }
        }

        // --- Stage 5: 静止狙い時のマルチフレーム平均化 ---
        let outOrigin: CGPoint
        let outDir: CGPoint
        if let prevO = accOrigin, let prevD = accDir {
            let dot = min(1.0, max(-1.0, prevD.x * found.dir.x + prevD.y * found.dir.y))
            let angleDiff = acos(dot)
            let originDiff = hypot(prevO.x - resolvedOrigin.x, prevO.y - resolvedOrigin.y)

            if angleDiff < 0.0113 && originDiff < 0.022 {
                stableFrames = min(stableFrames + 1, 12)
                let k = 1.0 / CGFloat(stableFrames)
                outOrigin = CGPoint(
                    x: prevO.x * (1 - k) + resolvedOrigin.x * k,
                    y: prevO.y * (1 - k) + resolvedOrigin.y * k
                )
                let nx = prevD.x * (1 - k) + found.dir.x * k
                let ny = prevD.y * (1 - k) + found.dir.y * k
                let nLen = max(1e-5, hypot(nx, ny))
                outDir = CGPoint(x: nx / nLen, y: ny / nLen)
            } else {
                stableFrames = 1
                outOrigin = resolvedOrigin
                outDir = found.dir
            }
        } else {
            stableFrames = 1
            outOrigin = resolvedOrigin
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
            timestamp: Date().timeIntervalSince1970,
            activeSlot: activeSlot,
            lockMode: resolvedLockMode,
            standbyX: standbyOrigin?.x ?? -1,
            standbyY: standbyOrigin?.y ?? -1
        )
    }

    // MARK: - 1. 矢印の回転軸（最小二乗ピボット交点）ソルバー

    private func updateRotationPivot(
        linePointX: Float, linePointY: Float,
        dx: Float, dy: Float,
        headProj: Float, minTailProj: Float, maxTipProj: Float,
        minX: Int, maxX: Int, minY: Int, maxY: Int,
        ballRadiusPx: Float
    ) {
        let nx = -dy
        let ny = dx
        let c = nx * linePointX + ny * linePointY
        let obs = ArrowLineObs(nx: nx, ny: ny, c: c, dx: dx, dy: dy)

        // 直前の観測線と約2度以上角度が違うときだけサンプルを追加
        if let last = pivotLines.last {
            let dot = min(1.0, max(-1.0, last.dx * dx + last.dy * dy))
            if acos(dot) < 0.035 { return }
        }

        pivotLines.append(obs)
        if pivotLines.count > 20 {
            pivotLines.removeFirst()
        }
        guard pivotLines.count >= 3 else { return }

        var a: Float = 0, b: Float = 0, cMat: Float = 0
        var dVec: Float = 0, eVec: Float = 0
        for l in pivotLines {
            a += l.nx * l.nx
            b += l.nx * l.ny
            cMat += l.ny * l.ny
            dVec += l.nx * l.c
            eVec += l.ny * l.c
        }

        let det = a * cMat - b * b
        let trace = a + cMat
        // 角度スパンが約6度以上開いていれば安定して交点を算出可能
        guard trace > 1e-4, det > 0.0028 * trace * trace else { return }

        let px = (cMat * dVec - b * eVec) / det
        let py = (a * eVec - b * dVec) / det

        // 盤面内チェック
        let margin = ballRadiusPx * 0.4
        guard px >= Float(minX) - margin && px <= Float(maxX) + margin &&
              py >= Float(minY) - margin && py <= Float(maxY) + margin else { return }

        // 全観測線からの距離RMS誤差が小さい（1点を中心に回転している）か検証
        var sqErr: Float = 0
        for l in pivotLines {
            let err = l.nx * px + l.ny * py - l.c
            sqErr += err * err
        }
        let rms = sqrt(sqErr / Float(pivotLines.count))
        guard rms <= max(8.0, ballRadiusPx * 0.45) else {
            if pivotLines.count > 5 {
                pivotLines = Array(pivotLines.suffix(3))
            }
            return
        }

        // 交点が矢印の羽（headProj）から妥当な距離内にあることを確認（尻尾側遠くの交点を弾く）
        let proj = (px - linePointX) * dx + (py - linePointY) * dy
        guard abs(proj - headProj) <= ballRadiusPx * 4.5,
              proj >= minTailProj - ballRadiusPx * 1.5,
              proj <= maxTipProj + ballRadiusPx * 1.5 else { return }

        if let prev = lockedPivotPx {
            let dist = hypot(Float(prev.x) - px, Float(prev.y) - py)
            if dist <= ballRadiusPx * 1.2 {
                lockedPivotPx = CGPoint(x: prev.x * 0.65 + CGFloat(px) * 0.35,
                                        y: prev.y * 0.65 + CGFloat(py) * 0.35)
            } else {
                lockedPivotPx = CGPoint(x: CGFloat(px), y: CGFloat(py))
            }
        } else {
            lockedPivotPx = CGPoint(x: CGFloat(px), y: CGFloat(py))
        }
    }

    private func resetPivot() {
        pivotLines.removeAll(keepingCapacity: true)
        lockedPivotPx = nil
        initialAnchorPx = nil
    }

    private func clearTurnState() {
        trackedAllies.removeAll()
        standbyOrigin = nil
        standbyOriginPx = nil
        resetPivot()
    }

    // MARK: - 2. 下HUDの手番スロット補助判定

    private func detectHpBarBottomY(
        width: Int, height: Int,
        minX: Int, maxY: Int, boardPxW: CGFloat,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) -> Int {
        let scanY0 = max(0, maxY + Int(boardPxW * 0.015))
        let scanY1 = min(height - 2, maxY + Int(boardPxW * 0.115))
        let scanX0 = max(0, minX + Int(boardPxW * 0.15))
        let scanX1 = min(width - 2, minX + Int(boardPxW * 0.60))
        let xStep = max(4, Int(boardPxW) / 90)
        guard scanY1 > scanY0 + 6, scanX1 > scanX0 + 16 else {
            return maxY + Int(boardPxW * 0.078)
        }

        var lastHpFillY = -1
        var y = scanY0
        while y <= scanY1 {
            var greenCnt = 0
            var totalCnt = 0
            var x = scanX0
            while x <= scanX1 {
                let (r, g, b) = readRGB(x, y)
                let isHpGreen = (g >= 145 && (g - b) >= 75 && r <= 220)
                let isHpLowRed = (r >= 185 && g <= 95 && b <= 90)
                if isHpGreen || isHpLowRed { greenCnt += 1 }
                totalCnt += 1
                x += xStep
            }
            if totalCnt > 0 && Float(greenCnt) / Float(totalCnt) >= 0.22 {
                lastHpFillY = y
            }
            y += 2
        }

        if lastHpFillY > 0 {
            return lastHpFillY + max(4, Int(boardPxW * 0.013))
        }
        return maxY + Int(boardPxW * 0.078)
    }

    private func updateActiveHudSlot(
        width: Int, height: Int,
        minX: Int, maxY: Int, boardPxW: CGFloat,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) {
        let hpBottomY = detectHpBarBottomY(
            width: width, height: height,
            minX: minX, maxY: maxY, boardPxW: boardPxW,
            readRGB: readRGB
        )

        let stripY0 = hpBottomY + max(2, Int(boardPxW * 0.004))
        let stripY1 = hpBottomY + max(7, Int(boardPxW * 0.018))
        let botY0 = hpBottomY + Int(boardPxW * 0.200)
        let botY1 = hpBottomY + Int(boardPxW * 0.232)
        guard stripY0 >= 0, botY1 < height else { return }

        var topGlows = [Float](repeating: 0, count: 4)
        var botGlows = [Float](repeating: 0, count: 4)
        let scanStep = max(2, Int(boardPxW) / 260)

        for s in 0..<4 {
            let xStart = minX + Int(boardPxW * (0.020 + CGFloat(s) * 0.188))
            let xEnd = minX + Int(boardPxW * (0.202 + CGFloat(s) * 0.188))
            guard xStart >= 0, xEnd < width, xEnd > xStart + 10 else { continue }

            let lipX0 = xStart + Int(CGFloat(xEnd - xStart) * 0.36)
            let lipX1 = xEnd - 2
            var wGlowCnt = 0
            var totalCnt = 0

            var x = lipX0
            while x <= lipX1 {
                var y = stripY0
                while y <= stripY1 {
                    let (r, g, b) = readRGB(x, y)
                    let minV = min(r, min(g, b))
                    if minV >= 175 || (r >= 235 && g >= 220 && b >= 130) {
                        wGlowCnt += 1
                    }
                    totalCnt += 1
                    y += scanStep
                }
                x += scanStep
            }

            var bGlowCnt = 0
            var bTotalCnt = 0
            var bx = xStart + 4
            while bx <= xEnd - 4 {
                var by = botY0
                while by <= botY1 {
                    let (r, g, b) = readRGB(bx, by)
                    let minV = min(r, min(g, b))
                    if minV >= 175 || (r >= 232 && g >= 215 && b >= 125) {
                        bGlowCnt += 1
                    }
                    bTotalCnt += 1
                    by += scanStep
                }
                bx += scanStep
            }

            topGlows[s] = totalCnt > 0 ? Float(wGlowCnt) / Float(totalCnt) : 0
            botGlows[s] = bTotalCnt > 0 ? Float(bGlowCnt) / Float(bTotalCnt) : 0
        }

        let medTop = topGlows.sorted()[1]
        let medBot = botGlows.sorted()[1]

        for s in 0..<4 {
            let raw = max(0, topGlows[s] - medTop) * 3.5 + max(0, botGlows[s] - medBot) * 2.5
            hudSlotScores[s] = hudSlotScores[s] * 0.68 + raw * 0.32
        }

        var bestIdx = 0
        var secondScore: Float = 0
        for s in 0..<4 {
            if hudSlotScores[s] > hudSlotScores[bestIdx] {
                secondScore = hudSlotScores[bestIdx]
                bestIdx = s
            } else if s != bestIdx && hudSlotScores[s] > secondScore {
                secondScore = hudSlotScores[s]
            }
        }

        if hudSlotScores[bestIdx] > 0.16 && hudSlotScores[bestIdx] > secondScore * 1.30 {
            let newSlot = bestIdx + 1
            if newSlot != activeSlot {
                activeSlot = newSlot
                resetPivot()
            }
        }
    }

    // MARK: - 3. 盤面の全味方キャラ（1st〜4th）のスキャン＆記憶

    private func refreshTrackedAllies(
        minX: Int, maxX: Int, minY: Int, maxY: Int,
        boardPxW: CGFloat, boardPxH: CGFloat,
        ballRadiusPx: Float,
        step: Int, curW: Int, curH: Int,
        now: CFTimeInterval,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) {
        let fresh = scanBadgesInRect(
            roiMinX: minX, roiMaxX: maxX, roiMinY: minY, roiMaxY: maxY,
            boardMinX: minX, boardMaxX: maxX, boardMinY: minY, boardMaxY: maxY,
            boardPxW: boardPxW, boardPxH: boardPxH,
            ballRadiusPx: ballRadiusPx,
            step: step, curW: curW, curH: curH,
            now: now,
            readRGB: readRGB
        )

        // 既存の味方リストと近傍マージ（一時的にエフェクトで隠れても位置を忘れない）
        for item in fresh {
            if let idx = trackedAllies.firstIndex(where: { hypot($0.cx - item.cx, $0.cy - item.cy) <= ballRadiusPx * 1.1 }) {
                trackedAllies[idx].cx = trackedAllies[idx].cx * 0.5 + item.cx * 0.5
                trackedAllies[idx].cy = trackedAllies[idx].cy * 0.5 + item.cy * 0.5
                trackedAllies[idx].normX = (CGFloat(trackedAllies[idx].cx) - CGFloat(minX)) / boardPxW
                trackedAllies[idx].normY = (CGFloat(trackedAllies[idx].cy) - CGFloat(minY)) / boardPxH
                for d in 0..<4 {
                    trackedAllies[idx].digitScores[d] = trackedAllies[idx].digitScores[d] * 0.5 + item.digitScores[d] * 0.5
                }
                trackedAllies[idx].auraScore = trackedAllies[idx].auraScore * 0.5 + item.auraScore * 0.5
                trackedAllies[idx].lastSeen = now
            } else {
                trackedAllies.append(item)
            }
        }

        // 古い候補を整理し上位6件に絞る
        trackedAllies.removeAll { now - $0.lastSeen > 12.0 }
        if trackedAllies.count > 6 {
            trackedAllies.sort { $0.lastSeen > $1.lastSeen }
            trackedAllies = Array(trackedAllies.prefix(6))
        }

        // ピボット未ロック時の待機中照準円を更新
        if lockedPivotPx == nil {
            if let best = trackedAllies.max(by: { allyStandbyScore($0) < allyStandbyScore($1) }),
               allyStandbyScore(best) >= 1.2 {
                standbyOrigin = CGPoint(x: best.normX, y: best.normY)
                standbyOriginPx = CGPoint(x: CGFloat(best.cx), y: CGFloat(best.cy))
            }
        }
    }

    private func allyStandbyScore(_ ally: TrackedAlly) -> Float {
        let slotScore: Float = (activeSlot >= 1 && activeSlot <= 4) ? ally.digitScores[activeSlot - 1] * 2.5 : 0.4
        return slotScore + ally.auraScore * 2.2
    }

    private func scanBadgesInRect(
        roiMinX: Int, roiMaxX: Int, roiMinY: Int, roiMaxY: Int,
        boardMinX: Int, boardMaxX: Int, boardMinY: Int, boardMaxY: Int,
        boardPxW: CGFloat, boardPxH: CGFloat,
        ballRadiusPx: Float,
        step: Int, curW: Int, curH: Int,
        now: CFTimeInterval,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) -> [TrackedAlly] {
        let bStep = max(2, Int(boardPxW) / 360)
        let x0 = max(boardMinX + 4, roiMinX)
        let x1 = min(boardMaxX - 4, roiMaxX)
        let y0 = max(boardMinY + 4, roiMinY)
        let y1 = min(boardMaxY - 4, roiMaxY)
        guard x1 > x0 + 16, y1 > y0 + 16 else { return [] }

        let gw = (x1 - x0) / bStep + 1
        let gh = (y1 - y0) / bStep + 1
        guard gw > 4, gh > 4, gw * gh <= 260_000 else { return [] }

        var mask = [UInt8](repeating: 0, count: gw * gh)
        let outlineOff = max(2, bStep)

        for gy in 0..<gh {
            let py = y0 + gy * bStep
            for gx in 0..<gw {
                let px = x0 + gx * bStep
                let (r, g, b) = readRGB(px, py)
                guard r >= 125 && (r - g) >= 45 && (r - b) >= 40 else { continue }

                var hasWhiteEdge = false
                let dirs: [(Int, Int)] = [(-outlineOff, 0), (outlineOff, 0), (0, -outlineOff), (0, outlineOff)]
                for (ox, oy) in dirs {
                    let nx = px + ox
                    let ny = py + oy
                    if nx >= boardMinX && nx < boardMaxX && ny >= boardMinY && ny < boardMaxY {
                        let (nr, ng, nb) = readRGB(nx, ny)
                        let nMax = max(nr, max(ng, nb))
                        let nMin = min(nr, min(ng, nb))
                        if nMin >= 165 && (nMax - nMin) <= 75 {
                            hasWhiteEdge = true
                            break
                        }
                    }
                }
                if hasWhiteEdge {
                    mask[gy * gw + gx] = 1
                }
            }
        }

        var dilated = mask
        for gy in 0..<gh {
            let rowOff = gy * gw
            for gx in 0..<gw where mask[rowOff + gx] == 1 {
                for dx in -2...2 {
                    let nx = gx + dx
                    if nx >= 0 && nx < gw { dilated[rowOff + nx] = 1 }
                }
            }
        }

        var visited = [UInt8](repeating: 0, count: gw * gh)
        var queue = [(Int, Int)]()
        queue.reserveCapacity(256)
        var results: [TrackedAlly] = []

        let minW = Float(boardPxW) * 0.056
        let maxW = Float(boardPxW) * 0.160
        let minH = Float(boardPxW) * 0.020
        let maxH = Float(boardPxW) * 0.062

        for gy in 0..<gh {
            for gx in 0..<gw {
                let start = gy * gw + gx
                if dilated[start] == 0 || visited[start] != 0 { continue }

                queue.removeAll(keepingCapacity: true)
                queue.append((gx, gy))
                visited[start] = 1
                var head = 0
                var cMinX = gx, cMaxX = gx, cMinY = gy, cMaxY = gy
                var redXs: [Int] = []

                while head < queue.count {
                    let (cx, cy) = queue[head]
                    head += 1
                    if cx < cMinX { cMinX = cx }
                    if cx > cMaxX { cMaxX = cx }
                    if cy < cMinY { cMinY = cy }
                    if cy > cMaxY { cMaxY = cy }
                    if mask[cy * gw + cx] == 1 { redXs.append(cx) }

                    for dy in -1...1 {
                        let ny = cy + dy
                        if ny < 0 || ny >= gh { continue }
                        for dx in -1...1 {
                            if dx == 0 && dy == 0 { continue }
                            let nx = cx + dx
                            if nx < 0 || nx >= gw { continue }
                            let idx = ny * gw + nx
                            if dilated[idx] == 1 && visited[idx] == 0 {
                                visited[idx] = 1
                                queue.append((nx, ny))
                            }
                        }
                    }
                }

                guard redXs.count >= 8 else { continue }

                let bx0 = x0 + cMinX * bStep
                let bx1 = x0 + cMaxX * bStep
                let by0 = y0 + cMinY * bStep
                let by1 = y0 + cMaxY * bStep
                let bw = Float(bx1 - bx0)
                let bh = Float(by1 - by0)
                guard bw >= minW && bw <= maxW && bh >= minH && bh <= maxH else { continue }

                let aspect = bw / max(1.0, bh)
                guard aspect >= 1.45 && aspect <= 3.30 else { continue }

                // 左半分（数字）と右半分（st/nd/rd/th）の両方に赤文字があるものだけ採用
                let midGX = (cMinX + cMaxX) / 2
                var leftRed = 0, rightRed = 0
                for rx in redXs {
                    if rx <= midGX { leftRed += 1 } else { rightRed += 1 }
                }
                guard leftRed >= 3 && rightRed >= 3 else { continue }

                let badgeMidX = Float(bx0 + bx1) * 0.5
                let badgeMidY = Float(by0 + by1) * 0.5
                let charCenterX = badgeMidX
                let charCenterY = min(Float(boardMaxY) - ballRadiusPx * 0.4, badgeMidY + ballRadiusPx * 0.94)

                let digitScores = classifyBadgeDigit(
                    bx0: bx0, bx1: bx1, by0: by0, by1: by1,
                    readRGB: readRGB
                )

                let aura = computeActiveRingScore(
                    cx: charCenterX, cy: charCenterY, radius: ballRadiusPx,
                    boardMinX: boardMinX, boardMaxX: boardMaxX,
                    boardMinY: boardMinY, boardMaxY: boardMaxY,
                    step: step, curW: curW, curH: curH,
                    readRGB: readRGB
                )

                let normX = min(max((CGFloat(charCenterX) - CGFloat(boardMinX)) / boardPxW, 0.01), 0.99)
                let normY = min(max((CGFloat(charCenterY) - CGFloat(boardMinY)) / boardPxH, 0.01), 0.99)

                results.append(TrackedAlly(
                    cx: charCenterX, cy: charCenterY,
                    normX: normX, normY: normY,
                    digitScores: digitScores,
                    auraScore: aura,
                    lastSeen: now
                ))
            }
        }
        return results
    }

    private func classifyBadgeDigit(
        bx0: Int, bx1: Int, by0: Int, by1: Int,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) -> [Float] {
        let bw = bx1 - bx0
        let bh = by1 - by0
        guard bw >= 12, bh >= 6 else { return [0.25, 0.25, 0.25, 0.25] }

        let dx0 = bx0
        let dx1 = bx0 + Int(Float(bw) * 0.44)

        var rMinX = dx1, rMaxX = dx0, rMinY = by1, rMaxY = by0
        var found = false
        for y in by0...by1 {
            for x in dx0...dx1 {
                let (r, g, b) = readRGB(x, y)
                if r >= 120 && (r - g) >= 38 && (r - b) >= 32 {
                    if x < rMinX { rMinX = x }
                    if x > rMaxX { rMaxX = x }
                    if y < rMinY { rMinY = y }
                    if y > rMaxY { rMaxY = y }
                    found = true
                }
            }
        }
        guard found, (rMaxY - rMinY) >= 5, (rMaxX - rMinX) >= 2 else {
            return [0.25, 0.25, 0.25, 0.25]
        }

        let dw = Float(rMaxX - rMinX + 1)
        let dh = Float(rMaxY - rMinY + 1)
        let digitAspect = dw / max(1.0, dh)

        var grid = [Float](repeating: 0, count: 80)
        for gy in 0..<10 {
            let py = min(max(rMinY + Int((Float(gy) + 0.5) / 10.0 * dh), rMinY), rMaxY)
            for gx in 0..<8 {
                let px = min(max(rMinX + Int((Float(gx) + 0.5) / 8.0 * dw), rMinX), rMaxX)
                let (r, g, b) = readRGB(px, py)
                grid[gy * 8 + gx] = (r >= 120 && (r - g) >= 38 && (r - b) >= 32) ? 1.0 : 0.0
            }
        }

        var scores = [Float](repeating: 0, count: 4)
        for d in 0..<4 {
            let tmpl = SampleHandler.digitTemplates[d]
            var match: Float = 0
            for i in 0..<80 {
                match += (grid[i] == tmpl[i]) ? 1.0 : 0.0
            }
            var s = match / 80.0
            if d == 0 {
                s += (digitAspect < 0.54) ? 0.22 : -0.12
            } else {
                s += (digitAspect >= 0.52) ? 0.06 : -0.14
            }
            scores[d] = min(max(s, 0), 1.0)
        }
        return scores
    }

    private func computeActiveRingScore(
        cx: Float, cy: Float, radius: Float,
        boardMinX: Int, boardMaxX: Int,
        boardMinY: Int, boardMaxY: Int,
        step: Int, curW: Int, curH: Int,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) -> Float {
        var glowHits = 0
        var glowSamples = 0
        let sampleRadii: [Float] = [radius * 1.05, radius * 1.25]
        for rRing in sampleRadii {
            for k in 0..<24 {
                let ang = Float(k) * (.pi * 2.0 / 24.0)
                let px = Int(cx + cos(ang) * rRing)
                let py = Int(cy + sin(ang) * rRing)
                if px >= boardMinX && px < boardMaxX && py >= boardMinY && py < boardMaxY {
                    let (r, g, b) = readRGB(px, py)
                    let minV = min(r, min(g, b))
                    let isGoldWhiteGlow = (minV >= 165) || (r >= 215 && g >= 195 && b >= 115 && (r - b) <= 125)
                    if isGoldWhiteGlow { glowHits += 1 }
                    glowSamples += 1
                }
            }
        }
        let directGlow = glowSamples > 0 ? min(1.0, (Float(glowHits) / Float(glowSamples)) / 0.45) : 0

        var pulse: Float = 0
        if !bgNoise.isEmpty {
            let rIn = radius * 0.80
            let rOut = radius * 1.38
            let gCx = (cx - Float(boardMinX)) / Float(step)
            let gCy = (cy - Float(boardMinY)) / Float(step)
            let gR = Int(ceil(rOut / Float(step)))

            var sum: Float = 0
            var cnt = 0
            for dy in -gR...gR {
                let gy = Int(gCy) + dy
                if gy < 0 || gy >= curH { continue }
                for dx in -gR...gR {
                    let gx = Int(gCx) + dx
                    if gx < 0 || gx >= curW { continue }
                    let dist = hypot(Float(dx * step), Float(dy * step))
                    if dist >= rIn && dist <= rOut {
                        sum += Float(bgNoise[gy * curW + gx])
                        cnt += 1
                    }
                }
            }
            if cnt > 0 { pulse = min(1.0, (sum / Float(cnt)) / 24.0) }
        }
        return min(1.0, directGlow * 0.65 + pulse * 0.45)
    }

    // MARK: - 4. 矢印検出＋「矢じりの羽位置」基準の始点特定

    private func evaluateCandidate(
        primaryIdx: Int,
        allClusters: [[(Int, Int)]],
        minX: Int, maxX: Int, minY: Int, maxY: Int,
        boardPxW: CGFloat, boardPxH: CGFloat,
        ballRadiusPx: Float,
        step: Int, curW: Int, curH: Int,
        cal: BoardCalibration,
        now: CFTimeInterval,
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

        // 敵で分断された同一直線パーツを結合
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
        var hs: [Float] = []
        var sats: [Float] = []
        var redCount = 0
        var blueCount = 0
        xs.reserveCapacity(6000)
        ys.reserveCapacity(6000)
        hs.reserveCapacity(6000)
        sats.reserveCapacity(6000)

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
                if diff > 28, let sample = sampleArrowColor(r: Float(r), g: Float(g), b: Float(b), strict: false) {
                    xs.append(Float(x))
                    ys.append(Float(y))
                    hs.append(sample.hueProg)
                    sats.append(sample.sat)
                    if sample.isRedSide { redCount += 1 }
                    if sample.isBlueSide { blueCount += 1 }
                }
            }
        }

        guard xs.count >= 130 else { return nil }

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

        let initData = buildSlices(xs: xs, ys: ys, hs: hs, sats: sats, meanX: meanX, meanY: meanY, dx: dx, dy: dy)
        let uLen = initData.maxU - initData.minU
        guard initData.slices.count >= 6, uLen >= Float(boardPxW * 0.12) else { return nil }

        let sortedW = initData.slices.map { $0.w }.sorted()
        let medW = sortedW[sortedW.count / 2]
        let p90W = sortedW[min(sortedW.count - 1, Int(Float(sortedW.count) * 0.90))]
        guard medW >= 4.0, p90W <= Float(boardPxW * 0.28) else { return nil }

        // 向き判定：色グラデーション（反射:赤が先端・黄が尻尾 / 貫通:青が先端・黄緑が尻尾）＋単色時の彩度・幅比較
        let isReflectRedArrow = (redCount > blueCount)
        let lowCut = initData.minU + uLen * 0.35
        let highCut = initData.maxU - uLen * 0.35

        var lowHueSum: Float = 0, highHueSum: Float = 0
        var lowSatSum: Float = 0, highSatSum: Float = 0
        var lowWSum: Float = 0, highWSum: Float = 0
        var lowCnt = 0, highCnt = 0

        for s in initData.slices {
            if s.u <= lowCut {
                lowHueSum += s.meanH; lowSatSum += s.meanSat; lowWSum += s.w; lowCnt += 1
            } else if s.u >= highCut {
                highHueSum += s.meanH; highSatSum += s.meanSat; highWSum += s.w; highCnt += 1
            }
        }

        var hasClearColorGradient = false
        var shouldFlip = false
        if lowCnt >= 2 && highCnt >= 2 {
            let lowH = lowHueSum / Float(lowCnt)
            let highH = highHueSum / Float(highCnt)
            let lowSat = lowSatSum / Float(lowCnt)
            let highSat = highSatSum / Float(highCnt)
            let lowW = lowWSum / Float(lowCnt)
            let highW = highWSum / Float(highCnt)

            if abs(highH - lowH) >= 8.0 {
                hasClearColorGradient = true
                shouldFlip = isReflectRedArrow ? (highH > lowH) : (lowH > highH)
            } else if abs(highW - lowW) >= 6.0 {
                // 矢じり（先端側）の方が尻尾より太い
                shouldFlip = (lowW > highW)
            } else {
                shouldFlip = (lowSat > highSat)
            }
        }

        if shouldFlip {
            dx = -dx
            dy = -dy
        }

        let finalData = shouldFlip
            ? buildSlices(xs: xs, ys: ys, hs: hs, sats: sats, meanX: meanX, meanY: meanY, dx: dx, dy: dy)
            : initData

        // シャフト本体の断面中点による対称Huber-IRLS直線フィット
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

        // 矢印の幅が最大になる位置（＝矢じりの羽の付け根 headU）を3点移動平均で検出
        // ※尻尾の長さに左右されず、常にキャラのすぐ近傍に現れる不動の幾何基準点
        var headU = finalData.minU + uLen * 0.72
        var bestSmoothW: Float = 0
        let sc = finalData.slices.count
        for i in 0..<sc {
            let s = finalData.slices[i]
            // 先端側70%ゾーンから最大幅（羽の付け根）を探索
            if s.u < finalData.minU + uLen * 0.30 { continue }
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

        // 矢印の後端(minTailProj)と先端(maxTipProj)を算出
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

        // 羽位置（headProj）基準で、矢印中心線が貫く味方キャラを逆引きロック
        let resolved = resolveOriginByHeadAndAllies(
            linePointX: linePointX, linePointY: linePointY,
            dx: refinedDx, dy: refinedDy,
            headProj: headProj,
            minX: minX, maxX: maxX, minY: minY, maxY: maxY,
            boardPxW: boardPxW, boardPxH: boardPxH,
            ballRadiusPx: ballRadiusPx,
            step: step, curW: curW, curH: curH,
            cal: cal,
            now: now,
            readRGB: readRGB
        )

        let normX = (CGFloat(resolved.originX) - CGFloat(minX)) / boardPxW
        let normY = (CGFloat(resolved.originY) - CGFloat(minY)) / boardPxH

        let gradientBonus: Float = hasClearColorGradient ? 1.6 : 1.0
        let lockBonus: Float = (resolved.lockMode > 0) ? 1.5 : 1.0
        let score = (uLen * avgFill * gradientBonus * lockBonus) / (1.0 + rmsErr)

        return ArrowCandidateResult(
            origin: CGPoint(x: normX, y: normY),
            dir: CGPoint(x: CGFloat(refinedDx), y: CGFloat(refinedDy)),
            score: score,
            lockMode: resolved.lockMode,
            linePointX: linePointX,
            linePointY: linePointY,
            dx: refinedDx,
            dy: refinedDy,
            headProj: headProj,
            minTailProj: minTailProj,
            maxTipProj: maxTipProj
        )
    }

    /// 尻尾の端を一切使わず、「矢印中心線 × 矢じりの羽（headProj）× 味方4体記憶」で始点を特定
    private func resolveOriginByHeadAndAllies(
        linePointX: Float, linePointY: Float,
        dx: Float, dy: Float,
        headProj: Float,
        minX: Int, maxX: Int, minY: Int, maxY: Int,
        boardPxW: CGFloat, boardPxH: CGFloat,
        ballRadiusPx: Float,
        step: Int, curW: Int, curH: Int,
        cal: BoardCalibration,
        now: CFTimeInterval,
        readRGB: (Int, Int) -> (Int, Int, Int)
    ) -> (originX: Float, originY: Float, lockMode: Int) {

        // 1. すでに回転軸ピボットがロック済みで中心線に一致していれば即採用
        if let pivot = lockedPivotPx {
            let rx = Float(pivot.x) - linePointX
            let ry = Float(pivot.y) - linePointY
            let perp = abs(-rx * dy + ry * dx)
            let proj = rx * dx + ry * dy
            if perp <= ballRadiusPx * 0.85 && abs(proj - headProj) <= ballRadiusPx * 4.5 {
                return (Float(pivot.x), Float(pivot.y), 2)
            }
        }

        // 2. 待機中に記憶した全味方（最大4体）＋ 羽周辺のライブ表記スキャンを統合
        var candidates = trackedAllies

        let headX = linePointX + headProj * dx
        let headY = linePointY + headProj * dy
        let searchR = Int(ballRadiusPx * 3.8)
        let liveAllies = scanBadgesInRect(
            roiMinX: Int(headX) - searchR, roiMaxX: Int(headX) + searchR,
            roiMinY: Int(headY) - searchR, roiMaxY: Int(headY) + searchR,
            boardMinX: minX, boardMaxX: maxX, boardMinY: minY, boardMaxY: maxY,
            boardPxW: boardPxW, boardPxH: boardPxH,
            ballRadiusPx: ballRadiusPx,
            step: step, curW: curW, curH: curH,
            now: now,
            readRGB: readRGB
        )
        candidates.append(contentsOf: liveAllies)

        var bestAlly: TrackedAlly?
        var bestScore: Float = 0

        let maxPerp = ballRadiusPx * 1.45
        let maxHeadDist = ballRadiusPx * 4.2 // 羽の前後±4.2R以内（尻尾の遠方他キャラを完全除外）

        for cand in candidates {
            let rx = cand.cx - linePointX
            let ry = cand.cy - linePointY
            let perp = abs(-rx * dy + ry * dx)
            let proj = rx * dx + ry * dy
            let headDist = abs(proj - headProj)

            guard perp <= maxPerp && headDist <= maxHeadDist else { continue }

            // 最重要：矢印中心線にどれだけ乗っているか ＋ 羽（headProj）にどれだけ近いか
            let lineScore = max(0, 1.0 - perp / maxPerp) * 4.0
            let headProxScore = max(0, 1.0 - headDist / maxHeadDist) * 3.2
            let auraScore = cand.auraScore * 1.6
            let digitScore: Float = (activeSlot >= 1 && activeSlot <= 4) ? (cand.digitScores[activeSlot - 1] * 1.8) : 0.4

            // 引っ張り始めの短い矢印位置（initialAnchorPx）に近い候補も加点
            var anchorBonus: Float = 0
            if let anchor = initialAnchorPx {
                let dAnchor = hypot(cand.cx - Float(anchor.x), cand.cy - Float(anchor.y))
                if dAnchor <= ballRadiusPx * 3.0 {
                    anchorBonus = max(0, 1.0 - dAnchor / (ballRadiusPx * 3.0)) * 1.5
                }
            }

            let total = lineScore + headProxScore + auraScore + digitScore + anchorBonus
            if total > bestScore {
                bestScore = total
                bestAlly = cand
            }
        }

        if let ally = bestAlly, bestScore >= 3.2 {
            // キャラ中心をそのまま始点としてロック（HUD判定に依存せず確定）
            return (ally.cx, ally.cy, 1)
        }

        // 3. 引っ張り直後のアンカーが中心線上にあれば暫定使用
        if let anchor = initialAnchorPx {
            let rx = Float(anchor.x) - linePointX
            let ry = Float(anchor.y) - linePointY
            let perp = abs(-rx * dy + ry * dx)
            let proj = rx * dx + ry * dy
            if perp <= ballRadiusPx * 1.2 && abs(proj - headProj) <= ballRadiusPx * 4.0 {
                return (linePointX + proj * dx, linePointY + proj * dy, 0)
            }
        }

        // 4. 最終フォールバック：尻尾の端ではなく「羽の付け根（headProj）」近傍を使用
        let fallbackProj = headProj - ballRadiusPx * 0.45 + Float(cal.originOffsetNorm * boardPxW)
        return (linePointX + fallbackProj * dx, linePointY + fallbackProj * dy, 0)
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

    // MARK: - 幾何・色補助関数

    private func buildSlices(
        xs: [Float], ys: [Float], hs: [Float], sats: [Float],
        meanX: Float, meanY: Float,
        dx: Float, dy: Float
    ) -> (minU: Float, maxU: Float, slices: [(u: Float, vMin: Float, vMax: Float, w: Float, fill: Float, meanH: Float, meanSat: Float)]) {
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
        var hSum = [Float](repeating: 0, count: numBins)
        var sSum = [Float](repeating: 0, count: numBins)
        var vCnt = [Int](repeating: 0, count: numBins)

        for i in 0..<xs.count {
            let rx = xs[i] - meanX
            let ry = ys[i] - meanY
            let u = rx * dx + ry * dy
            let v = -rx * dy + ry * dx
            let bin = min(numBins - 1, max(0, Int((u - minU) / sliceWidth)))
            if v < vMin[bin] { vMin[bin] = v }
            if v > vMax[bin] { vMax[bin] = v }
            hSum[bin] += hs[i]
            sSum[bin] += sats[i]
            vCnt[bin] += 1
        }

        var slices: [(u: Float, vMin: Float, vMax: Float, w: Float, fill: Float, meanH: Float, meanSat: Float)] = []
        slices.reserveCapacity(numBins)
        for b in 0..<numBins where vCnt[b] >= 3 {
            let w = vMax[b] - vMin[b]
            if w > 1.0 {
                let uMid = minU + (Float(b) + 0.5) * sliceWidth
                let area = max(1.0, (w + 1.0) * sliceWidth)
                let fill = min(1.0, Float(vCnt[b]) / area)
                let cntF = Float(vCnt[b])
                slices.append((u: uMid, vMin: vMin[b], vMax: vMax[b], w: w, fill: fill, meanH: hSum[b] / cntF, meanSat: sSum[b] / cntF))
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

    private func resetAllTracking() {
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
            timestamp: Date().timeIntervalSince1970,
            activeSlot: activeSlot,
            lockMode: 0,
            standbyX: standbyOrigin?.x ?? -1,
            standbyY: standbyOrigin?.y ?? -1
        )
    }

    private func sampleArrowColor(r: Float, g: Float, b: Float, strict: Bool) -> ColorSample? {
        let maxV = max(r, max(g, b))
        let minV = min(r, min(g, b))
        guard maxV >= (strict ? 165 : 125) else { return nil }
        let delta = maxV - minV
        guard delta > 1 else { return nil }
        let sat = delta / maxV

        var hue: Float = 0
        if maxV == r { hue = 60 * fmod((g - b) / delta, 6) }
        else if maxV == g { hue = 60 * ((b - r) / delta + 2) }
        else { hue = 60 * ((r - g) / delta + 4) }
        if hue < 0 { hue += 360 }

        if hue >= 198 && hue <= 242 {
            guard sat >= (strict ? 0.50 : 0.36),
                  (b - r) >= (strict ? 80 : 52),
                  (b - g) >= (strict ? 18 : 8),
                  r <= (strict ? 135 : 165) else {
                return nil
            }
            return ColorSample(hueProg: hue, sat: sat, isRedSide: false, isBlueSide: true)
        }

        if hue >= 170 && hue < 198 {
            guard sat >= (strict ? 0.58 : 0.44),
                  r <= (strict ? 110 : 135),
                  (b - r) >= (strict ? 95 : 65) else {
                return nil
            }
            return ColorSample(hueProg: hue, sat: sat, isRedSide: false, isBlueSide: true)
        }

        if hue >= 72 && hue < 170 {
            guard sat >= (strict ? 0.38 : 0.28),
                  (g - minV) >= (strict ? 52 : 34) else {
                return nil
            }
            return ColorSample(hueProg: hue, sat: sat, isRedSide: false, isBlueSide: false)
        }

        if hue < 72 || hue >= 342 {
            guard sat >= (strict ? 0.48 : 0.34),
                  (r - b) >= (strict ? 80 : 52) else {
                return nil
            }
            let normHue = hue >= 342 ? (hue - 360) : hue
            let isRed = (normHue <= 34)
            return ColorSample(hueProg: normHue, sat: sat, isRedSide: isRed, isBlueSide: false)
        }

        return nil
    }
}
