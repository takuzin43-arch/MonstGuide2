import Foundation
import CoreGraphics
import Darwin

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

/// SideStore環境でApp Groupsが制限されても確実に動作する端末内ローカル通信
enum LocalUDPLink {
    static let arrowPort: UInt16 = 49281
    static let calibrationPort: UInt16 = 49282

    static func send(_ data: Data, toPort port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    _ = Darwin.sendto(fd, base, rawBuf.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

final class LocalUDPReceiver {
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "com.example.monstguide.udp", qos: .userInteractive)

    func start(port: UInt16, onData: @escaping (Data) -> Void) {
        stop()
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(sock)
            return
        }

        self.fd = sock
        let src = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.recv(self.fd, &buffer, buffer.count, 0)
                if count > 0 {
                    onData(Data(buffer[0..<count]))
                } else {
                    break
                }
            }
        }
        src.setCancelHandler {
            Darwin.close(sock)
        }
        src.resume()
        self.source = src
    }

    func stop() {
        if let src = source {
            source = nil
            fd = -1
            src.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit {
        stop()
    }
}

enum AppGroupStore {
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
        guard let data = try? JSONEncoder().encode(state) else { return }
        // 1. 端末内UDPで即時送信（SideStore環境でも確実に到達）
        LocalUDPLink.send(data, toPort: LocalUDPLink.arrowPort)
        // 2. App Groups側も併用
        if let defaults = UserDefaults(suiteName: suiteName) {
            defaults.set(data, forKey: arrowKey)
        }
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
        guard let data = try? JSONEncoder().encode(calibration) else { return }
        UserDefaults.standard.set(data, forKey: calibrationKey)
        UserDefaults(suiteName: suiteName)?.set(data, forKey: calibrationKey)
        LocalUDPLink.send(data, toPort: LocalUDPLink.calibrationPort)
    }

    static func loadCalibration() -> BoardCalibration {
        if let data = UserDefaults(suiteName: suiteName)?.data(forKey: calibrationKey),
           let cal = try? JSONDecoder().decode(BoardCalibration.self, from: data) {
            return cal
        }
        if let data = UserDefaults.standard.data(forKey: calibrationKey),
           let cal = try? JSONDecoder().decode(BoardCalibration.self, from: data) {
            return cal
        }
        return .defaultValue
    }
}

struct ObstacleCircle {
    let x: CGFloat
    let y: CGFloat
    let radius: CGFloat
}

enum TrajectoryCalculator {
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

            let dot = vx * nx + vy * ny
            vx -= 2 * dot * nx
            vy -= 2 * dot * ny
            cx += nx * 1e-4
            cy += ny * 1e-4
        }
        return points
    }
}
