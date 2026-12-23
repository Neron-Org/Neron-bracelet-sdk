import Foundation

public struct Battery: Equatable, Sendable {
  public let level: Int
  public let charging: Bool
}

/// Steps in one quarter of an hour. `slot` 0 starts at midnight, slot 95 at 23:45.
public struct StepSlot: Equatable, Sendable {
  public let slot: Int
  public let steps: Int
  public let metres: Int
}

/// Heart rate in one 5-minute slot. `slot` 0 starts at midnight.
public struct HeartSlot: Equatable, Sendable {
  public let slot: Int
  public let bpm: Int
}

public enum SleepStage: String, Sendable { case light, deep, rem, awake }

public struct SleepPart: Equatable, Sendable {
  public let stage: SleepStage
  public let minutes: Int
}

/// One night. Times are what the wearer's clock showed, as "2026-12-18T23:10".
public struct Night: Equatable, Sendable {
  public let start: String
  public let end: String
  public let parts: [SleepPart]
  public var asleepMinutes: Int { parts.reduce(0) { $0 + ($1.stage == .awake ? 0 : $1.minutes) } }
}

/// Everything the bracelet knows about one day. An empty list means "no reading", never zero.
public struct Day: Equatable, Sendable {
  /// "2026-12-18", in the wearer's own time.
  public let date: String
  public var steps: [StepSlot] = []
  public var heart: [HeartSlot] = []
  /// Nights that ended on this day.
  public var nights: [Night] = []
  public var totalSteps: Int? { steps.isEmpty ? nil : steps.reduce(0) { $0 + $1.steps } }
}

public enum Reading: String, Sendable { case steps, heart, sleep }

public struct SyncResult: Sendable {
  public let battery: Battery?
  public let days: [Day]
  /// What the bracelet did not answer. Tell the person; do not fill it in.
  public let missing: Set<Reading>
}

public enum BraceletError: Error, Equatable {
  case bluetoothOff, bluetoothNotAllowed, notFound, notABracelet, timedOut, disconnected
}
