import Foundation

/// The bytes the bracelet speaks. Pure functions, no Bluetooth. See docs/PROTOCOL.md.
public enum BraceletProtocol {
  public static let write = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
  public static let notify = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
  public static let longWrite = "DE5BF72A-D711-4E47-AF26-65E3012A5DC7"
  public static let longNotify = "DE5BF729-D711-4E47-AF26-65E3012A5DC7"

  enum Command { static let time: UInt8 = 1, battery: UInt8 = 3, heartDay: UInt8 = 21, heartLog: UInt8 = 22, stepsDay: UInt8 = 67, live: UInt8 = 105, liveStop: UInt8 = 106 }
  enum Long { static let sleep: UInt8 = 0x27, hello: UInt8 = 0x30, login: UInt8 = 0x4A }

  // MARK: 16-byte packets

  static func sum(_ p: ArraySlice<UInt8>) -> UInt8 { p.reduce(0, &+) }

  /// `data` can hold at most 14 bytes.
  public static func packet(_ command: UInt8, _ data: [UInt8] = []) -> [UInt8] {
    precondition(data.count <= 14, "Too much data for one packet")
    var p = [command] + data + [UInt8](repeating: 0, count: 14 - data.count)
    p.append(sum(p[...]))
    return p
  }

  public static func isPacket(_ p: [UInt8]) -> Bool { p.count == 16 && p[15] == sum(p[0..<15]) }

  static func toBcd(_ n: Int) -> UInt8 { UInt8((n / 10) << 4 | n % 10) }
  static func fromBcd(_ b: UInt8) -> Int { Int(b >> 4) * 10 + Int(b & 15) }

  public static func setTime(_ date: Date, calendar: Calendar) -> [UInt8] {
    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    return packet(Command.time, [c.year! % 100, c.month!, c.day!, c.hour!, c.minute!, c.second!].map(toBcd) + [1])
  }
  public static func askBattery() -> [UInt8] { packet(Command.battery) }
  public static func askHeartLog() -> [UInt8] { packet(Command.heartLog, [1]) }
  public static func setHeartLog(minutes: UInt8) -> [UInt8] { packet(Command.heartLog, [2, 1, minutes]) }
  public static func askSteps(daysAgo: UInt8) -> [UInt8] { packet(Command.stepsDay, [daysAgo, 0x0F, 0, 0x5F, 1]) }
  public static func askHeart(day: String) -> [UInt8] {
    let t = UInt32(Days.number(day) * 86_400)
    return packet(Command.heartDay, (0..<4).map { UInt8(truncatingIfNeeded: t >> (8 * $0)) })
  }
  public static func startLiveHeart() -> [UInt8] { packet(Command.live, [1, 1]) }
  public static func stopLiveHeart() -> [UInt8] { packet(Command.liveStop, [1, 0, 0]) }

  static func readBattery(_ p: [UInt8]) -> Battery { Battery(level: min(100, Int(p[1])), charging: p[2] != 0) }
  /// A live pulse, 0 while the sensor is still looking, nil when the bracelet reports an error (usually: not worn).
  static func readLiveHeart(_ p: [UInt8]) -> Int? { p[2] != 0 ? nil : Int(p[3]) }

  // MARK: answers made of several packets

  static func stepsDone(_ ps: [[UInt8]]) -> Bool {
    guard let p = ps.last else { return false }
    return p[1] == 0xFF || (p[1] != 0xF0 && Int(p[5]) + 1 == Int(p[6]))
  }
  static func heartDone(_ ps: [[UInt8]]) -> Bool {
    guard let p = ps.last else { return false }
    if p[1] == 0xFF { return true }
    guard let head = ps.first(where: { $0[1] == 0 }) else { return false }
    return Int(p[1]) == Int(head[2]) - 1
  }

  static func readSteps(_ ps: [[UInt8]]) -> [String: [StepSlot]] {
    var days: [String: [StepSlot]] = [:]
    for p in ps where p[1] != 0xFF && p[1] != 0xF0 {
      let month = fromBcd(p[2]), date = fromBcd(p[3]), slot = Int(p[4])
      guard (1...12).contains(month), (1...31).contains(date), slot < 96 else { continue }
      let day = String(format: "20%02d-%02d-%02d", fromBcd(p[1]), month, date)
      days[day, default: []].append(StepSlot(slot: slot, steps: Int(p[9]) | Int(p[10]) << 8, metres: Int(p[11]) | Int(p[12]) << 8))
    }
    return days
  }

