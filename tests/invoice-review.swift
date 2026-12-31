// SPDX-License-Identifier: GPL-2.0-or-later
@main
struct ReviewTests {
    static func main() {
        let header = "Артикул\tНаименование\tКол-во\tЦена\tСумма"
        let complete = "12345\tБумага A4\t1\t159,33\t159,33"
        let incomplete = "42084\tНожницы\t293,12\t2051,84"
        let empty = "15120\tБумага цветная\t\t137,61\t1238,49"
        let text = [header, complete, incomplete, empty, "Итого к оплате", "Конец"].joined(separator: "\n")
        precondition(InvoiceReview.incompleteRows(text) == [incomplete, empty])
        precondition(InvoiceReview.incompleteRows(complete).isEmpty)
        let recovered = "42084\tНожницы\t7\t293,12\t2051,84"
        precondition(InvoiceReview.confirmed(incomplete, reread: recovered))
        for bad in ["7", "293,12", "42084", "Ножницы", "2051,84"] {
            let mismatch = recovered.replacingOccurrences(of: bad, with: "2")
            precondition(!InvoiceReview.confirmed(incomplete, reread: mismatch))
        }
        precondition(!InvoiceReview.confirmed(incomplete, reread: recovered + "\nfoo"))
        print("Invoice review OK")
    }
}
