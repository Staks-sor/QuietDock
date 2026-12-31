// SPDX-License-Identifier: GPL-2.0-or-later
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
}