  /// Packets are placed by their number, so a lost one leaves a gap instead of moving the rest.
  static func readHeart(_ ps: [[UInt8]]) -> (day: String, heart: [HeartSlot])? {
    guard let head = ps.first(where: { $0[1] == 0 }), let first = ps.first(where: { $0[1] == 1 }), !ps.contains(where: { $0[1] == 0xFF }) else { return nil }
    let every = head[3] == 0 ? 5 : Int(head[3])
    let t = (0..<4).reduce(0) { $0 | Int(first[2 + $1]) << (8 * $1) }
    var out: [HeartSlot] = []
    func put(_ i: Int, _ bpm: UInt8) {
      let slot = i * every / 5
      if slot < 288, (30...230).contains(bpm) { out.append(HeartSlot(slot: slot, bpm: Int(bpm))) }
    }
    for p in ps {
      if p[1] == 1 { for i in 0..<9 { put(i, p[6 + i]) } }
      else if p[1] > 1 { for i in 0..<13 { put(9 + (Int(p[1]) - 2) * 13 + i, p[2 + i]) } }
    }
    return (Days.string(t / 86_400), out.sorted { $0.slot < $1.slot })
  }

  // MARK: the second channel, used for sleep

  /// CRC-16/MODBUS
  public static func crc16(_ data: [UInt8]) -> UInt16 {
    var c: UInt16 = 0xFFFF
    for b in data { c ^= UInt16(b); for _ in 0..<8 { c = c & 1 == 1 ? (c >> 1) ^ 0xA001 : c >> 1 } }
    return c
  }
  public static func frame(_ type: UInt8, _ body: [UInt8] = []) -> [UInt8] {
    let n = body.count, c = crc16(body)
    return [0xBC, type, UInt8(n & 255), UInt8(n >> 8), UInt8(c & 255), UInt8(c >> 8)] + body
  }
  static func askSleep() -> [UInt8] { frame(Long.sleep, [0xFF, 1]) }
  static func hello() -> [UInt8] { frame(Long.hello) }
  static func login(_ name: String) -> [UInt8] { frame(Long.login, [1, 1, 0, 0xFF, 0xFE] + name.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }) }

  /// All nights the bracelet remembers. A night whose parts do not add up is left out, never guessed.
  static func readSleep(_ b: [UInt8], today: String) -> [Night] {
    let stages: [UInt8: SleepStage] = [2: .light, 3: .deep, 4: .rem, 5: .awake]
    var nights: [Night] = [], i = 1
    for _ in 0..<Int(b.first ?? 0) {
      guard i + 6 <= b.count else { break }
      let ago = Int(b[i]), start = Int(b[i + 2]) | Int(b[i + 3]) << 8, end = Int(b[i + 4]) | Int(b[i + 5]) << 8
      i += 6
      guard start < 1440, end < 1440 else { break }
      let length = (end - start + 1440) % 1440
      var parts: [SleepPart] = [], total = 0
      while total < length, i + 2 <= b.count, let stage = stages[b[i]] {
        if b[i + 1] > 0 { parts.append(SleepPart(stage: stage, minutes: Int(b[i + 1]))) }
        total += Int(b[i + 1])
        i += 2
      }
      if length == 0 { continue }
      if total != length { break } // We no longer know where the next night begins.
      let day = Days.add(today, -ago)
      nights.append(Night(start: Days.clock(start > end ? Days.add(day, -1) : day, start), end: Days.clock(day, end), parts: parts))
    }
    return nights
  }
}

/// Days as "2026-12-18". Counted in UTC, so a clock change never skips or repeats one.
enum Days {
  static let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
  static func number(_ day: String) -> Int {
    let p = day.split(separator: "-").compactMap { Int($0) }
    precondition(p.count == 3, "Days are written as 2026-12-18")
    return Int(utc.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))!.timeIntervalSince1970) / 86_400
  }
  static func string(_ number: Int) -> String { string(Date(timeIntervalSince1970: Double(number) * 86_400), utc) }
  static func string(_ date: Date, _ calendar: Calendar) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
  }
  static func add(_ day: String, _ n: Int) -> String { string(number(day) + n) }
  static func clock(_ day: String, _ minutes: Int) -> String { day + String(format: "T%02d:%02d", minutes / 60, minutes % 60) }
}

/// Long frames arrive in pieces. This puts them back together and drops anything damaged.
struct FrameReader {
  private var buffer: [UInt8] = []
  mutating func reset() { buffer = [] }
  mutating func push(_ part: [UInt8]) -> [(type: UInt8, body: [UInt8])] {
    buffer += part
    var out: [(UInt8, [UInt8])] = []
    while let at = buffer.firstIndex(of: 0xBC) {
      buffer.removeFirst(at)
      guard buffer.count >= 6 else { return out }
      let n = Int(buffer[2]) | Int(buffer[3]) << 8
      if n > 4096 { buffer.removeFirst(); continue }
      guard buffer.count >= 6 + n else { return out }
      let body = Array(buffer[6..<(6 + n)])
      if BraceletProtocol.crc16(body) != UInt16(buffer[4]) | UInt16(buffer[5]) << 8 { buffer.removeFirst(); continue }
      out.append((buffer[1], body))
      buffer.removeFirst(6 + n)
    }
    buffer = []
    return out
  }
}
