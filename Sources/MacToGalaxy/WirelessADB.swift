import Foundation
import Network

struct WirelessError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct WirelessDevice: Identifiable, Equatable {
    let id: String
    let model: String

    private static let suffix = "._adb-tls-connect._tcp"

    private init(id: String, model: String) {
        self.id = id
        self.model = model
    }

    // ADB also lists USB phones, emulators and legacy TCP sessions.
    static func connected(in output: String, endpoint: String? = nil) -> [WirelessDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { row in
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            let id = String(fields[0])
            let name = id.dropLast(suffix.count)
            let tls = id.hasSuffix(suffix) && !name.isEmpty && name.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
            }
            guard tls || (id == endpoint && validEndpoint(id)) else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }?.dropFirst(6)
            return WirelessDevice(id: id, model: model.map { $0.replacingOccurrences(of: "_", with: " ") } ?? "Android")
        }
    }

    static func validEndpoint(_ address: String) -> Bool {
        let fields = address.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, let ip = IPv4Address(String(fields[0])),
              let port = UInt16(fields[1]), String(port) == fields[1],
              port > 1023, port != 5555 else { return false }
        let bytes = ip.rawValue
        guard bytes.map({ String($0) }).joined(separator: ".") == fields[0] else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
    }

    static func service(_ name: String, type: String, in output: String) -> String? {
        for row in output.split(whereSeparator: \.isNewline) {
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields[0] == name, fields[1] == type else { continue }
            let address = String(fields[2])
            if validEndpoint(address) { return address }
        }
        return nil
    }

    static func matches(_ device: WirelessDevice, guid: String) -> Bool {
        device.id == guid + suffix
    }

    static func validCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
    }
}

struct WirelessQR {
    let name = "studio-" + UUID().uuidString.prefix(10)
    let password = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    var payload: String { "WIFI:T:ADB;S:\(name);P:\(password);;" }
}

extension ScreenMirroring {
    func findWirelessDevices() async throws -> [WirelessDevice] {
        // A newly started ADB server needs a moment to discover paired devices over mDNS.
        var devices = try await wirelessDevices(endpoint: lastEndpoint)
        for _ in 0..<3 {
            if !devices.isEmpty { break }
            try await Task.sleep(for: .milliseconds(500))
            devices = try await wirelessDevices(endpoint: lastEndpoint)
        }
        return devices
    }

    private func wirelessDevices(endpoint: String? = nil) async throws -> [WirelessDevice] {
        let (status, output) = try await adb(["devices", "-l"])
        guard status == 0 else { throw WirelessError("무선 기기 목록을 불러오지 못했습니다.") }
        return WirelessDevice.connected(in: output, endpoint: endpoint)
    }

    func waitForScan(_ qr: WirelessQR) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(120)
        repeat {
            let (status, output) = try await adb(["mdns", "services"])
            guard status == 0 else { throw WirelessError("자동 검색을 사용할 수 없습니다. 페어링 코드를 사용하세요.") }
            if let address = WirelessDevice.service(qr.name, type: "_adb-tls-pairing._tcp", in: output) {
                return address
            }
            try await Task.sleep(for: .seconds(1))
        } while ContinuousClock.now < deadline
        throw WirelessError("QR 코드가 만료됐습니다. 새 QR 코드를 열거나 페어링 코드를 사용하세요.")
    }

    func pairWireless(_ address: String, password: String) async throws -> WirelessDevice? {
        let qr = password.utf8.count == 32 && password.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
        guard WirelessDevice.validEndpoint(address), qr || WirelessDevice.validCode(password) else {
            throw WirelessError("갤럭시의 페어링 주소와 코드를 확인하세요.")
        }
        let (status, reply) = try await adb(["pair", address], input: password)
        let success = "Successfully paired to \(address)"
        guard status == 0, reply.contains(success + " ") || reply.hasSuffix(success) else {
            throw WirelessError("페어링하지 못했습니다. 같은 Wi-Fi인지 확인하고 새 코드로 다시 시도하세요.")
        }
        // The pairing port is temporary. Only use the new device's connection service.
        guard let marker = reply.range(of: "[guid="),
              let end = reply[marker.upperBound...].firstIndex(of: "]") else { return nil }
        let guid = String(reply[marker.upperBound..<end])
        for attempt in 0..<8 {
            let devices = try await wirelessDevices()
            if let paired = devices.first(where: { WirelessDevice.matches($0, guid: guid) }) { return paired }
            if attempt == 3 {
                let (status, services) = try await adb(["mdns", "services"])
                if status == 0, let target = WirelessDevice.service(guid, type: "_adb-tls-connect._tcp", in: services),
                   target.split(separator: ":").first == address.split(separator: ":").first {
                    do { return try await connectWireless(target) }
                    catch is WirelessError { return nil }
                }
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    func connectWireless(_ address: String) async throws -> WirelessDevice {
        guard WirelessDevice.validEndpoint(address) else {
            throw WirelessError("갤럭시의 무선 디버깅 화면에 표시된 사설 IPv4 주소와 포트를 입력하세요.")
        }
        let (status, message) = try await adb(["connect", address])
        guard status == 0, message == "connected to \(address)" || message == "already connected to \(address)" else {
            throw WirelessError("기기에 연결하지 못했습니다. 페어링 여부와 무선 디버깅 화면의 연결 주소를 확인하세요.")
        }
        for _ in 0..<6 {
            if let device = try await wirelessDevices(endpoint: address).first(where: { $0.id == address }) {
                return device
            }
            try await Task.sleep(for: .milliseconds(400))
        }
        throw WirelessError("무선 디버깅 연결을 확인하지 못했습니다. 페어링 창과 기본 화면의 포트가 다릅니다.")
    }
}
