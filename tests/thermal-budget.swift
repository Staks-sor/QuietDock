// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main struct TestThermal {
    static func main() {
        var b = ThermalBudget()
        func check(_ state: ProcessInfo.ThermalState, _ time: TimeInterval, _ expected: Int, emergency: Bool = false) {
            b.update(state, now: time)
            precondition(b.percent == expected)
            precondition(b.needsBackground(at: time, failed: false) == emergency)
        }
        check(.nominal, 0, 100)
        check(.fair, 3, 85)
        check(.serious, 5, 65)
        precondition(b.needsBackground(at: 5, failed: true))
        check(.serious, 34, 65)
        check(.serious, 35, 55)
        check(.serious, 65, 45)
        check(.serious, 95, 40)
        check(.serious, 125, 40)
        check(.serious, 130, 40)
        check(.fair, 135, 40)
        check(.nominal, 155, 45)
        check(.nominal, 156, 45)
        check(.critical, 157, 25, emergency: true)
        check(.nominal, 186, 25, emergency: true)
        check(.nominal, 187, 30)
        for t in 1...14 { check(.nominal, 187 + Double(15*t), 30 + 5*t) }
        check(.fair, 400, 85)
        check(.fair, 430, 65)
        check(.fair, 475, 55)
        check(.serious, 490, 55)
        check(.serious, 505, 55)
        check(.fair, 520, 55)
        check(.nominal, 535, 60)
        check(.nominal, 540, 60)
        check(.nominal, 550, 65)
        check(.serious, 551, 65)
        check(.serious, 1400, 40)
        check(.critical, 1401, 25, emergency: true)
        check(.serious, 1415, 25, emergency: true)
        check(.serious, 1440, 25)
        print("Thermal budget OK")
    }
}
