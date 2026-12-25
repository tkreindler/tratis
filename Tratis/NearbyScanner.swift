import CoreBluetooth
import Foundation

/// Smoothed signal per Brivo reader, closest first. Pure, so it can be tested without Bluetooth.
nonisolated struct NearbyTracker {
    enum Proximity: Int, Comparable, Sendable {
        case inRange, near, veryClose

        init(rssi: Double) { self = rssi >= -60 ? .veryClose : rssi >= -75 ? .near : .inRange }

        var bars: Int { rawValue + 2 }
        var label: String { ["In range", "Near", "Very close"][rawValue] }
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    struct Entry: Equatable, Sendable {
        var serial: String
        var rssi: Double
        var lastSeen: Date
        var proximity: Proximity { Proximity(rssi: rssi) }
    }

    static let alpha = 0.35
    /// How much stronger another reader must be to take the hero spot.
    static let swapMargin = 6.0

    private(set) var entries: [String: Entry] = [:]
    private(set) var heroSerial: String?

    /// CoreBluetooth reports 127 (and other non-negative values) when it has no reading.
    mutating func record(serial: String, rssi: Int, at now: Date) {
        guard rssi < 0 else { return }
        let value = Double(rssi)
        let smoothed = entries[serial].map { $0.rssi + Self.alpha * (value - $0.rssi) } ?? value
        entries[serial] = Entry(serial: serial, rssi: smoothed, lastSeen: now)
    }

    mutating func prune(now: Date, timeout: TimeInterval = 5) {
        entries = entries.filter { now.timeIntervalSince($0.value.lastSeen) <= timeout }
    }

    /// Time spent paused (e.g. during a Bluetooth unlock) is not silence.
    mutating func resume(now: Date) {
        for serial in entries.keys { entries[serial]?.lastSeen = now }
    }

    /// Strongest first, but the current hero keeps first place until another reader beats it by `swapMargin`.
    mutating func ranked(matching serials: Set<String>) -> [Entry] {
        var list = entries.values.filter { serials.contains($0.serial) }
            .sorted { $0.rssi != $1.rssi ? $0.rssi > $1.rssi : $0.serial < $1.serial }
        if let i = list.firstIndex(where: { $0.serial == heroSerial }), list[0].rssi - list[i].rssi < Self.swapMargin {
            list.insert(list.remove(at: i), at: 0)
        }
        heroSerial = list.first?.serial
        return list
    }
}

/// Listens for Brivo readers while the app is in front and reports what it heard once a second.
/// Every CoreBluetooth call and callback runs on `queue`, which owns all mutable state.
nonisolated final class NearbyScanner: NSObject, @unchecked Sendable, CBCentralManagerDelegate {
    enum Status: Sendable { case idle, scanning, poweredOff, unauthorized, unsupported }
    struct Sample: Sendable { var serial: String, rssi: Int, date: Date }
    struct Update: Sendable { var status: Status, samples: [Sample] }

    let updates: AsyncStream<Update>
    private let continuation: AsyncStream<Update>.Continuation
    private let queue = DispatchQueue(label: "com.tristankreindler.Tratis.nearby")
    private var central: CBCentralManager?
    private var timer: DispatchSourceTimer?
    private var active = false
    private var paused = false
    private var samples: [Sample] = []

    override init() {
        (updates, continuation) = AsyncStream.makeStream()
        super.init()
    }

    deinit {
        timer?.cancel()
        continuation.finish()
    }

    /// The central is created here, not in `init`, so the Bluetooth prompt waits until the user is signed in.
    func start() {
        queue.async { [self] in
            guard !active else { return }
            active = true
            if central == nil {
                // No system "Turn On Bluetooth" alert: the Nearby tab explains it.
                central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.3, repeating: 1)
            timer.setEventHandler { [weak self] in self?.flush() }
            timer.resume()
            self.timer = timer
            update()
        }
    }

    /// Reports nothing, so the last list stays frozen (e.g. in the App Switcher snapshot).
    func stop() {
        queue.async { [self] in
            guard active else { return }
            active = false
            timer?.cancel()
            timer = nil
            samples = []
            if let central, central.isScanning { central.stopScan() }
        }
    }

    /// Steps aside while `BrivoBLE` talks to a reader.
    func setPaused(_ paused: Bool) {
        queue.async { [self] in
            self.paused = paused
            update()
        }
    }

    /// Scans only while active, unpaused and powered on, then reports the status.
    private func update() {
        if let central {
            let scan = active && !paused && central.state == .poweredOn
            if scan, !central.isScanning {
                // Not filtered by service: the serial arrives as service data, apart from the advertised services.
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            } else if !scan, central.isScanning {
                central.stopScan()
            }
        }
        flush()
    }

    private func flush() {
        continuation.yield(Update(status: status, samples: samples))
        samples = []
    }

    private var status: Status {
        guard active, let central else { return .idle }
        return switch central.state {
        case .poweredOn: .scanning
        case .poweredOff: .poweredOff
        case .unauthorized: .unauthorized
        case .unsupported: .unsupported
        default: .idle
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) { update() }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard active, !paused else { return }
        for serial in BrivoBLE.advertisedSerials(advertisementData) {
            samples.append(Sample(serial: serial, rssi: rssi.intValue, date: .now))
        }
    }
}
