import Foundation

/// Walks nested JSON without trapping when a devicectl version drops or renames a field.
struct JSON {
    let value: Any?
    init(_ value: Any?) { self.value = value }
    init(data: Data?) { value = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } }
    subscript(key: String) -> JSON { JSON((value as? [String: Any])?[key]) }
    var string: String? { value as? String }
    var bool: Bool? { value as? Bool }
    var int: Int? { value as? Int }
    var double: Double? { value as? Double }
    var array: [JSON]? { (value as? [Any])?.map(JSON.init) }
    var keys: [String] { (value as? [String: Any]).map { Array($0.keys) } ?? [] }
}

/// A physical iPhone or iPad from `devicectl list devices`.
struct Device {
    var name: String?
    var udid: String?
    /// CoreDevice's own identifier, for the rare entry without a UDID.
    var identifier: String?
    /// Everything `--device` may match. Never printed.
    var aliases: [String]
    var kind: String
    var model: String?
    var osVersion: String?
    var pairing: String?
    var state: String?
    var transport: String?
    var developerMode: Bool?
    var lastConnection: Double

    var reachable: Bool { state != nil && state != "unavailable" }

    /// Reads the current `properties` block and falls back to the deprecated one older Xcodes write.
    init?(_ json: JSON) {
        let new = json["properties"]
        let oldHardware = json["hardwareProperties"], oldDevice = json["deviceProperties"], oldLink = json["connectionProperties"]
        let hardware = new["hardware"].value != nil ? new["hardware"] : oldHardware
        let link = new["connection"].value != nil ? new["connection"] : oldLink
        // Older versions list physical devices only and have no `reality`.
        guard (hardware["reality"].string ?? "physical") == "physical",
              let kind = hardware["deviceType"].string, ["iPhone", "iPad"].contains(kind) else { return nil }
        self.kind = kind
        name = new["state"]["name"].string ?? oldDevice["name"].string
        udid = hardware["udid"].string
        identifier = json["identifier"].string
        let ecid = hardware["ecid"].value.map { "\($0)" }
        aliases = [name, udid, identifier, hardware["serialNumber"].string, ecid].compactMap { $0 }
        model = hardware["marketingName"].string ?? oldHardware["marketingName"].string
        osVersion = new["software"]["osVersionNumber"]["stringValue"].string ?? oldDevice["osVersionNumber"].string
        pairing = link["pairingState"].string ?? oldLink["pairingState"].string
        state = link["state"].string ?? link["tunnelState"].string ?? oldLink["tunnelState"].string
        transport = link["transportType"].string ?? oldLink["transportType"].string
        let modes = new["state"]["developerModeStatus"].keys + [oldDevice["developerModeStatus"].string].compactMap { $0 }
        developerMode = modes.contains("enabled") ? true : modes.contains("disabled") ? false : nil
        lastConnection = link["lastConnectionDate"].double
            ?? link["lastConnectionDate"].string.flatMap(Self.date) ?? 0
    }

    private static func date(_ text: String) -> Double? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: text)?.timeIntervalSinceReferenceDate
    }
}

/// An iPhone or iPad the Mac sees on USB, whether or not devicectl knows it.
struct USBDevice {
    var kind: String
    /// The UDID without its dash; used only to match against the device list. Never printed.
    var serial: String?

    static func parse(_ data: Data) -> [USBDevice]? {
        if data.isEmpty { return [] }
        guard let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else { return nil }
        return entries.compactMap { entry in
            guard entry["idVendor"] as? Int == 0x05AC,
                  let product = (entry["USB Product Name"] ?? entry["kUSBProductString"]) as? String,
                  ["iPhone", "iPad"].contains(product) else { return nil }
            return USBDevice(kind: product, serial: (entry["USB Serial Number"] ?? entry["kUSBSerialNumberString"]) as? String)
        }
    }

    func matches(_ device: Device) -> Bool {
        guard let serial, let udid = device.udid else { return false }
        return plain(serial) == plain(udid)
    }

    private func plain(_ text: String) -> String { text.replacingOccurrences(of: "-", with: "").lowercased() }
}

extension CommandResult {
    /// `CoreDeviceError 1000`, from the outermost error. The message itself can quote a device name, so it is not used.
    var errorCode: String? {
        let error = JSON(data: json)["error"]
        guard let domain = error["domain"].string, let code = error["code"].int else { return nil }
        return "\(domain.split(separator: ".").last ?? "error") \(code)"
    }

    func mentions(_ text: String) -> Bool {
        let body = stderr + (json.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        return body.range(of: text, options: .caseInsensitive) != nil
    }
}

func major(_ version: String?) -> Int? { version?.split(separator: ".").first.flatMap { Int($0) } }
