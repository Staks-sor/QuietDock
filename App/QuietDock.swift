// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import MetalKit
import UniformTypeIdentifiers

struct Container: Decodable, Identifiable {
    let id, name, state, image: String
}
struct Snapshot: Decodable {
    let version, result, log: String
    let busy, installed: Bool
    let containers: [Container]
}
struct Request: Encodable {
    let op: String
    var body: String?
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
    @Published var message = ""
    @Published var logs = ""
    @Published var address = ""
    @Published var sshConfirmation = ""
    @Published var waiting = false
    @Published var thermal = "—"
    @Published var ocrReady = false
    private var ocrRunning = false
    @Published var dimmed = false
    @Published var stopping = false
    @Published var ram = UserDefaults.standard.integer(forKey: "ram") == 0 ? 768 : UserDefaults.standard.integer(forKey: "ram") {
        didSet { UserDefaults.standard.set(ram, forKey: "ram") }
    }
    enum Network { case local, http, ssh }
    @Published var network: Network = ProcessInfo.processInfo.arguments.contains("--ssh") ? .ssh : .local
    @Published var auto = UserDefaults.standard.bool(forKey: "auto") {
        didSet { UserDefaults.standard.set(auto, forKey: "auto") }
    }
    private var view: MTKView?
    private var inFlight = false
    private var throttled = false
    private var since = Date()
    private let queue = DispatchQueue(label: "quietdock.vsock", qos: .utility)
    var ready: Bool { snapshot?.version.isEmpty == false }
    var blocked: Bool { waiting || stopping || snapshot?.busy == true }
    var label: String {
        if stopped { return "Система остановлена" }
        if stopping { return "Выключение Ubuntu" }
        if !active { return "Сервер выключен" }
        if ready { return "Docker работает" }
        return snapshot == nil ? "Ожидание Ubuntu" : "Ожидание Docker"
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
        if let reason = QDPrepare({ [weak self] line in
            DispatchQueue.main.async {
                guard let self else { return }
                self.logs = String((self.logs + line).suffix(12000))
            }
        }, memory, network == .http, network == .ssh) { message = reason; return }
        let surface = MTKView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), device: gpu)
        surface.isPaused = true
        surface.autoResizeDrawable = false
        surface.drawableSize = CGSize(width: 640, height: 480)
        view = surface
        active = true
        since = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        let worker = Thread { [weak self] in
            let code = QDBoot(surface, image, disk, memory)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.active = false
                self.stopped = true
                self.snapshot = nil
                self.dimmed = false
                self.stopping = false
                self.message = "Kernarium завершён, код \(code). Для нового запуска снова откройте приложение после полного закрытия."
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        worker.name = "uml-launcher"
        worker.start()
    }
    func tick() {
        let state = ProcessInfo.processInfo.thermalState
        let previous = thermal
        switch state {
        case .nominal: thermal = "Норма"
        case .fair: thermal = "Тёплый"
        case .serious: thermal = "Нагрев"
        case .critical: thermal = "Критично"
        @unknown default: thermal = "—"
        }
        if active {
            let reduce = state == .serious || state == .critical
            if reduce != throttled && QDThrottle(reduce) > 0 { throttled = reduce }
            if throttled { thermal += " · низкий приоритет CPU" }
        }
        if previous != thermal { NSLog("QuietDock thermal: %@", thermal) }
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
    func send(_ op: String, body: String? = nil) {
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
                    }
                    if Date().timeIntervalSince(self.since) > 90 {
                        self.message = "Нет связи с Ubuntu. Проверьте журнал загрузки."
                    } else if self.message.hasPrefix("Нет связи") { self.message = "" }
                } else {
                    self.waiting = false
                    let result = reply.flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
                    if result?.ok != true {
                        self.message = result?.error ?? "Нет подтверждения операции. Проверьте состояние."
                    } else if op == "shutdown" {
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
            Dashboard(s: server).preferredColorScheme(.dark)
        }
    }
}

struct Dashboard: View {
    @ObservedObject var s: Server
    @State private var importFile = false
    @State private var publicKey = ""
    @State private var askStop = false
    @State private var once = false
    @Environment(\.scenePhase) private var phase
    private let mint = Color(red: 0.39, green: 0.92, blue: 0.77)
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(s.label, systemImage: s.ready ? "checkmark.circle.fill" : "server.rack")
                        .font(.title3.bold()).foregroundStyle(s.ready ? mint : Color.secondary)
                    LabeledContent("Ubuntu 24.04", value: "ARM64 · \(s.ram) МиБ")
                    LabeledContent("Тепловой режим", value: s.thermal)
                    if s.active {
                        LabeledContent("Apple Vision · OCR", value: s.ocrReady ? "Подключено" : "Ожидание")
                    }
                    if let state = s.snapshot, s.ready {
                        LabeledContent("Docker Engine", value: state.version)
                    }
                    if s.active {
                        if s.network == .ssh && s.sshConfirmation.isEmpty {
                            Text("SSH ещё не включён. После загрузки нажмите «Включить SSH по ключу» ниже.")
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
                    }
                } header: { Text("Узел 01  /  iPhone") }
                if s.active || s.stopped { Toggle("Запуск при открытии", isOn: $s.auto) }
                if !s.active && !s.stopped {
                    Section {
                        Picker("Память Linux", selection: $s.ram) {
                            ForEach([512, 768, 1024, 1536], id: \.self) { Text("\($0) МиБ") }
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
                                Text("SSH включён до выключения Ubuntu. Отпечаток сервера")
                                if let hash = s.sshConfirmation.split(whereSeparator: { $0.isWhitespace })
                                    .first(where: { $0.hasPrefix("SHA256:") }) {
                                    Text(String(hash)).font(.caption.monospaced()).lineLimit(1)
                                        .minimumScaleFactor(0.5).textSelection(.enabled)
                                }
                            }
                        } header: { Text("Доступ к Ubuntu") } footer: {
                            if s.sshConfirmation.isEmpty {
                                Text("Проверьте или вставьте открытый ключ Mac из файла .pub. Он даёт права root в Ubuntu до её выключения.")
                            } else {
                                Text("Перед первым входом сверьте отпечаток с показанным на Mac.")
                            }
                        }
                    }
                    if s.ready {
                        Section("Контейнеры · \(state.containers.count)") {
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
                    Button("Выключить Ubuntu", role: .destructive) { askStop = true }.disabled(s.blocked)
                }
                if !s.logs.isEmpty {
                    DisclosureGroup("Журнал загрузки") {
                        Text(s.logs).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }.navigationTitle("QuietDock").tint(mint)
        }
        .overlay {
            if s.dimmed {
                Color.black.ignoresSafeArea().overlay(Text("QuietDock  ·  \(s.thermal)").font(.caption).foregroundStyle(.gray))
                    .onTapGesture { s.dimmed = false }
            }
        }
        .task {
            if !once {
                once = true
                let url = URL.libraryDirectory.appending(path: "QuietDock/mac.pub")
                if let key = try? String(contentsOf: url, encoding: .utf8), key.hasPrefix("ssh-ed25519 ") {
                    publicKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if s.auto {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if s.auto && !Task.isCancelled { s.start() }
                }
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                s.tick()
                try? await Task.sleep(nanoseconds: s.dimmed ? 15_000_000_000 : 4_000_000_000)
            }
        }
        .confirmationDialog("Остановить Docker и выключить Ubuntu?", isPresented: $askStop) {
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
