// SPDX-License-Identifier: GPL-2.0-or-later
enum WebAccess {
    // Bind only to a private IPv4 address explicitly selected on Wi-Fi.
    static func privateIP(_ address: String?) -> String? {
        guard let address else { return nil }
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        guard parts.count == 4, bytes.count == 4,
              bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 192 && bytes[1] == 168) else { return nil }
        return address
    }

    static func binding(wifi: String?, approved: String?, ssh: Bool) -> String? {
        guard ssh, wifi == approved else { return nil }
        return privateIP(wifi)
    }
}
