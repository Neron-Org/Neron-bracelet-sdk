import XCTest
@testable import NeronBracelet

private func hex(_ s: String) -> [UInt8] { s.split(separator: " ").map { UInt8($0, radix: 16)! } }
private let berlin: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Europe/Berlin")!; return c }()
private let now = berlin.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 14, minute: 7, second: 9))!

// Real packets recorded from a device that speaks the same language (colmi_r02_client, MIT).
private let steps = ["43 f0 05 01 00 00 00 00 00 00 00 00 00 00 00 39", "43 23 08 13 10 00 05 c8 00 30 00 1b 00 00 00 a9", "43 23 08 13 14 01 05 b6 18 aa 04 69 03 00 00 83", "43 23 08 13 18 02 05 38 04 e1 00 95 00 00 00 52", "43 23 08 13 1c 03 05 05 02 6c 00 48 00 00 00 60", "43 23 08 13 4c 04 05 ef 01 63 00 44 00 00 00 6d"].map(hex)
private let heart: [[UInt8]] = {
  var all = [hex("15 00 18 05 00 00 00 00 00 00 00 00 00 00 00 32"), hex("15 01 80 ad b6 66 00 00 00 00 00 00 00 00 00 5f")]
  for n in 2..<24 {
    switch n {
    case 15: all.append(hex("15 0f 00 00 59 00 00 00 00 00 00 00 00 00 00 7d"))
    case 16: all.append(hex("15 10 00 6b 00 00 00 00 00 00 00 00 00 00 00 90"))
    case 17: all.append(hex("15 11 60 00 00 00 00 00 00 00 00 00 00 00 6b f1"))
    default: all.append(BraceletProtocol.packet(21, [UInt8(n)]))
    }
  }
  return all
}()

final class BraceletTests: XCTestCase {
  typealias P = BraceletProtocol

  private func pair(_ o: SimulatedBracelet.Options = .init(), timeout: TimeInterval = 0.4) -> (SimulatedBracelet, BraceletClient) {
    let b = SimulatedBracelet(o, calendar: berlin, now: { now })
    return (b, BraceletClient(b, timeout: timeout, calendar: berlin, now: { now }))
  }

  func testPackets() {
    XCTAssertEqual(P.packet(3), hex("03 00 00 00 00 00 00 00 00 00 00 00 00 00 00 03"))
    for p in steps + heart { XCTAssertTrue(P.isPacket(p)) }
    var bad = steps[1]; bad[9] += 1
    XCTAssertFalse(P.isPacket(bad))
    XCTAssertEqual(Array(P.setTime(now, calendar: berlin)[0..<8]), [1, 0x26, 0x12, 0x18, 0x14, 0x07, 0x09, 1])
    XCTAssertEqual(P.readBattery(hex("03 40 00 00 00 00 00 00 00 00 00 00 00 00 00 43")), Battery(level: 64, charging: false))
    XCTAssertEqual(Array(P.askHeart(day: "2024-08-10")[1..<5]), [0x80, 0xAD, 0xB6, 0x66])
  }
  func testRecordedSteps() {
    XCTAssertEqual((1...6).map { P.stepsDone(Array(steps[0..<$0])) }, [false, false, false, false, false, true])
    let d = P.readSteps(steps)
    XCTAssertEqual(Array(d.keys), ["2023-08-13"])
    XCTAssertEqual(d["2023-08-13"]!.map { [$0.slot, $0.steps, $0.metres] }, [[16, 48, 27], [20, 1194, 873], [24, 225, 149], [28, 108, 72], [76, 99, 68]])
  }
  func testRecordedHeartRate() {
    XCTAssertFalse(P.heartDone(heart.dropLast()))
    XCTAssertTrue(P.heartDone(heart))
    let full = P.readHeart(heart)!
    XCTAssertEqual(full.day, "2024-08-10")
    XCTAssertEqual(full.heart.map { [$0.slot, $0.bpm] }, [[180, 89], [192, 107], [204, 96], [216, 107]])
    XCTAssertEqual(P.readHeart(heart.filter { $0[1] != 5 })!.heart, full.heart, "a lost packet must not move the rest")
  }
  func testLongFrames() {
    XCTAssertEqual(P.crc16(Array("123456789".utf8)), 0x4B37)
    var r = FrameReader()
    let f = P.frame(0x27, [1, 2, 0xBC, 4, 5])
    XCTAssertEqual(([9, 9] + f).flatMap { r.push([$0]).map(\.body) }, [[1, 2, 0xBC, 4, 5]])
    var bad = f; bad[7] ^= 1
    XCTAssertEqual(r.push(bad + f).map(\.body), [[1, 2, 0xBC, 4, 5]])
  }
  func testSleep() {
    let n = P.readSleep([2, 0, 0, 41, 0, 36, 2, 2, 200, 3, 90, 4, 63, 5, 2, 2, 152, 1, 0, 110, 5, 30, 0, 2, 50, 3, 30], today: "2026-06-14")
    XCTAssertEqual(n.map { [$0.start, $0.end] }, [["2026-06-14T00:41", "2026-06-14T09:08"], ["2026-06-12T23:10", "2026-06-13T00:30"]])
    XCTAssertEqual(n[0].asleepMinutes, 505)
    XCTAssertEqual(P.readSleep([1, 0, 0, 0, 0, 60, 0, 2, 30], today: "2026-06-14"), [])
    XCTAssertEqual(P.readSleep([], today: "2026-06-14"), [])
  }
  func testDays() {
    XCTAssertEqual(Days.add("2026-03-01", -1), "2026-02-28")
    XCTAssertEqual(Days.add("2026-03-29", 1), "2026-03-30")
  }

