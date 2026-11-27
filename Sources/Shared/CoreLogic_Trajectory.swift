import Foundation
import CoreGraphics

enum ShotType: Int, Codable {
    case reflect = 0 // 反射
    case pierce = 1  // 貫通
}

struct BoardCalibration: Codable {
    var left: CGFloat             // 左壁 (0.0 ~ 1.0)
    var top: CGFloat              // 上壁 (0.0 ~ 1.0)
    var right: CGFloat            // 右壁 (0.0 ~ 1.0)
    var bottom: CGFloat           // 下壁 (0.0 ~ 1.0)
    var ballRadiusNorm: CGFloat   // 盤面幅に対するボール半径比率
    var originOffsetNorm: CGFloat // 検出した矢印根元からボール中心への前後オフセット

    var width: CGFloat { max(0.1, right - left) }
    var height: CGFloat { max(0.1, bottom - top) }

    static let defaultValue = BoardCalibration(
        left: 0.04,
        top: 0.15,
        right: 0.96,
        bottom: 0.77,
        ballRadiusNorm: 0.044,
        originOffsetNorm: -0.020
    )
}

struct SharedArrowState: Codable {
    var detected: Bool
    var originX: CGFloat     // 盤面内の正規化座標 (0.0 ~ 1.0)
    var originY: CGFloat     // 盤面内の正規化座標 (0.0 ~ 1.0)
    var dirX: CGFloat        // 実ピクセル空間の単位方向ベクトルX
    var dirY: CGFloat        // 実ピクセル空間の単位方向ベクトルY
    var boardAspect: CGFloat // 実機盤面の正確な縦横比 (盤面高px / 盤面幅px)
    var timestamp: TimeInterval
}

enum AppGroupStore {
    /// SideStore再署名時に書き換えられる実際のApp Group IDをプロファイルから自動取得
    static let suiteName: String = {
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let raw = String(data: data, encoding: .isoLatin1),
           let start = raw.range(of: "<plist"),
           let end = raw.range(of: "</plist>") {
            let plistString = String(raw[start.lowerBound..<end.upperBound])
            if let plistData = plistString.data(using: .utf8),
               let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String],
               let firstGroup = groups.first {
                return firstGroup
            }
        }
        return "group.com.example.monstguide"
    }()

    static let arrowKey = "latest_arrow_state"
    static let calibrationKey = "board_calibration_v1"
    static let notifyName = "com.example.monstguide.arrowUpdated" as CFString

    static func saveArrow(_ state: SharedArrowState) {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: arrowKey)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(notifyName),
            nil,
            nil,
            true
        )
    }

    static func loadArrow() -> SharedArrowState? {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = defaults.data(forKey: arrowKey) else { return nil }
        return try? JSONDecoder().decode(SharedArrowState.self, from: data)
    }

    static func saveCalibration(_ calibration: BoardCalibration) {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = try? JSONEncoder().encode(calibration) else { return }
        defaults.set(data, forKey: calibrationKey)
    }

    static func loadCalibration() -> BoardCalibration {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = defaults.data(forKey: calibrationKey),
              let cal = try? JSONDecoder().decode(BoardCalibration.self, from: data) else {
            return .defaultValue
        }
        return cal
    }
}

struct ObstacleCircle {
    let x: CGFloat
    let y: CGFloat
    let radius: CGFloat
}

enum TrajectoryCalculator {
    /// 実機と同一のアスペクト比・ボール半径で壁反射軌道を厳密計算
    static func calculate(
        start: CGPoint,
        dirX: CGFloat,
        dirY: CGFloat,
        aspectRatio: CGFloat,
        ballRadiusNorm: CGFloat,
        shotType: ShotType,
        enemies: [ObstacleCircle] = [],
        maxBounces: Int = 5
    ) -> [CGPoint] {
        var cx = min(max(start.x, ballRadiusNorm), 1.0 - ballRadiusNorm)
        var cy = min(max(start.y * aspectRatio, ballRadiusNorm), aspectRatio - ballRadiusNorm)
        let len = hypot(dirX, dirY)
        guard len > 1e-5 else { return [CGPoint(x: cx, y: cy / aspectRatio)] }

        var vx = dirX / len
        var vy = dirY / len

        let minX = ballRadiusNorm
        let maxX = 1.0 - ballRadiusNorm
        let minY = ballRadiusNorm
        let maxY = aspectRatio - ballRadiusNorm

        var points: [CGPoint] = [CGPoint(x: cx, y: cy / aspectRatio)]

        for _ in 0..<maxBounces {
            var bestT = CGFloat.greatestFiniteMagnitude
            var nx: CGFloat = 0
            var ny: CGFloat = 0

            // 壁との衝突判定（ボール中心が到達できる内側境界）
            if vx < -1e-6 {
                let t = (minX - cx) / vx
                if t > 1e-5 && t < bestT { bestT = t; nx = 1; ny = 0 }
            } else if vx > 1e-6 {
                let t = (maxX - cx) / vx
                if t > 1e-5 && t < bestT { bestT = t; nx = -1; ny = 0 }
            }
            if vy < -1e-6 {
                let t = (minY - cy) / vy
                if t > 1e-5 && t < bestT { bestT = t; nx = 0; ny = 1 }
            } else if vy > 1e-6 {
                let t = (maxY - cy) / vy
                if t > 1e-5 && t < bestT { bestT = t; nx = 0; ny = -1 }
            }

            if shotType == .reflect {
                for enemy in enemies {
                    let ex = enemy.x
                    let ey = enemy.y * aspectRatio
                    let r = ballRadiusNorm + enemy.radius
                    let fx = cx - ex
                    let fy = cy - ey
                    let b = 2 * (fx * vx + fy * vy)
                    let c = fx * fx + fy * fy - r * r
                    let disc = b * b - 4 * c
                    if disc >= 0 {
                        let t = (-b - sqrt(disc)) / 2
                        if t > 1e-5 && t < bestT {
                            bestT = t
                            let hx = cx + vx * t
                            let hy = cy + vy * t
                            let nLen = hypot(hx - ex, hy - ey)
                            if nLen > 1e-5 {
                                nx = (hx - ex) / nLen
                                ny = (hy - ey) / nLen
                            }
                        }
                    }
                }
            }

            guard bestT < .greatestFiniteMagnitude else { break }

            cx += vx * bestT
            cy += vy * bestT
            points.append(CGPoint(x: cx, y: cy / aspectRatio))

            // 完全弾性反射
            let dot = vx * nx + vy * ny
            vx -= 2 * dot * nx
            vy -= 2 * dot * ny
            cx += nx * 1e-4
            cy += ny * 1e-4
        }
        return points
    }
}
