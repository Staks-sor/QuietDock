// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import MetalKit
import os
import UniformTypeIdentifiers

struct Container: Decodable, Identifiable {
    let id, name, state, image: String
}
struct Snapshot: Decodable {
    let version, result, log: String
    let busy, installed: Bool
    let containers: [Container]
    let watchdog: String?
}
struct Request: Encodable {
    let op: String
    var body: String?
    var percent: Int?
}
struct Receipt: Decodable {
    let ok: Bool?
    let error: String?
}

@MainActor final class Server: ObservableObject {
    @Published var snapshot: Snapshot?
    @Published var active = false
    @Published var starting = false
    @Published var stopped = false
    private var shutdownState = "idle"
    private var renewalID: UUID?
    @Published var message = ""
    @Published var logs = ""
    @Published var address = ""
    @Published var sshConfirmation = ""
    @Published var waiting = false
    @Published var thermal = "—"
    @Published var ocrReady = false
    private var ocrRunning = false
    let monitor = ServerMonitor()
    @Published var dimmed = false
    private var covered = false
    func watchProximity(_ enabled: Bool) {
        let device = UIDevice.current
        if !enabled { covered = false }
        if device.isProximityMonitoringEnabled != enabled {
            device.isProximityMonitoringEnabled = enabled
        }
        if enabled {
            covered = device.isProximityMonitoringEnabled && device.proximityState
            recordProximity()
        }
    }

    private func recordProximity() {
        UserDefaults.standard.set([
            "monitoring": UIDevice.current.isProximityMonitoringEnabled,
            "covered": covered,
            "changedAt": Date()
        ], forKey: "lastProximity")
    }

    func proximityChanged() {
        let device = UIDevice.current
        guard active, dimmed, device.isProximityMonitoringEnabled else { return }
        let wasCovered = covered
        covered = device.proximityState
        recordProximity()
        if wasCovered && !covered { dimmed = false }
    }

    private var savedBrightness: CGFloat?
    private weak var dimmedScreen: UIScreen?
    @Published var stopping = false
    let memoryTest = ProcessInfo.processInfo.arguments.contains("--memory-test")
    @Published var ram = UserDefaults.standard.integer(forKey: "ram") == 0 ? 768 : UserDefaults.standard.integer(forKey: "ram") {
        didSet { UserDefaults.standard.set(ram, forKey: "ram") }
    }
    @Published var cpus: Int = {
        let saved = UserDefaults.standard.integer(forKey: "cpus")
        return (2...4).contains(saved) ? saved : 2
    }() {
        didSet { UserDefaults.standard.set(cpus, forKey: "cpus") }
    }
    enum Network { case local, http, ssh }
    @Published var network: Network = ProcessInfo.processInfo.arguments.contains("--ssh") ? .ssh : .local {
        didSet { if network != .ssh { automaticSSH = false } }
    }
    @Published var webIP = UserDefaults.standard.string(forKey: "webIP") {
        didSet { UserDefaults.standard.set(webIP, forKey: "webIP") }
    }
    private(set) var boundWebIP: String?
    // Only the USB-provisioned public key can be remembered. Replacing it
    // never authorizes a different Mac without a new opt-in.
    let macKey: String
    @Published var automaticSSH = false {
        didSet {
            if automaticSSH && !macKey.isEmpty {
                UserDefaults.standard.set(macKey, forKey: "approvedSSHKey")
            } else {
                UserDefaults.standard.removeObject(forKey: "approvedSSHKey")
            }
        }
    }
    private var sshAttempted = false

