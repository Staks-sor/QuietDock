// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

struct Renewal: Decodable {
    let id: UUID
    let issued: Int

    // 03:00–05:00 Moscow. Reserve the last five minutes for installation.
    func valid(at now: Int) -> Bool {
        issued <= now && issued >= now - 45 && issued % 86400 < 6900 && now % 86400 < 6900
    }

    static func take() -> UUID? {
        let path = URL.cachesDirectory.appending(path: "quietdock-renew.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        defer { try? FileManager.default.removeItem(at: path) }
        guard let request = try? JSONDecoder().decode(Self.self, from: data),
              request.valid(at: Int(Date().timeIntervalSince1970)) else { return nil }
        return request.id
    }
}
