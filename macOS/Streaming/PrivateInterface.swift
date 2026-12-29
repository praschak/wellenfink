import Darwin
import Foundation
import Network

struct PrivateInterface {
    let interface: NWInterface
    let address: String
}

enum PrivateInterfaceSelector {
    static func select(from path: NWPath) -> PrivateInterface? {
        var pointers: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointers) == 0 else { return nil }
        defer { freeifaddrs(pointers) }
        var fallback: PrivateInterface?
        var cursor = pointers
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let address = current.pointee.ifa_addr,
                  let name = String(cString: current.pointee.ifa_name, encoding: .utf8),
                  let interface = path.availableInterfaces.first(where: { $0.name == name }) else { continue }
            if address.pointee.sa_family == UInt8(AF_INET) {
                var value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let numeric = UInt32(bigEndian: value.s_addr)
                let privateAddress = numeric & 0xff000000 == 0x0a000000
                    || numeric & 0xfff00000 == 0xac100000
                    || numeric & 0xffff0000 == 0xc0a80000
                    || numeric & 0xffff0000 == 0xa9fe0000
                guard privateAddress else { continue }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &value, &buffer, UInt32(INET_ADDRSTRLEN)) != nil else { continue }
                return PrivateInterface(interface: interface, address: networkText(buffer))
            }
            if address.pointee.sa_family == UInt8(AF_INET6), fallback == nil {
                var value = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: &value) { Array($0) }
                let privateAddress = bytes[0] & 0xfe == 0xfc
                    || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
                guard privateAddress else { continue }
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &value, &buffer, UInt32(INET6_ADDRSTRLEN)) != nil else { continue }
                var text = networkText(buffer)
                if bytes[0] == 0xfe { text += "%" + name }
                fallback = PrivateInterface(interface: interface, address: text)
            }
        }
        return fallback
    }
}


private func networkText(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}