    init() {
        let url = URL.libraryDirectory.appending(path: "QuietDock/mac.pub")
        let key = (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        macKey = key.range(of: "^ssh-ed25519 [A-Za-z0-9+/]{68}$", options: .regularExpression) != nil ? key : ""
        // A one-time USB launch may explicitly approve this exact public key.
        if !macKey.isEmpty && ProcessInfo.processInfo.environment["QUIETDOCK_SERVER_PUBLIC_KEY"] == macKey {
            let defaults = UserDefaults.standard
            defaults.set(macKey, forKey: "approvedSSHKey")
            defaults.set(true, forKey: "auto")
            defaults.set(ram, forKey: "ram")
            auto = true
        }
        if let approved = UserDefaults.standard.string(forKey: "approvedSSHKey") {
            if !macKey.isEmpty && approved == macKey {
                network = .ssh
                automaticSSH = true
                if let ip = WebAccess.binding(wifi: QDAddress(),
                    approved: ProcessInfo.processInfo.environment["QUIETDOCK_WEB_WIFI"], ssh: true) {
                    webIP = ip
                }
            } else {
                UserDefaults.standard.removeObject(forKey: "approvedSSHKey")
            }
        }
    }
    @Published var auto = UserDefaults.standard.bool(forKey: "auto") {
        didSet { UserDefaults.standard.set(auto, forKey: "auto") }
    }
    private var view: MTKView?
    private var inFlight = false
    private var throttled = false
    private var budget = ThermalBudget()
    private var appliedBudget: Int? = 100
    private var budgetPending = false
    private let heatLog = Logger(subsystem: "org.quietdock", category: "thermal")
    private var since = Date()
    private let queue = DispatchQueue(label: "quietdock.vsock", qos: .utility)
    var ready: Bool { snapshot?.version.isEmpty == false }
    func updateDisplay(foreground: Bool) {
        UIApplication.shared.isIdleTimerDisabled = foreground && active
        if foreground && active && dimmed {
            guard savedBrightness == nil,
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive }) else { return }
            dimmedScreen = scene.screen
            savedBrightness = scene.screen.brightness
            scene.screen.brightness = 0
        } else if let brightness = savedBrightness {
            dimmedScreen?.brightness = brightness
            savedBrightness = nil
            dimmedScreen = nil
        }
        // Persist only transitions so a USB check can distinguish suspension from a stopped VM.
        let state = !active ? shutdownState : !foreground ? "inactive" : dimmed ? "dimmed" : "visible"
        UserDefaults.standard.set([
            "state": state,
            "renewalID": state == "stopped" ? renewalID?.uuidString ?? "" : "",
            "idleTimerDisabled": UIApplication.shared.isIdleTimerDisabled,
            "changedAt": Date()
        ], forKey: "lastServerDisplay")
    }
    var blocked: Bool { waiting || stopping || snapshot?.busy == true }
    var label: String {
        if stopped { return "Система остановлена" }
        if stopping { return "Выключение Linux" }
        if !active { return "Сервер выключен" }
        if ready { return "Docker работает" }
        return snapshot == nil ? "Ожидание Linux" : "Ожидание Docker"
    }
    func start() {
        guard !active, !stopped, !starting else { return }
        starting = true
        defer { starting = false }
        message = ""
        guard let image = Bundle.main.path(forResource: "server", ofType: "erofs"),
              let gpu = MTLCreateSystemDefaultDevice() else {
            message = "Проверьте образ server.erofs и Metal"; return
        }
        let disk: String
        do {
            let folder = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            var directory = folder.appendingPathComponent("QuietDock", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            disk = directory.appendingPathComponent("data.img").path
        } catch { message = error.localizedDescription; return }
        let memory = Int32(ram)
        let processors = Int32(cpus)
        boundWebIP = WebAccess.binding(wifi: QDAddress(), approved: webIP, ssh: network == .ssh)
        if let reason = QDPrepare({ [weak self] line in
            DispatchQueue.main.async {
                guard let self else { return }
                self.logs = String((self.logs + line).suffix(12000))
            }
        }, memory, network == .http, network == .ssh, boundWebIP) { message = reason; return }
        let surface = MTKView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), device: gpu)
        surface.isPaused = true
        surface.autoResizeDrawable = false
        surface.drawableSize = CGSize(width: 640, height: 480)
        view = surface
        active = true
        monitor.start(self)
        since = Date()
        updateDisplay(foreground: true)
        let worker = Thread { [weak self] in
            let code = QDBoot(surface, image, disk, memory, processors)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.watchProximity(false)
                self.monitor.stop()
                self.active = false
                self.shutdownState = code == 0 ? "stopped" : "failed"
                self.stopped = true
                self.snapshot = nil
                self.dimmed = false
                self.stopping = false
                self.message = "Kernarium завершён, код \(code). Для нового запуска снова откройте приложение после полного закрытия."
                self.updateDisplay(foreground: false)
            }
        }
        worker.name = "uml-launcher"
        worker.start()
    }
    func recheckForwarding() {
        guard active, !stopping, network != .local else { return }
        // iOS may invalidate the TCP listener while the VM is suspended.
        // SLiRP checks only the configured forward and keeps healthy sockets.
        queue.async {
            let result = kernarium_runtime_loader_check_port_forwards()
            UserDefaults.standard.set(["result": result, "checkedAt": Date()], forKey: "lastForwardCheck")
        }
    }

    func adjustHeat(retry: Bool = true) {
        let state = ProcessInfo.processInfo.thermalState
        var label: String
        switch state {
        case .nominal: label = "Норма"
        case .fair: label = "Тёплый"
        case .serious: label = "Нагрев"
        case .critical: label = "Критично"
        @unknown default: label = "—"
        }
        if active && !stopping {
            let now = ProcessInfo.processInfo.systemUptime
            budget.update(state, now: now)
            let reduce = budget.needsBackground(at: now, failed: appliedBudget == nil)
            if reduce != throttled {
                let changed = QDThrottle(reduce)
                if changed > 0 { throttled = reduce }
                heatLog.notice("background=\(reduce) carriers=\(changed)")
            }
            let target = budget.percent
            if appliedBudget != target && !budgetPending && retry {
                budgetPending = true
                var packet = (try? JSONEncoder().encode(Request(op: "budget", percent: target))) ?? Data()
                packet.append(10)
                let request = packet
                queue.async { [weak self] in
                    let reply = QDExchange(request)
                    let ok = reply.flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }?.ok == true
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.budgetPending = false
                        self.appliedBudget = ok ? target : nil
                        self.adjustHeat(retry: ok)
                    }
                }
            }
            if let appliedBudget {
                label += " · CPU " + String(appliedBudget) + "%"
            } else { label += " · лимит не подтверждён" }
            if throttled { label += " · низкий приоритет CPU" }
        }
        if thermal != label {
            thermal = label
            heatLog.notice("QuietDock thermal: \(label, privacy: .public)")
        }
    }

    func tick() {
        adjustHeat()
        if memoryTest && active {
            NSLog("QuietDock footprint: %llu bytes", QDFootprintBytes())
            NSLog("QuietDock headroom: %llu MiB", UInt64(os_proc_available_memory()) >> 20)
        }
        if network == .local {
            address = "Только внутри Linux"
        } else if let ip = QDAddress() {
            address = network == .ssh ? ip : "http://\(ip):8080"
        } else { address = "" }
        guard active, !inFlight, !stopping else { return }
        send("status")
    }
    private func connectOCR() {
        guard !ocrRunning, !stopping else { return }
        ocrRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            QDServeOCR({
                DispatchQueue.main.async { self?.ocrReady = true }
            }, VisionOCR.recognize)
            DispatchQueue.main.async {
                self?.ocrReady = false
                self?.ocrRunning = false
            }
        }
    }
    func checkRenewal() {
        guard auto, dimmed, active, ready, !blocked, !VisionOCR.busy,
              let id = Renewal.take() else { return }
        send("shutdown", renewal: id)
    }
    func send(_ op: String, body: String? = nil, renewal: UUID? = nil) {
        guard active, !stopping, op == "status" || !blocked else { return }
        let poll = op == "status"
        if poll { inFlight = true } else { waiting = true; message = "" }
        var packet = (try? JSONEncoder().encode(Request(op: op, body: body))) ?? Data()
        packet.append(10)
        let request = packet
        queue.async { [weak self] in
            let reply = QDExchange(request)
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if poll {
                    self.inFlight = false
                    self.snapshot = reply.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
                    if let result = self.snapshot?.result, result.hasPrefix("SSH включён") {
                        self.sshConfirmation = result
                    }
                    if self.snapshot != nil {
                        self.since = Date()
                        self.connectOCR()
                        if self.automaticSSH, self.network == .ssh, !self.macKey.isEmpty,
                           !self.sshAttempted, !self.blocked, self.sshConfirmation.isEmpty {
                            self.sshAttempted = true
                            self.send("ssh", body: self.macKey)
                        }
                    }
                    if Date().timeIntervalSince(self.since) > 90 {
                        self.message = "Нет связи с Linux. Проверьте журнал загрузки."
                    } else if self.message.hasPrefix("Нет связи") { self.message = "" }
                } else {
                    self.waiting = false
                    let result = reply.flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
                    if result?.ok != true {
                        self.message = result?.error ?? "Нет подтверждения операции. Проверьте состояние."
                    } else if op == "shutdown" {
                        self.renewalID = renewal
                        self.stopping = true
                    } else { self.tick() }
                }
            }
        }
    }
    func importProject(_ url: URL) {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        do {
            let f = try FileHandle(forReadingFrom: url)
            defer { try? f.close() }
            guard let data = try f.read(upToCount: 65537), data.count <= 65536,
                  let body = String(data: data, encoding: .utf8) else {
                message = "Выберите файл UTF-8 до 64 КиБ"; return
            }
            send("install", body: body)
        } catch { message = error.localizedDescription }
    }
}

