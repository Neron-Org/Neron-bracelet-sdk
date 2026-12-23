package com.neron.bracelet

data class Battery(val level: Int, val charging: Boolean)

/** Steps in one quarter of an hour. [slot] 0 starts at midnight, slot 95 at 23:45. */
data class StepSlot(val slot: Int, val steps: Int, val metres: Int)

/** Heart rate in one 5-minute slot. [slot] 0 starts at midnight. */
data class HeartSlot(val slot: Int, val bpm: Int)

enum class SleepStage { LIGHT, DEEP, REM, AWAKE }

data class SleepPart(val stage: SleepStage, val minutes: Int)

/** One night. Times are what the wearer's clock showed, as "2026-12-18T23:10". */
data class Night(val start: String, val end: String, val parts: List<SleepPart>) {
  val asleepMinutes: Int get() = parts.filter { it.stage != SleepStage.AWAKE }.sumOf { it.minutes }
}

/** Everything the bracelet knows about one day. An empty list means "no reading", never zero. */
data class Day(
  /** "2026-12-18", in the wearer's own time. */
  val date: String,
  val steps: List<StepSlot> = emptyList(),
  val heart: List<HeartSlot> = emptyList(),
  /** Nights that ended on this day. */
  val nights: List<Night> = emptyList(),
) {
  val totalSteps: Int? get() = if (steps.isEmpty()) null else steps.sumOf { it.steps }
}

enum class Reading { STEPS, HEART, SLEEP }

data class SyncResult(
  val battery: Battery?,
  val days: List<Day>,
  /** What the bracelet did not answer. Tell the person; do not fill it in. */
  val missing: Set<Reading>,
)

class BraceletException(val reason: Reason) : Exception(reason.name) {
  enum class Reason { BLUETOOTH_OFF, BLUETOOTH_NOT_ALLOWED, SEARCH_FAILED, NOT_A_BRACELET, TIMED_OUT, DISCONNECTED }
}
