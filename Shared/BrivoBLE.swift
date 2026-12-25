import CoreBluetooth
import Foundation

/// Opens one Brivo BLE reader: find it by the serial it advertises, connect, write one signed 36-byte command, read the reply.
/// Every CoreBluetooth call and callback runs on `queue`, which owns all mutable state.
nonisolated final class BrivoBLE: NSObject, @unchecked Sendable, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let service = CBUUID(string: "3420D81A-AF2C-11E5-BF7F-FEFF819CDC9F")
    static let characteristic = CBUUID(string: "EE8732B3-2D52-409B-9084-70AD31F6C790")
    static let endOfTransmission: [UInt8] = [0x00, 0xFE, 0x00, 0x0C, 0x43]

    static func unlock(serial: String, accessPointID: Int, credential: BrivoBLECredential) async throws {
        try await BrivoBLE(serial: serial, command: command(credential: credential, accessPointID: accessPointID, date: .now)).run()
    }

    private let queue = DispatchQueue(label: "com.tristankreindler.Tratis.ble")
    private let serial: String
    private let command: Data
    private let start = ContinuousClock.now
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var data: CBCharacteristic?
    private var continuation: CheckedContinuation<Void, Error>?
    private var done = false
    private var deadline = 0
    private var retries = 1
    private var acknowledged = false

    private init(serial: String, command: [UInt8]) {
        self.serial = serial.uppercased()
        self.command = Data(command)
    }

    private func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { self.start(continuation) }
            }
        } onCancel: {
            queue.async { self.finish(CancellationError()) }
        }
    }

    private func start(_ continuation: CheckedContinuation<Void, Error>) {
        guard !done else { return continuation.resume(throwing: CancellationError()) } // cancelled before starting
        self.continuation = continuation
        central = CBCentralManager(delegate: self, queue: queue)
        // Long enough for the first-run Bluetooth permission prompt.
        expire(in: 30, with: APIError.failed("Bluetooth isn't ready. Try again."))
    }

    /// Ends the session once: stops scanning, drops the connection and resumes the caller.
    private func finish(_ error: Error?) {
        guard !done else { return }
        done = true
        deadline += 1
        if central?.isScanning == true { central?.stopScan() }
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central?.delegate = nil
        log(error.map { "failed: \($0.localizedDescription)" } ?? "unlocked")
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }

    /// Finishes with `error` (or success if `nil`) unless the next step starts first.
    private func expire(in seconds: Double, with error: Error?) {
        deadline += 1
        let mine = deadline
        queue.asyncAfter(deadline: .now() + seconds) { if self.deadline == mine { self.finish(error) } }
    }

    private static let stalled = APIError.failed("The door stopped responding. Try again.")

    private func log(_ message: String) {
        Diagnostics.shared.log("BLE \(message) · \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
    }

    private func write(_ value: Data) {
        guard let peripheral, let data else { return }
        peripheral.writeValue(value, for: data, type: .withoutResponse)
    }

    // MARK: Central

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn where peripheral == nil:
            log("scanning")
            // Not filtered by service: the serial arrives as service data, apart from the advertised services.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            expire(in: 10, with: APIError.failed("Couldn't find the door nearby. Move closer and try again."))
        case .poweredOff: finish(APIError.failed("Turn on Bluetooth to unlock this door."))
        case .unauthorized: finish(APIError.failed("Allow Bluetooth for Tratis in Settings to unlock this door."))
        case .unsupported: finish(APIError.failed("This device can't unlock Bluetooth doors."))
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard self.peripheral == nil, Self.matches(advertisementData, serial: serial) else { return }
        log("found reader, RSSI \(rssi)")
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
        expire(in: 5, with: Self.stalled)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.service])
        expire(in: 5, with: Self.stalled)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish(APIError.failed("Couldn't connect to the door. Try again."))
    }

    /// Readers may hang up right after accepting the command.
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        finish(acknowledged ? nil : APIError.failed("The door disconnected. Try again."))
    }

    // MARK: Peripheral

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            return finish(APIError.failed("That reader doesn't offer Brivo unlocking."))
        }
        peripheral.discoverCharacteristics([Self.characteristic], for: service)
        expire(in: 5, with: Self.stalled)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let data = service.characteristics?.first(where: { $0.uuid == Self.characteristic }) else {
            return finish(APIError.failed("That reader doesn't offer Brivo unlocking."))
        }
        self.data = data
        peripheral.setNotifyValue(true, for: data)
        expire(in: 5, with: Self.stalled)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return finish(Self.stalled) }
        log("writing, max \(peripheral.maximumWriteValueLength(for: .withoutResponse)) bytes")
        write(command)
        expire(in: 5, with: Self.stalled)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.characteristic, let reply = characteristic.value?.first else { return }
        log("reply \(String(format: "%02X", reply))")
        if acknowledged { return finish(nil) }
        switch reply {
        case 0x00:
            acknowledged = true
            write(Data(Self.endOfTransmission))
            expire(in: 1.5, with: nil) // the reader's closing 0x00 is a courtesy
        case 0x10 where retries > 0:
            retries -= 1
            write(command)
            expire(in: 5, with: Self.stalled)
        case 0x01: finish(APIError.failed("The door didn't receive the command. Try again."))
        case 0x02: finish(APIError.failed("The door rejected the command. Try again."))
        default: finish(APIError.failed("The door refused to unlock (code \(reply))."))
        }
    }

    /// The reader advertises its 8-byte serial as service data for the Brivo service (uppercase hex here).
    /// The `BRVO` name and the service data can come in separate packets, so either is enough.
    static func advertisedSerials(_ advertisement: [String: Any]) -> [String] {
        let serviceData = advertisement[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let candidates = advertisement[CBAdvertisementDataLocalNameKey] as? String == "BRVO"
            ? Array(serviceData.values) : serviceData[service].map { [$0] } ?? []
        return candidates.map { data in data.map { String(format: "%02X", $0) }.joined() }
    }

    static func matches(_ advertisement: [String: Any], serial: String) -> Bool {
        advertisedSerials(advertisement).contains(serial.uppercased())
    }
}

