// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import ImageIO
import Vision
import UniformTypeIdentifiers

enum VisionOCR {
    // Vision may return a table column by column. Cluster nearby baselines
    // before reading each row from left to right. Preserve the raw boxes too.
    private static func readingOrder(_ items: [(CGRect, String)]) -> String {
        var rows: [[(CGRect, String)]] = []
        for item in items.sorted(by: { $0.0.midY > $1.0.midY }) {
            if let anchor = rows.last?.first?.0,
               abs(anchor.midY - item.0.midY) <= 0.55 * max(anchor.height, item.0.height) {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows.map { row in
            row.sorted { $0.0.minX < $1.0.minX }.map { $0.1 }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    static func recognize(_ data: Data) -> Data {
        func failure(_ message: String) -> Data {
            (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message])) ?? Data()
        }
        let start = ProcessInfo.processInfo.systemUptime
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical else {
            return failure("iPhone перегрет. Дождитесь охлаждения.")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.jpeg.identifier, UTType.png.identifier].contains(type),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int,
              let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...12000).contains(w), (1...12000).contains(h), w * h <= 24_000_000 else {
            return failure("Нужен JPEG или PNG до 24 мегапикселей.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            return failure("Не удалось прочитать изображение.")
        }
        do {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false // Preserve part numbers and product codes.
            let supported = try request.supportedRecognitionLanguages()
            guard let ru = supported.first(where: { $0 == "ru" || $0.hasPrefix("ru-") }) else {
                return failure("Русский язык недоступен в Apple Vision на этом устройстве.")
            }
            request.recognitionLanguages = [ru] + supported.filter { $0 == "en-US" }
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            var lines: [[String: Any]] = []
            var items: [(CGRect, String)] = []
            for observation in request.results ?? [] {
                guard let best = observation.topCandidates(1).first else { continue }
                let rect = observation.boundingBox
                items.append((rect, best.string))
                lines.append(["text": best.string, "confidence": best.confidence,
                              "box": [rect.minX, 1 - rect.maxY, rect.width, rect.height]])
            }
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            let text = readingOrder(items)
            let result: [String: Any] = [
                "ok": true, "engine": "Apple Vision", "languages": request.recognitionLanguages,
                "duration_ms": ms, "text": text, "lines": lines,
                "incomplete_rows": InvoiceReview.incompleteRows(text)
            ]
            let reply = try JSONSerialization.data(withJSONObject: result)
            guard reply.count <= 1 << 20 else { return failure("Слишком много текста. Разделите документ.") }
            NSLog("QuietDock OCR: %d observations in %d ms", lines.count, ms)
            return reply
        } catch {
            return failure("Ошибка Apple Vision при распознавании.")
        }
    }
}
