import CoreBluetooth
import Foundation

public struct FoundBracelet: Identifiable, Sendable {
  /// Save this to connect again later without a search. It is only valid on this phone.
  public let id: UUID
  public let name: String
  public let rssi: Int
}

/// Finds a bracelet and connects to it over Bluetooth. Keep one of these for as long as you need the connection.
/// Your app needs `NSBluetoothAlwaysUsageDescription` in its Info.plist.
public final class BraceletCentral: NSObject, @unchecked Sendable {
  // Everything below is used on this queue only.
  private let queue = DispatchQueue(label: "neron.bracelet")
  private var manager: CBCentralManager!
  private var found: [UUID: CBPeripheral] = [:]
  private var search: (prefixes: [String], feed: AsyncThrowingStream<FoundBracelet, Error>.Continuation)?
  private var ready: [CheckedContinuation<Void, Error>] = []
  private var link: Link?
  private var connecting: CheckedContinuation<BraceletTransport, Error>?

  public override init() {
    super.init()
    manager = CBCentralManager(delegate: self, queue: queue)
  }

  /// Bracelets nearby, until you stop listening. Pass an empty list to see every Bluetooth device with a name.
  public func scan(namePrefixes: [String] = ["H59"]) -> AsyncThrowingStream<FoundBracelet, Error> {
    AsyncThrowingStream { feed in
      feed.onTermination = { [weak self] _ in
        guard let self else { return }
        self.queue.async { self.search = nil; if self.manager.state == .poweredOn { self.manager.stopScan() } }
      }
      Task {
        do { try await waitForBluetooth() } catch { feed.finish(throwing: error); return }
        queue.async { self.search = (namePrefixes, feed); self.manager.scanForPeripherals(withServices: nil) }
      }
    }
  }

  public func connect(_ bracelet: FoundBracelet, timeout: TimeInterval = 20) async throws -> BraceletClient { try await connect(id: bracelet.id, timeout: timeout) }

  public func connect(id: UUID, timeout: TimeInterval = 20) async throws -> BraceletClient {
    try await waitForBluetooth()
    let transport: BraceletTransport = try await withCheckedThrowingContinuation { c in
      queue.async { [self] in
        self.drop(.disconnected)
        guard let p = self.found[id] ?? self.manager.retrievePeripherals(withIdentifiers: [id]).first else { c.resume(throwing: BraceletError.notFound); return }
        let link = Link(p, self.queue)
        self.link = link
        self.connecting = c
        link.onReady = { [weak self, weak link] error in
          guard let self, let link, link === self.link else { return }
          if let error { self.drop(error) } else { self.connecting?.resume(returning: link); self.connecting = nil }
        }
        self.manager.connect(p)
        self.queue.asyncAfter(deadline: .now() + timeout) { [weak self, weak link] in
          if let self, let link, link === self.link, self.connecting != nil { self.drop(.timedOut) }
        }
      }
    }
    return BraceletClient(transport)
  }

  public func disconnect() { queue.async { self.drop(.disconnected) } }

  private func drop(_ error: BraceletError) {
    let old = link
    link = nil
    old?.end()
    if let old, manager.state == .poweredOn { manager.cancelPeripheralConnection(old.peripheral) }
    connecting?.resume(throwing: error)
    connecting = nil
  }

  private func waitForBluetooth() async throws {
    try await withCheckedThrowingContinuation { c in
      queue.async { self.ready.append(c); self.checkState() }
    }
  }

  private func checkState() {
    let result: Result<Void, Error>
    switch manager.state {
    case .poweredOn: result = .success(())
    case .unauthorized: result = .failure(BraceletError.bluetoothNotAllowed)
    case .poweredOff, .unsupported: result = .failure(BraceletError.bluetoothOff)
    default: return // Not known yet. centralManagerDidUpdateState follows.
    }
    ready.forEach { $0.resume(with: result) }
    ready = []
    if case .failure(let error) = result {
      search?.feed.finish(throwing: error)
      drop(error as? BraceletError ?? .bluetoothOff)
    }
  }
}

