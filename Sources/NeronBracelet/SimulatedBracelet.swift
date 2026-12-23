import Foundation

/// A pretend bracelet, for tests and for building your app before your bracelet arrives.
/// It answers with the same kind of bytes as a real one. Always tell people that this data is made up.
public final class SimulatedBracelet: BraceletTransport, @unchecked Sendable {
  public struct Options: Sendable {
    public var hasSleep = true
    /// Answers about sleep only after a hello, like some firmware.
    public var needsLogin = false
    public var isWorn = true
    /// Commands this bracelet does not answer.
    public var silent: Set<UInt8> = []
    public init() {}
  }
  public let incoming: AsyncStream<(channel: BraceletChannel, bytes: [UInt8])>
  public var hasLongChannel: Bool { options.hasSleep }
  private let feed: AsyncStream<(channel: BraceletChannel, bytes: [UInt8])>.Continuation
  private let options: Options
  private let calendar: Calendar
  private let now: @Sendable () -> Date
  private let lock = NSLock()
  private var log: [[UInt8]] = []
  private var loggedIn = false

  public init(_ options: Options = Options(), calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }) {
    self.options = options
    var c = Calendar(identifier: .gregorian)
    c.timeZone = calendar.timeZone
    self.calendar = c
    self.now = now
    (incoming, feed) = AsyncStream.makeStream()
  }

  /// Everything the app has sent so far.
  public var sent: [[UInt8]] { lock.withLock { log } }
  public func disconnect() { feed.finish() }

  public func send(_ bytes: [UInt8], on channel: BraceletChannel) async throws {
    lock.withLock { log.append(bytes) }
    if channel == .long {
      if bytes[1] == BraceletProtocol.Long.login { lock.withLock { loggedIn = true } }
      if bytes[1] == BraceletProtocol.Long.sleep, !options.needsLogin || lock.withLock({ loggedIn }) { sleep() }
      return
    }
    if options.silent.contains(bytes[0]) { return }
    typealias C = BraceletProtocol.Command
    switch bytes[0] {
    case C.time: say(C.time)
    case C.battery: say(C.battery, [82, 0])
    case C.heartLog: say(C.heartLog, [bytes[1], 1, bytes[1] == 2 ? bytes[3] : 30])
    case C.stepsDay: steps(Int(bytes[1]))
    case C.heartDay: heart(Array(bytes[1...4]))
    case C.live:
      if !options.isWorn { say(C.live, [1, 1]); return }
      for v in [0, 0, 66, 67, 68, 69, 66] as [UInt8] { say(C.live, [1, 0, v]) }
    default: break
    }
  }

  private func say(_ command: UInt8, _ data: [UInt8] = []) { feed.yield((.short, BraceletProtocol.packet(command, data))) }

  private func steps(_ ago: Int) {
    let day = Days.add(Days.string(now(), calendar), -ago).split(separator: "-").map { Int($0)! }
    say(67, [0xF0, 60, 1])
    for i in 0..<60 {
      let slot = i + 30, busy = (31..<40).contains(slot) || (69..<76).contains(slot)
      let n = 40 + (slot * 73 + ago * 131) % 9 * (busy ? 95 : 22), m = n * 72 / 100
      let date = [day[0] % 100, day[1], day[2]].map(BraceletProtocol.toBcd)
      say(67, date + [UInt8(slot), UInt8(i), 60, 0, 0, UInt8(n & 255), UInt8(n >> 8), UInt8(m & 255), UInt8(m >> 8)])
    }
  }

  private func heart(_ midnight: [UInt8]) {
    var v = [UInt8](repeating: 0, count: 295)
    for i in stride(from: 0, to: 288, by: 2) {
      let bpm = i < 84 ? 52 + i % 9 : 68 + i * 7 % 31
      v[i] = UInt8(bpm)
    }
    say(21, [0, 24, 5])
    say(21, [1] + midnight + Array(v[0..<9]))
    for k in 2..<24 {
      let from = 9 + (k - 2) * 13
      say(21, [UInt8(k)] + Array(v[from..<(from + 13)]))
    }
  }

  private func sleep() {
    var body: [UInt8] = [7]
    for ago in 0..<7 {
      let parts: [UInt8] = [2, 40, 3, 55, 4, 20, 2, 70, 5, UInt8(4 + ago), 3, 35, 4, 30, 2, UInt8(90 + ago * 5), 4, 25]
      let total = stride(from: 1, to: parts.count, by: 2).reduce(0) { $0 + Int(parts[$1]) }
      let from = 23 * 60 + ago * 37 % 60, to = (from + total) % 1440
      body += [UInt8(ago), 0, UInt8(from & 255), UInt8(from >> 8), UInt8(to & 255), UInt8(to >> 8)] + parts
    }
    let f = BraceletProtocol.frame(BraceletProtocol.Long.sleep, body)
    for i in stride(from: 0, to: f.count, by: 20) { feed.yield((.long, Array(f[i..<min(i + 20, f.count)]))) }
  }
}