  func testFullSync() async throws {
    let (b, c) = pair()
    let r = try await c.sync()
    XCTAssertEqual(r.missing, [])
    XCTAssertEqual(r.battery, Battery(level: 82, charging: false))
    XCTAssertEqual(r.days.map(\.date), (12...18).map { "2026-12-\($0)" })
    XCTAssertTrue(r.days.allSatisfy { $0.nights.count == 1 && !$0.heart.isEmpty && $0.totalSteps! > 0 })
    XCTAssertTrue(r.days[6].steps.allSatisfy { $0.slot * 15 <= 847 } && r.days[6].heart.allSatisfy { $0.slot * 5 <= 847 }, "nothing from the future")
    XCTAssertTrue(b.sent.contains { $0[0] == 22 && $0[1] == 2 && $0[3] == 5 })
    let again = try await c.sync()
    XCTAssertEqual(again.days, r.days)
  }
  func testHelloFirstFirmware() async throws {
    var o = SimulatedBracelet.Options(); o.needsLogin = true
    let r = try await pair(o).1.sync(daysBack: 0)
    XCTAssertEqual(r.missing, [])
  }
  func testUnansweredIsMissingNotZero() async throws {
    var o = SimulatedBracelet.Options(); o.hasSleep = false; o.silent = [67]
    let r = try await pair(o, timeout: 0.1).1.sync(daysBack: 1)
    XCTAssertEqual(r.missing, [.sleep, .steps])
    XCTAssertNil(r.days[0].totalSteps)
  }
  func testPulse() async throws {
    let (b, c) = pair()
    let v = try await c.measureHeartRate(limit: 2)
    XCTAssertEqual(v, 67)
    XCTAssertEqual(b.sent.last?[0], 106)
    var o = SimulatedBracelet.Options(); o.isWorn = false
    let none = try await pair(o).1.measureHeartRate(limit: 2)
    XCTAssertNil(none)
  }
  func testQuestionsAtTheSameTimeWaitForEachOther() async throws {
    let c = pair().1
    async let a = c.battery()
    async let b = c.sync(daysBack: 0)
    async let d = c.battery()
    let (x, y, z) = try await (a, b, d)
    XCTAssertEqual([x?.level, y.battery?.level, z?.level], [82, 82, 82])
  }
  func testLostConnection() async throws {
    var o = SimulatedBracelet.Options(); o.silent = [3]
    let (b, c) = pair(o, timeout: 5)
    Task { try? await Task.sleep(nanoseconds: 50_000_000); b.disconnect() }
    for _ in 0..<2 {
      do { _ = try await c.battery(); XCTFail("should throw") } catch { XCTAssertEqual(error as? BraceletError, .disconnected) }
    }
  }
}
