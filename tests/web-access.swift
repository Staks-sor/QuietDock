// SPDX-License-Identifier: GPL-2.0-or-later
@main struct WebAccessTests {
    static func main() {
        for ip in ["10.1.1.2", "172.16.0.2", "172.31.255.3", "192.168.254.123"] {
            precondition(WebAccess.binding(wifi: ip, approved: ip, ssh: true) == ip)
            precondition(WebAccess.binding(wifi: ip, approved: nil, ssh: true) == nil)
            precondition(WebAccess.binding(wifi: ip, approved: "10.1.1.3", ssh: true) == nil)
            precondition(WebAccess.binding(wifi: ip, approved: ip, ssh: false) == nil)
        }
        for ip in ["0.0.0.0", "127.0.0.1", "172.15.0.2", "172.32.0.3", "192.169.0.5",
                   "169.254.1.2", "10.0.0.256", "10..1.1", "8.8.8.8", "::1"] {
            precondition(WebAccess.binding(wifi: ip, approved: ip, ssh: true) == nil)
        }
        precondition(WebAccess.binding(wifi: nil, approved: nil, ssh: true) == nil)
        print("Web access OK")
    }
}
