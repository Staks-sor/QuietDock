// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

struct ThermalBudget {
    private(set) var percent = 100
    private var warmSince: TimeInterval?
    private var seriousSince: TimeInterval?
    private var emergencyUntil: TimeInterval = 0
    private var increaseAfter: TimeInterval = 0

    // A lower budget takes effect immediately. Extra notifications must not
    // accelerate recovery, or reset the time already spent at Serious.
    mutating func update(_ state: ProcessInfo.ThermalState, now: TimeInterval) {
        if state == .nominal { warmSince = nil }
        else if warmSince == nil { warmSince = now }
        let warm = now - (warmSince ?? now)
        let target: Int
        switch state {
        case .nominal: target = 100
        case .fair: target = warm < 30 ? 85 : warm < 75 ? 65 : 55
        case .serious:
            let start = seriousSince ?? now
            seriousSince = start
            let elapsed = now - start
            // Never raise a working quota on a hotter notification. A confirmed
            // quota avoids stacking Darwin background scheduling on top.
            let steps = min(3, Int(elapsed / 30))
            target = min(percent, max(40, 65 - 10 * steps))
        case .critical:
            emergencyUntil = now + 30
            target = 25
        @unknown default: target = 65
        }
        if state != .serious { seriousSince = nil }
        if target <= percent {
            percent = target
            increaseAfter = now + 15
        } else if now >= max(increaseAfter, emergencyUntil) {
            percent = min(percent + 5, target)
            increaseAfter = now + 15
        }
    }

    func needsBackground(at now: TimeInterval, failed: Bool) -> Bool {
        now < emergencyUntil || (failed && percent <= 65)
    }
}
