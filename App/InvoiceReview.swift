// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// Flag incomplete rows for this invoice layout. Never infer a missing quantity.
enum InvoiceReview {
    static func incompleteRows(_ text: String) -> [String] {
        var inTable = false
        var rows: [String] = []
        for line in text.split(separator: "\n") {
            if line == "Артикул\tНаименование\tКол-во\tЦена\tСумма" {
                inTable = true
                continue
            }
            if line.hasPrefix("Итого") { inTable = false }
            guard inTable else { continue }
            let cells = line.split(separator: "\t", omittingEmptySubsequences: false)
            if cells.count != 5 || cells.contains(where: { $0.isEmpty }) {
                rows.append(String(line))
            }
        }
        return rows
    }

    // Only a second OCR pass can supply a value. Arithmetic is a veto, never a source.
    static func confirmed(_ original: String, reread: String) -> Bool {
        let old = original.components(separatedBy: "\t")
        let new = reread.components(separatedBy: "\t")
        guard old.count == 4, new.count == 5,
              new[0] == old[0], new[1] == old[1], new[3] == old[2], new[4] == old[3],
              new[2].range(of: #"^[1-9][0-9]{0,6}$"#, options: .regularExpression) != nil,
              let quantity = Int(new[2]) else { return false }
        func cents(_ s: String) -> Int? {
            guard s.range(of: #"^[0-9]{1,9},[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
            return Int(s.replacingOccurrences(of: ",", with: ""))
        }
        guard let price = cents(new[3]), price > 0, let total = cents(new[4]) else { return false }
        return quantity * price == total
    }
}
