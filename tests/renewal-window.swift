// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main struct TestRenewal {
    static func main() throws {
        let data = Data(#"{"id":"D4FAB8AB-2F9A-46C9-BB61-23AE4B29534B","issued":86401}"#.utf8)
        let request = try JSONDecoder().decode(Renewal.self, from: data)
        precondition(request.valid(at: 86446))
        precondition(!request.valid(at: 86400))
        precondition(!request.valid(at: 86447))
        precondition(!request.valid(at: 86401 + 86400))
        precondition(!Renewal(id: request.id, issued: 6890).valid(at: 6900))
        precondition(!Renewal(id: request.id, issued: 86399).valid(at: 86400))
        print("Renewal window OK")
    }
}
