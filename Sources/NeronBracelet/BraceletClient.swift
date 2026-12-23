import Foundation

public enum BraceletChannel: Sendable { case short, long }

/// Anything that can carry bytes to a bracelet: Bluetooth (`BraceletCentral`) or a pretend one (`SimulatedBracelet`).
public protocol BraceletTransport: AnyObject, Sendable {
  /// Missing on some firmware, and then there is no sleep.
  var hasLongChannel: Bool { get }
  /// What the bracelet sends, in order. Ends when the connection is lost. Read by one `BraceletClient` only.
  var incoming: AsyncStream<(channel: BraceletChannel, bytes: [UInt8])> { get }
  func send(_ bytes: [UInt8], on channel: BraceletChannel) async throws
}

/// Asks the bracelet questions, one at a time.
public actor BraceletClient {
  private struct Pending {
    let id: Int
    let channel: BraceletChannel
    let type: UInt8
    let done: ([[UInt8]]) -> Bool
    let answer: CheckedContinuation<[[UInt8]]?, Error>
    var got: [[UInt8]] = []
  }
  private let transport: BraceletTransport
  private let timeout: TimeInterval
  private let calendar: Calendar
  private let now: @Sendable () -> Date
  private var pending: Pending?
  private var live: AsyncStream<Int?>.Continuation?
  private var frames = FrameReader()
  private var counter = 0
  private var closed = false
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var listener: Task<Void, Never>?

  public init(_ transport: BraceletTransport, timeout: TimeInterval = 4, calendar: Calendar? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
    self.transport = transport
    self.timeout = timeout
    var c = Calendar(identifier: .gregorian)
    c.timeZone = calendar?.timeZone ?? .current
    self.calendar = c
    self.now = now
    let incoming = transport.incoming
    Task { await self.listen(incoming) }
  }
  deinit { listener?.cancel() }

  private func listen(_ incoming: AsyncStream<(channel: BraceletChannel, bytes: [UInt8])>) {
    listener = Task { [weak self] in
      for await m in incoming { await self?.receive(m.channel, m.bytes) }
      await self?.close()
    }
  }

  // MARK: questions

  /// nil when the bracelet does not answer.
  public func battery() async throws -> Battery? { try await ask(BraceletProtocol.askBattery()).map { BraceletProtocol.readBattery($0[0]) } }

  /// Sets the bracelet's clock, then reads today and the days before it.
  /// A lost connection throws. A question without an answer ends up in `missing`.
  public func sync(daysBack: Int = 6) async throws -> SyncResult {
    precondition((0...28).contains(daysBack))
    _ = try await ask(BraceletProtocol.setTime(now(), calendar: calendar))
    if let log = try await ask(BraceletProtocol.askHeartLog()), log[0][2] != 1 || log[0][3] != 5 {
      _ = try await ask(BraceletProtocol.setHeartLog(minutes: 5))
    }
    let battery = try await battery()
    let date = now(), today = Days.string(date, calendar), clock = calendar.dateComponents([.hour, .minute], from: date)
    let minutes = clock.hour! * 60 + clock.minute!
    var days: [String: Day] = [:], missing: Set<Reading> = []
    // The bracelet can hold old readings in slots of today that have not happened yet.
    func past(_ day: String, _ from: Int) -> Bool { day < today || (day == today && from <= minutes) }
    for ago in 0...daysBack {
      if let answer = try await ask(BraceletProtocol.askSteps(daysAgo: UInt8(ago)), done: BraceletProtocol.stepsDone) {
        for (d, list) in BraceletProtocol.readSteps(answer) { days[d, default: Day(date: d)].steps = list.filter { past(d, $0.slot * 15) } }
      } else { missing.insert(.steps) }
      if let answer = try await ask(BraceletProtocol.askHeart(day: Days.add(today, -ago)), done: BraceletProtocol.heartDone) {
        if let (d, list) = BraceletProtocol.readHeart(answer) { days[d, default: Day(date: d)].heart = list.filter { past(d, $0.slot * 5) } }
      } else { missing.insert(.heart) }
    }
    if let body = try await sleep() {
      for night in BraceletProtocol.readSleep(body, today: today) {
        let d = String(night.end.prefix(10))
        days[d, default: Day(date: d)].nights.append(night)
      }
    } else { missing.insert(.sleep) }
    return SyncResult(battery: battery, days: days.values.filter { $0.date <= today }.sorted { $0.date < $1.date }, missing: missing)
  }

  /// Measures the pulse now: the middle of 5 readings, or nil when there was no clear pulse. Takes up to `limit` seconds.
  public func measureHeartRate(limit: TimeInterval = 40, onReading: @Sendable (Int) -> Void = { _ in }) async throws -> Int? {
    await lock()
    defer { unlock() }
    guard !closed else { throw BraceletError.disconnected }
    let (values, feed) = AsyncStream<Int?>.makeStream()
    live = feed
    let timer = Task { try? await Task.sleep(nanoseconds: UInt64(limit * 1e9)); feed.finish() }
    defer { timer.cancel(); live = nil }
    try await transport.send(BraceletProtocol.startLiveHeart(), on: .short)
    var seen: [Int] = []
    for await value in values {
      guard let bpm = value else { break }
      guard (30...230).contains(bpm) else { continue }
      seen.append(bpm)
      onReading(bpm)
      if seen.count == 5 { break }
    }
    if closed { throw BraceletError.disconnected }
    try? await transport.send(BraceletProtocol.stopLiveHeart(), on: .short)
    return seen.count == 5 ? seen.sorted()[2] : nil
  }

  private func sleep() async throws -> [UInt8]? {
    guard transport.hasLongChannel else { return nil }
    if let body = try await askLong(BraceletProtocol.askSleep()) { return body }
    // Some firmware answers only after a hello that carries a name.
    await lock()
    do {
      try await transport.send(BraceletProtocol.login("neron"), on: .long)
      try await transport.send(BraceletProtocol.hello(), on: .long)
    } catch { unlock(); throw error }
    unlock()
    return try await askLong(BraceletProtocol.askSleep())
  }

  // MARK: one question at a time

  private func lock() async {
    if !busy { busy = true; return }
    await withCheckedContinuation { waiting.append($0) }
  }
  private func unlock() { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }

  private func askLong(_ frame: [UInt8]) async throws -> [UInt8]? { try await ask(frame, on: .long)?.first }

  private func ask(_ bytes: [UInt8], on channel: BraceletChannel = .short, done: @escaping ([[UInt8]]) -> Bool = { _ in true }) async throws -> [[UInt8]]? {
    await lock()
    defer { unlock() }
    guard !closed else { throw BraceletError.disconnected }
    if channel == .long { frames.reset() }
    counter += 1
    let id = counter, limit = UInt64(timeout * 1e9)
    let timer = Task { [weak self] in
      try await Task.sleep(nanoseconds: limit)
      await self?.finish(id, .success(nil))
    }
    defer { timer.cancel() }
    return try await withCheckedThrowingContinuation { c in
      pending = Pending(id: id, channel: channel, type: channel == .short ? bytes[0] : bytes[1], done: done, answer: c)
      Task {
        do { try await transport.send(bytes, on: channel) } catch { finish(id, .failure(error)) }
      }
    }
  }

  private func finish(_ id: Int, _ result: Result<[[UInt8]]?, Error>) {
    guard let p = pending, p.id == id else { return }
    pending = nil
    p.answer.resume(with: result)
  }

  private func receive(_ channel: BraceletChannel, _ bytes: [UInt8]) {
    guard channel == .short else {
      for f in frames.push(bytes) { if let p = pending, p.channel == .long, p.type == f.type, f.body.count > 1 { finish(p.id, .success([f.body])) } }
      return
    }
    guard BraceletProtocol.isPacket(bytes) else { return }
    if bytes[0] == BraceletProtocol.Command.live { live?.yield(BraceletProtocol.readLiveHeart(bytes)); return }
    guard var p = pending, p.channel == .short else { return }
    if bytes[0] == p.type | 0x80 { finish(p.id, .success(nil)); return } // not supported
    guard bytes[0] == p.type else { return }
    // A new first packet: what came before belongs to an older question.
    if (p.type == BraceletProtocol.Command.heartDay && bytes[1] == 0) || (p.type == BraceletProtocol.Command.stepsDay && bytes[1] == 0xF0) { p.got = [] }
    p.got.append(bytes)
    pending = p
    if p.done(p.got) { finish(p.id, .success(p.got)) }
  }

  private func close() {
    closed = true
    live?.finish()
    if let p = pending { finish(p.id, .failure(BraceletError.disconnected)) }
  }
}
