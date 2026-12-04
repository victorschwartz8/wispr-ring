// Bluetooth link to the WisprRing helper on the Mac.
// Finds the helper's service, keeps a connection while the app is open,
// and sends signed commands (see watch.swift in the repo root for the format).
import CoreBluetooth
import CryptoKit
import Foundation

enum Command: UInt8 {
    case toggle = 1, stopAndSend = 2, enter = 3, escape = 4, clear = 5, scroll = 6, nextBox = 7
}

final class Link: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let service = CBUUID(string: "8E1F0001-4B7A-4C2E-9D3B-57A1C0DE5E11")
    static let commandChar = CBUUID(string: "8E1F0002-4B7A-4C2E-9D3B-57A1C0DE5E11")

    @Published var connected = false

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var command: CBCharacteristic?
    private var pending: [(packet: Data, at: Date)] = []
    private let key: SymmetricKey
    private var lastCounter: UInt64 = 0

    override init() {
        var d = Data()
        var i = watchKeyHex.startIndex
        while i < watchKeyHex.endIndex {
            let j = watchKeyHex.index(i, offsetBy: 2)
            d.append(UInt8(watchKeyHex[i..<j], radix: 16) ?? 0)
            i = j
        }
        key = SymmetricKey(data: d)
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // Called when the app comes to the front, so the link is ready by the time you tap.
    // watchOS drops the connection while the app sleeps, so this runs on every wrist raise.
    // Fast path: connect straight to the Mac we used last time. In parallel, scan too,
    // because macOS changes its Bluetooth address now and then and the old one stops working.
    func wake() {
        guard central.state == .poweredOn else { return }
        if let p = peripheral, p.state == .connected, command != nil { return }
        if let p = central.retrieveConnectedPeripherals(withServices: [Link.service]).first {
            attach(p); return
        }
        if peripheral == nil, let id = Link.savedMac,
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            attach(p)
        }
        if !central.isScanning { central.scanForPeripherals(withServices: [Link.service]) }
    }

    // Called when the app goes to sleep: hang up cleanly, so the next wake starts
    // reconnecting right away instead of first waiting to learn the old link died.
    func sleep() {
        central.stopScan()
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        reset()
    }

    private static var savedMac: UUID? {
        get { UserDefaults.standard.string(forKey: "macPeripheral").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "macPeripheral") }
    }

    /// reliable: queue it if we're not connected yet (taps and swipes); scrolls are just dropped.
    func send(_ cmd: Command, arg: Int8 = 0, reliable: Bool = true) {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let counter = max(now, lastCounter + 1)
        lastCounter = counter
        var body = Data([cmd.rawValue, UInt8(bitPattern: arg)])
        for shift in stride(from: 56, through: 0, by: -8) { body.append(UInt8((counter >> UInt64(shift)) & 0xFF)) }
        let mac = Data(HMAC<SHA256>.authenticationCode(for: body, using: key)).prefix(16)
        let packet = body + mac
        if let p = peripheral, let ch = command, p.state == .connected {
            p.writeValue(packet, for: ch, type: reliable ? .withResponse : .withoutResponse)
        } else if reliable {
            pending.append((packet, Date()))
            wake()
        }
    }

    private func flush() {
        guard let p = peripheral, let ch = command else { return }
        // Anything older than 4 seconds is stale; don't fire it late.
        for item in pending where Date().timeIntervalSince(item.at) < 4 {
            p.writeValue(item.packet, for: ch, type: .withResponse)
        }
        pending.removeAll()
    }

    private func attach(_ p: CBPeripheral) {
        if let old = peripheral, old.identifier != p.identifier { central.cancelPeripheralConnection(old) }
        peripheral = p
        p.delegate = self
        central.connect(p)
    }

    private func reset() {
        connected = false
        command = nil
        peripheral = nil
    }

    // MARK: CBCentralManagerDelegate
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { wake() } else { reset() }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        if let cur = peripheral, cur.identifier == p.identifier { return }   // already on it
        if let cur = peripheral, cur.state == .connected { return }
        attach(p)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        c.stopScan()
        if let other = peripheral, other.identifier != p.identifier { c.cancelPeripheralConnection(other) }
        peripheral = p
        p.delegate = self
        Link.savedMac = p.identifier
        p.discoverServices([Link.service])
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard peripheral?.identifier == p.identifier else { return }
        reset()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.wake() }
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard peripheral?.identifier == p.identifier else { return }   // an old link we hung up on
        reset()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.wake() }
    }

    // MARK: CBPeripheralDelegate
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Link.service }) else { return }
        p.discoverCharacteristics([Link.commandChar], for: svc)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let ch = service.characteristics?.first(where: { $0.uuid == Link.commandChar }) else { return }
        command = ch
        connected = true
        flush()
    }
}