extension BraceletCentral: CBCentralManagerDelegate {
  public func centralManagerDidUpdateState(_ central: CBCentralManager) { checkState() }
  public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
    guard let search, let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
      search.prefixes.isEmpty || search.prefixes.contains(where: { name.uppercased().hasPrefix($0.uppercased()) }) else { return }
    found[peripheral.identifier] = peripheral
    search.feed.yield(FoundBracelet(id: peripheral.identifier, name: name, rssi: RSSI.intValue))
  }
  public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) { if peripheral == link?.peripheral { peripheral.discoverServices(nil) } }
  public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) { if peripheral == link?.peripheral { drop(.disconnected) } }
  public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) { if peripheral == link?.peripheral { drop(.disconnected) } }
}

/// One open connection. Used on the queue of its `BraceletCentral`.
private final class Link: NSObject, BraceletTransport, CBPeripheralDelegate, @unchecked Sendable {
  let peripheral: CBPeripheral
  let incoming: AsyncStream<(channel: BraceletChannel, bytes: [UInt8])>
  var onReady: ((BraceletError?) -> Void)?
  private(set) var hasLongChannel = false
  private let queue: DispatchQueue
  private let feed: AsyncStream<(channel: BraceletChannel, bytes: [UInt8])>.Continuation
  private var services = 0
  private var characteristics: [String: CBCharacteristic] = [:]
  private var subscribing: Set<CBUUID> = []
  private var writes: [CheckedContinuation<Void, Error>] = []
  private var ended = false

  init(_ peripheral: CBPeripheral, _ queue: DispatchQueue) {
    self.peripheral = peripheral
    self.queue = queue
    (incoming, feed) = AsyncStream.makeStream()
    super.init()
    peripheral.delegate = self
  }

  func end() {
    ended = true
    feed.finish()
    writes.forEach { $0.resume(throwing: BraceletError.disconnected) }
    writes = []
  }

  func send(_ bytes: [UInt8], on channel: BraceletChannel) async throws {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      queue.async {
        guard !self.ended, let to = self.characteristics[channel == .short ? BraceletProtocol.write : BraceletProtocol.longWrite] else { c.resume(throwing: BraceletError.disconnected); return }
        let type: CBCharacteristicWriteType = to.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let size = max(20, self.peripheral.maximumWriteValueLength(for: type))
        let parts = stride(from: 0, to: bytes.count, by: size).map { Data(bytes[$0..<min($0 + size, bytes.count)]) }
        for part in parts { self.peripheral.writeValue(part, for: to, type: type) }
        if type == .withoutResponse { c.resume(); return }
        // The client sends one message at a time, so only the last part needs to report back.
        self.skip = parts.count - 1
        self.writes.append(c)
      }
    }
  }
  private var skip = 0

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    if let error, !writes.isEmpty { skip = 0; writes.removeFirst().resume(throwing: error); return }
    if skip > 0 { skip -= 1; return }
    if !writes.isEmpty { writes.removeFirst().resume() }
  }
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    let all = peripheral.services ?? []
    services = all.count
    if all.isEmpty { onReady?(.notABracelet) }
    all.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
  }
  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    service.characteristics?.forEach { characteristics[$0.uuid.uuidString.uppercased()] = $0 }
    services -= 1
    guard services == 0 else { return }
    guard characteristics[BraceletProtocol.write] != nil, let notify = characteristics[BraceletProtocol.notify] else { onReady?(.notABracelet); return }
    var listen = [notify]
    if characteristics[BraceletProtocol.longWrite] != nil, let long = characteristics[BraceletProtocol.longNotify] { hasLongChannel = true; listen.append(long) }
    subscribing = Set(listen.map(\.uuid))
    listen.forEach { peripheral.setNotifyValue(true, for: $0) }
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
    guard subscribing.remove(characteristic.uuid) != nil else { return }
    if error != nil {
      if characteristic.uuid == CBUUID(string: BraceletProtocol.notify) { onReady?(.notABracelet); return }
      hasLongChannel = false
    }
    if subscribing.isEmpty { onReady?(nil) }
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard error == nil, let value = characteristic.value else { return }
    if characteristic.uuid == CBUUID(string: BraceletProtocol.notify) { feed.yield((.short, [UInt8](value))) }
    else if characteristic.uuid == CBUUID(string: BraceletProtocol.longNotify) { feed.yield((.long, [UInt8](value))) }
  }
}