// MARK: Command

nonisolated extension BrivoBLE {
    /// `yyyy-MM-ddTHH:mm:{00|30}Z:<credential>:<accessPointID>`: the reader accepts the current 30-second window.
    static func payload(credential: String, accessPointID: Int, date: Date) -> String {
        let window = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 30).rounded(.down) * 30)
        return "\(window.formatted(.iso8601)):\(credential):\(accessPointID)"
    }

    /// `00 F1 len [7B len [D0 01 00 userID accessPointID shake128(payload)[0..<16]] crc] crc` = 36 bytes.
    static func command(credential: BrivoBLECredential, accessPointID: Int, date: Date) -> [UInt8] {
        let payload = payload(credential: credential.credential, accessPointID: accessPointID, date: date)
        let record: [UInt8] = [0x01, 0x00] + bigEndian(credential.userID) + bigEndian(accessPointID) + shake128(Array(payload.utf8), count: 16)
        let innerBody = [UInt8(truncatingIfNeeded: record.count * 8)] + record
        let inner = innerBody + crc16(innerBody, isCredential: true)
        let tlv = [0x7B, UInt8(inner.count)] + inner
        let outer = [0x00, 0xF1, UInt8(tlv.count)] + tlv
        return outer + crc16(outer, isCredential: false)
    }

    private static func bigEndian(_ value: Int) -> [UInt8] {
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).bigEndian, Array.init)
    }

    /// CRC-16/CCITT seeded 0x6363, laid out as the Brivo SDK does: its minimal little-endian bytes (reversed for
    /// the credential record), left-padded to 4 and sliced to the last 2. So a CRC under 256 is `[00, lo]` either way.
    static func crc16(_ data: [UInt8], isCredential: Bool) -> [UInt8] {
        var c: UInt16 = 0x6363
        for byte in data {
            let i = UInt16(byte) ^ (c & 0xFF)
            let g = i ^ ((i << 4) & 0xFF)
            c = (((c >> 8) | (g << 8)) ^ (g >> 4)) ^ (g << 3)
        }
        let (lo, hi) = (UInt8(c & 0xFF), UInt8(c >> 8))
        return c < 256 ? [0x00, lo] : isCredential ? [hi, lo] : [lo, hi]
    }
}

// MARK: SHAKE128 (FIPS 202)

/// The first `count` bytes of SHAKE128(`message`): Keccak-f[1600], rate 168, domain bits 0x1F.
nonisolated func shake128(_ message: [UInt8], count: Int) -> [UInt8] {
    let rate = 168
    var padded = message + [0x1F] + [UInt8](repeating: 0, count: rate - 1 - message.count % rate)
    padded[padded.count - 1] |= 0x80
    var state = [UInt64](repeating: 0, count: 25)
    for block in stride(from: 0, to: padded.count, by: rate) {
        for lane in 0..<rate / 8 {
            for byte in 0..<8 { state[lane] ^= UInt64(padded[block + lane * 8 + byte]) << (8 * byte) }
        }
        keccakF(&state)
    }
    var output: [UInt8] = []
    while true {
        for i in 0..<rate {
            output.append(UInt8(truncatingIfNeeded: state[i / 8] >> (8 * (i % 8))))
            if output.count == count { return output }
        }
        keccakF(&state)
    }
}

/// Lanes are indexed `x + 5y`.
nonisolated private func keccakF(_ a: inout [UInt64]) {
    let rho = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14]
    let roundConstants: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    let rotl = { (v: UInt64, n: Int) in n == 0 ? v : v << n | v >> (64 - n) }
    for rc in roundConstants {
        // θ
        let c = (0..<5).map { x in a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20] }
        for x in 0..<5 {
            let d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1)
            for y in stride(from: 0, to: 25, by: 5) { a[y + x] ^= d }
        }
        // ρ and π
        var b = [UInt64](repeating: 0, count: 25)
        for x in 0..<5 {
            for y in 0..<5 { b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(a[x + 5 * y], rho[x + 5 * y]) }
        }
        // χ and ι
        for y in stride(from: 0, to: 25, by: 5) {
            for x in 0..<5 { a[y + x] = b[y + x] ^ (~b[y + (x + 1) % 5] & b[y + (x + 2) % 5]) }
        }
        a[0] ^= rc
    }
}
