import Foundation

/// Monotonic time supplied by the host, so clock changes cannot delay Sleep.
struct InactivityTimer {
    static let timeout: TimeInterval = 120
    private(set) var lastInteraction: TimeInterval = 0
    mutating func reset(at time: TimeInterval) { lastInteraction = time }
    func expired(at time: TimeInterval) -> Bool { time - lastInteraction >= Self.timeout }
}

enum ScreensaverMotion {
    static func coordinate(elapsed: Double, speed: Double, extent: Double) -> Double {
        guard extent > 0 else { return 0 }
        let distance = (max(0, elapsed) * speed + extent / 2).truncatingRemainder(dividingBy: extent * 2)
        return distance <= extent ? distance : extent * 2 - distance
    }
}
