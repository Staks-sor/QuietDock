// SPDX-License-Identifier: GPL-2.0-or-later
import AVFoundation
import SwiftUI

// QuietDock has no graphical guest. Feed the Kernarium PiP window a live
// status display, using the same frame registration lifetime as its mirror.
@MainActor final class ServerMonitor: ObservableObject, PictureInPictureEvents {
    @Published var enabled = UserDefaults.standard.object(forKey: "serverPiP") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "serverPiP")
            window.refresh()
            failed = false
        }
    }
    @Published private(set) var failed = false
    private weak var server: Server?
    private var feed: Task<Void, Never>?
    private var deliver: ((CVPixelBuffer) -> Void)?
    private var started = Date()

    lazy var window: GuestPictureInPicture = {
        let pip = GuestPictureInPicture(
            configuration: .init(logPrefix: "QuietDock: ", mixesWithOthers: true),
            register: { [weak self] sink, context, _, _ in
                guard let self else { return -1 }
                self.feed?.cancel()
                self.feed = nil
                self.deliver = nil
                if let sink, let context {
                    self.deliver = { buffer in sink(context, Unmanaged.passUnretained(buffer).toOpaque()) }
                    self.feed = Task { [weak self] in
                        var count = 0
                        while !Task.isCancelled {
                            guard let self, let server = self.server else { return }
                            if count % 5 == 0 && self.window.isActive { server.tick() }
                            self.render(server)
                            count += 1
                            try? await Task.sleep(for: .seconds(1))
                        }
                    }
                }
                return 0
            })
        pip.events = self
        pip.wanted = { [weak self] in self?.enabled == true }
        return pip
    }()

    func start(_ server: Server) {
        self.server = server
        started = Date()
        window.guestRunningChanged(true)
    }

    func stop() {
        window.guestRunningChanged(false)
        server = nil
    }

    func pictureInPictureDidStart() -> Bool {
        guard enabled, server?.active == true, UIApplication.shared.applicationState != .active else { return false }
        failed = false
        UserDefaults.standard.set(Date(), forKey: "lastPiPStart")
        return true
    }

    func pictureInPictureDidFailToStart() { failed = true }
    func pictureInPictureDidStop() {
        UserDefaults.standard.set(Date(), forKey: "lastPiPStop")
    }

    private func render(_ server: Server) {
        let width = 512, height = 288
        var pixel: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &pixel) == kCVReturnSuccess,
              let pixel, CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { return }
        do {
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            guard let c = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { return }
            c.setFillColor(UIColor(red: 0.045, green: 0.09, blue: 0.13, alpha: 1).cgColor)
            c.fill(CGRect(x: 0, y: 0, width: width, height: height))
            c.translateBy(x: 0, y: CGFloat(height))
            c.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(c)
            defer { UIGraphicsPopContext() }
            let seconds = max(0, Int(Date().timeIntervalSince(started)))
            let elapsed = String(format: "%02d:%02d:%02d", seconds/3600, seconds/60%60, seconds%60)
            let running = server.snapshot?.containers.filter { $0.state == "running" }.count
            let count = running.map(String.init) ?? "—"
            let lines = ["QuietDock   ·   " + elapsed, server.label, "Контейнеры в работе   " + count, server.thermal]
            for (index, line) in lines.enumerated() {
                let color: UIColor = index == 1 ? (server.ready ? .systemMint : .systemOrange) : .white
                let font = UIFont.monospacedDigitSystemFont(ofSize: index == 1 ? 36 : 29, weight: .semibold)
                line.draw(at: CGPoint(x: 26, y: 29 + index * 60), withAttributes: [.font: font, .foregroundColor: color])
            }
        }
        deliver?(pixel)
    }
}

struct MonitorControl: View {
    @ObservedObject var monitor: ServerMonitor
    var body: some View {
        if GuestPictureInPicture.isSupported {
            Toggle("Окно при сворачивании", isOn: $monitor.enabled)
            if monitor.failed {
                Text("Окно не открылось. Проверьте автозапуск «Картинки в картинке» в настройках iPhone.")
                    .foregroundStyle(.orange)
            }
        } else {
            Text("Картинка в картинке недоступна на этом устройстве.")
        }
    }
}
