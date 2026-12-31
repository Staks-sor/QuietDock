// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UniformTypeIdentifiers
import os

// One synchronous invocation per batch. Only the result array is shared.
final class NativeOCR: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [String?]
    private let progress: @Sendable (Int) -> Void
    private var finished = 0

    init(count: Int, progress: @escaping @Sendable (Int) -> Void) {
        results = Array(repeating: nil, count: count)
        self.progress = progress
    }

    private func receive(_ i: Int, _ data: Data) {
        let json = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: VisionOCR.recognize(data))) as? [String: Any]
        let text = json?["text"] as? String ?? "⚠ " + (json?["error"] as? String ?? "Проверьте доступ к файлу и размер до 8 МиБ.")
        let missing = json?["incomplete_rows"] as? [String] ?? []
        let recovered = json?["recovered_rows"] as? [String] ?? []
        var notes = ""
        if !missing.isEmpty { notes += "⚠ Проверьте неполные строки (\(missing.count)).\n" }
        if !recovered.isEmpty { notes += "Перепроверено строк по снимку: \(recovered.count).\n" }
        lock.lock()
        results[i] = notes + text
        finished += 1
        progress(finished)
        lock.unlock()
    }

    static func capacity() -> UInt32 {
        qd_capacity(Int32(ProcessInfo.processInfo.thermalState.rawValue),
                    UInt64(os_proc_available_memory()) >> 20)
    }

    static func run(_ urls: [URL], workers: UInt32,
                    progress: @escaping @Sendable (Int) -> Void = { _ in }) -> [String] {
        guard !urls.isEmpty, urls.count <= 32 else { return [] }
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let batch = NativeOCR(count: urls.count, progress: progress)
        let paths = Array(urls.map(\.path).joined(separator: "\0").utf8)
        paths.withUnsafeBufferPointer { buf in
            qd_batch(buf.baseAddress!, buf.count, workers, Unmanaged.passUnretained(batch).toOpaque(),
                     { NativeOCR.capacity() }, { context, index, bytes, length in
                autoreleasepool {
                    let owner = Unmanaged<NativeOCR>.fromOpaque(context).takeUnretainedValue()
                    owner.receive(index, Data(bytes: bytes, count: length))
                }
            })
        }
        return batch.results.map { $0 ?? "⚠ Пауза из-за нагрева или нехватки памяти. Повторите позже." }
    }
}

struct NativeOCRSection: View {
    @Binding var keepSession: Bool
    @State private var choosing = false
    @State private var running = false
    @State private var done = 0
    @State private var count = 0
    @State private var text = ""

    var body: some View {
        Section {
            Button("Выбрать документы", systemImage: "doc.viewfinder") { choosing = true }
                .disabled(running)
            if running { ProgressView("Обработано \(done) из \(count)", value: Double(done), total: Double(count)) }
            if !text.isEmpty {
                ShareLink(item: text) { Label("Поделиться текстом", systemImage: "square.and.arrow.up") }
                DisclosureGroup("Результат") {
                    Text(text).font(.caption).textSelection(.enabled)
                }
                Button("Очистить результат") { text = "" }
            }
        } header: {
            Text("OCR на iPhone · Rust и Apple Vision")
        } footer: {
            Text("До 32 файлов JPEG или PNG, каждый до 8 МиБ. Работает и при выключенном Linux. Оставьте приложение открытым.")
        }
        .onChange(of: choosing || running || !text.isEmpty) { _, keep in keepSession = keep }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.jpeg, .png], allowsMultipleSelection: true) { result in
            switch result {
            case .failure(let error): text = error.localizedDescription
            case .success(let files):
                guard !files.isEmpty, files.count <= 32 else { text = "Выберите от 1 до 32 файлов."; return }
                count = files.count
                done = 0
                text = ""
                running = true
                Task { @MainActor in
                    let output = await Task.detached(priority: .userInitiated) {
                        NativeOCR.run(files, workers: 2) { n in
                            Task { @MainActor in done = max(done, n) }
                        }
                    }.value
                    text = zip(files, output).map { $0.lastPathComponent + "\n" + $1 }.joined(separator: "\n\n")
                    running = false
                }
            }
        }
    }
}