@main struct QuietDockApp: App {
    @StateObject private var server = Server()
    var body: some Scene {
        WindowGroup {
            ZStack {
                GuestPictureInPictureAnchor(window: server.monitor.window)
                    .allowsHitTesting(false).accessibilityHidden(true)
                Dashboard(s: server)
            }.preferredColorScheme(.dark)
        }
    }
}

struct Dashboard: View {
    @ObservedObject var s: Server
    @State private var importFile = false
    @State private var publicKey = ""
    @State private var askStop = false
    @State private var keepOCR = false
    @State private var once = false
    @AppStorage("proximityDim") private var proximityDim = true
    @AppStorage("automaticDim") private var automaticDim = true
    @State private var lastTouch = ContinuousClock.now
    @Environment(\.scenePhase) private var phase
    private let mint = Color(red: 0.39, green: 0.92, blue: 0.77)
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(s.label, systemImage: s.ready ? "checkmark.circle.fill" : "server.rack")
                        .font(.title3.bold()).foregroundStyle(s.ready ? mint : Color.secondary)
                    LabeledContent("Alpine Linux 3.23", value: "ARM64 · \(s.cpus) CPU · \(s.ram) МиБ")
                    LabeledContent("Тепловой режим", value: s.thermal)
                    if s.active {
                        LabeledContent("Apple Vision · OCR", value: s.ocrReady ? "Подключено" : "Ожидание")
                    }
                    if let state = s.snapshot, s.ready {
                        LabeledContent("Docker Engine", value: state.version)
                    }
                    if s.active {
                        if s.network == .ssh && s.sshConfirmation.isEmpty {
                            Text(s.automaticSSH && (s.blocked || s.snapshot == nil)
                                 ? "Подключаю SSH по ключу Mac…"
                                 : "SSH ещё не включён. После загрузки нажмите «Включить SSH по ключу» ниже.")
                                .foregroundStyle(.orange)
                        } else if s.address.isEmpty {
                            Text("Нет адреса Wi-Fi")
                        } else {
                            Text(s.address).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                            if s.network == .ssh {
                                Button("Скопировать команду SSH для Mac", systemImage: "doc.on.doc") {
                                    UIPasteboard.general.string = "ssh -i ~/.ssh/iphone11 -o IdentitiesOnly=yes -p 2225 root@\(s.address)"
                                }
                            }
                        }
                        Button("Затемнить экран") { s.dimmed = true }
                        Toggle("Затемнять через минуту", isOn: $automaticDim)
                        Toggle("Датчик приближения", isOn: $proximityDim)
                        if proximityDim {
                            Text("После затемнения положите iPhone экраном вниз. Поднимите, чтобы вернуть управление. Телефон остаётся разблокированным.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        MonitorControl(monitor: s.monitor)
                        Text("При сворачивании оставьте маленькое окно открытым. Без него или при блокировке iOS может приостановить Linux.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text("Узел 01  /  iPhone") }
                if s.active || s.stopped { Toggle("Запуск при открытии", isOn: $s.auto) }
                if s.network == .ssh && !s.macKey.isEmpty {
                    Section {
                        Toggle("Включать SSH автоматически", isOn: $s.automaticSSH)
                    } footer: {
                        Text("При каждом запуске Linux ключ Mac из mac.pub даст доступ root через порт 2225 на всех интерфейсах. Используйте в доверенной сети. Для закрытия текущего доступа выключите Linux.")
                    }
                }
                if s.network == .ssh {
                    Section {
                        if let ip = WebAccess.privateIP(QDAddress()) {
                            Toggle("Открывать сайт на " + ip, isOn: Binding(
                                get: { s.webIP == ip },
                                set: { s.webIP = $0 ? ip : nil }))
                            if s.active && s.boundWebIP == ip {
                                Text("http://\(ip):8081").textSelection(.enabled)
                            }
                        } else {
                            Text("Нужен частный IPv4-адрес Wi-Fi")
                        }
                        if let saved = s.webIP, saved != QDAddress() {
                            Button("Забыть адрес " + saved) { s.webIP = nil }
                        }
                    } header: { Text("Веб-доступ по Wi-Fi") } footer: {
                        Text("HTTP 8081 → Linux 80. Доступ без шифрования для устройств в сети. В другой сети возможен тот же IP. Изменения вступят в силу при следующем запуске Linux.")
                    }
                }
                if !s.active && !s.stopped {
                    Section {
                        Picker("Память Linux", selection: $s.ram) {
                            ForEach([512, 768, 1024, 1536, 2048], id: \.self) { Text("\($0) МиБ") }
                        }
                        Picker("Виртуальные CPU", selection: $s.cpus) {
                            ForEach(2...4, id: \.self) { Text(String($0)) }
                        }
                        Picker("Доступ", selection: $s.network) {
                            Text("Только локально").tag(Server.Network.local)
                            Text("HTTP 8080").tag(Server.Network.http)
                            Text("SSH 2225").tag(Server.Network.ssh)
                        }
                        Toggle("Запуск при открытии", isOn: $s.auto)
                        Button("Запустить сервер", systemImage: "play.fill") { s.start() }
                    } footer: {
                        Text("Выбранный порт открывается на всех сетевых интерфейсах. Используйте только в доверенной сети. Для Server Mode держите приложение на экране.")
                    }
                }
                if !s.message.isEmpty { Text(s.message).foregroundStyle(.orange) }
                if let state = s.snapshot {
                    if s.network == .ssh {
                        Section {
                            if s.sshConfirmation.isEmpty {
                                TextField("ssh-ed25519 …", text: $publicKey)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                Button("Включить SSH по ключу") { s.send("ssh", body: publicKey) }
                                    .disabled(s.blocked || !publicKey.hasPrefix("ssh-ed25519 "))
                            } else {
                                Text("SSH включён до выключения Linux. Отпечаток сервера")
                                if let hash = s.sshConfirmation.split(whereSeparator: { $0.isWhitespace })
                                    .first(where: { $0.hasPrefix("SHA256:") }) {
                                    Text(String(hash)).font(.caption.monospaced()).lineLimit(1)
                                        .minimumScaleFactor(0.5).textSelection(.enabled)
                                }
                            }
                        } header: { Text("Доступ к Linux") } footer: {
                            if s.sshConfirmation.isEmpty {
                                Text("Проверьте или вставьте открытый ключ Mac из файла .pub. Он даёт права root в Linux до его выключения.")
                            } else {
                                Text("Перед первым входом сверьте отпечаток с показанным на Mac.")
                            }
                        }
                    }
                    if s.ready {
                        Section("Контейнеры · \(state.containers.count)") {
                            if let event = state.watchdog {
                                Label("Контроль на iPhone включён", systemImage: "waveform.path.ecg")
                                    .font(.subheadline)
                                if !event.isEmpty {
                                    Text(event).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if state.containers.isEmpty { Text("Пока пусто").foregroundStyle(.secondary) }
                            ForEach(state.containers) { item in
                                HStack {
                                    Circle().fill(item.state == "running" ? mint : Color.gray).frame(width: 9, height: 9)
                                    VStack(alignment: .leading) {
                                        Text(item.name).bold()
                                        Text(item.image).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(item.state).font(.caption.monospaced())
                                }
                            }
                        }
                        Section("Проверка Docker") {
                            Button("Создать заново и проверить HTTP") { s.send("deploy") }
                            Button("Прочитать ID тома") { s.send("check") }
                            Button("Освободить порт пробы") { s.send("remove") }
                        }.disabled(s.blocked)
                        Section {
                            Button("Выбрать Compose YAML") { importFile = true }
                            if state.installed {
                                Button("Запустить проект") { s.send("up") }
                                Button("Остановить и убрать контейнеры") { s.send("down") }
                            }
                        } header: { Text("Свой проект") } footer: {
                            Text("Один доверенный файл с готовыми ARM64-образами. Перед заменой остановите прежний проект. Тома сохраняются.")
                        }.disabled(s.blocked)
                    }
                    if state.busy || s.waiting { ProgressView("Выполняется…") }
                    if !state.result.isEmpty && !state.result.hasPrefix("SSH включён") {
                        Text(state.result).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    if !state.log.isEmpty { Text(state.log).font(.caption.monospaced()).textSelection(.enabled) }
                    Button("Выключить Linux", role: .destructive) { askStop = true }.disabled(s.blocked)
                }
                NativeOCRSection(keepSession: $keepOCR)
                if !s.logs.isEmpty {
                    DisclosureGroup("Журнал загрузки") {
                        Text(s.logs).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }.navigationTitle("QuietDock").tint(mint)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
            lastTouch = .now
        })
        .overlay {
            if s.dimmed {
                Color.black.ignoresSafeArea()
                    .accessibilityLabel("Вернуть яркость")
                    .onTapGesture { lastTouch = .now; s.dimmed = false }
            }
        }
        .statusBarHidden(s.dimmed)
        .persistentSystemOverlays(s.dimmed ? .hidden : .automatic)
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            s.adjustHeat()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.proximityStateDidChangeNotification)) { _ in
            s.proximityChanged()
        }
        .onChange(of: s.dimmed) { _, dimmed in
            if !dimmed { lastTouch = .now }
            s.updateDisplay(foreground: phase == .active)
            s.watchProximity(dimmed && proximityDim && phase == .active && s.active)
        }
        .onChange(of: phase) { _, newPhase in
            if s.active {
                // Proximity blanking may temporarily make the scene inactive.
                if newPhase == .background { s.watchProximity(false) }
                if newPhase == .active {
                    s.monitor.window.stop()
                    s.recheckForwarding()
                    s.watchProximity(s.dimmed && proximityDim)
                }
                s.updateDisplay(foreground: newPhase == .active)
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            if !once {
                publicKey = s.macKey
                if s.auto {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled else { return }
                    if s.auto { s.start() }
                }
                once = true
            }
            lastTouch = .now
            while !Task.isCancelled {
                if !keepOCR && !askStop && !importFile { s.checkRenewal() }
                s.tick()
                if !s.ready || s.blocked || !s.message.isEmpty || askStop || importFile ||
                    (s.network == .ssh && s.sshConfirmation.isEmpty) {
                    lastTouch = .now
                } else if automaticDim && !s.dimmed && lastTouch.duration(to: .now) >= .seconds(60) {
                    s.dimmed = true
                }
                try? await Task.sleep(nanoseconds: s.dimmed && !s.memoryTest ? 15_000_000_000 : 4_000_000_000)
            }
        }
        .confirmationDialog("Остановить Docker и выключить Linux?", isPresented: $askStop) {
            Button("Выключить", role: .destructive) { s.send("shutdown") }
        }
        .fileImporter(isPresented: $importFile, allowedContentTypes: [.data]) { choice in
            switch choice {
            case .success(let url): s.importProject(url)
            case .failure(let e): s.message = e.localizedDescription
            }
        }
    }
}
