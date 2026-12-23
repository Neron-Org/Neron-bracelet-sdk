package com.neron.bracelet

import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneOffset

internal fun ByteArray.u(i: Int): Int = this[i].toInt() and 0xFF
internal fun ByteArray.u16(i: Int): Int = u(i) or (u(i + 1) shl 8)
internal fun bytes(vararg v: Int) = ByteArray(v.size) { v[it].toByte() }

/** The bytes the bracelet speaks. Pure functions, no Bluetooth. See docs/PROTOCOL.md. */
object BraceletProtocol {
  const val WRITE = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"
  const val NOTIFY = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"
  const val LONG_WRITE = "de5bf72a-d711-4e47-af26-65e3012a5dc7"
  const val LONG_NOTIFY = "de5bf729-d711-4e47-af26-65e3012a5dc7"

  internal const val TIME = 1
  internal const val BATTERY = 3
  internal const val HEART_DAY = 21
  internal const val HEART_LOG = 22
  internal const val STEPS_DAY = 67
  internal const val LIVE = 105
  internal const val LIVE_STOP = 106
  internal const val SLEEP = 0x27
  internal const val HELLO = 0x30
  internal const val LOGIN = 0x4A

  // ---- 16-byte packets ----

  private fun sum(p: ByteArray) = (0 until 15).sumOf { p.u(it) } and 0xFF

  /** [data] can hold at most 14 bytes. */
  fun packet(command: Int, vararg data: Int): ByteArray {
    require(data.size <= 14) { "Too much data for one packet" }
    val p = ByteArray(16)
    p[0] = command.toByte()
    data.forEachIndexed { i, b -> p[i + 1] = b.toByte() }
    p[15] = sum(p).toByte()
    return p
  }

  fun isPacket(p: ByteArray) = p.size == 16 && p.u(15) == sum(p)

  internal fun toBcd(n: Int) = (n / 10 shl 4) or (n % 10)
  private fun fromBcd(b: Int) = (b shr 4) * 10 + (b and 15)

  fun setTime(t: LocalDateTime) =
    packet(TIME, toBcd(t.year % 100), toBcd(t.monthValue), toBcd(t.dayOfMonth), toBcd(t.hour), toBcd(t.minute), toBcd(t.second), 1)
  fun askBattery() = packet(BATTERY)
  fun askHeartLog() = packet(HEART_LOG, 1)
  fun setHeartLog(minutes: Int) = packet(HEART_LOG, 2, 1, minutes)
  fun askSteps(daysAgo: Int) = packet(STEPS_DAY, daysAgo, 0x0F, 0, 0x5F, 1)
  fun askHeart(day: LocalDate): ByteArray {
    val t = day.atStartOfDay().toEpochSecond(ZoneOffset.UTC)
    return packet(HEART_DAY, *IntArray(4) { (t shr (8 * it) and 0xFF).toInt() })
  }
  fun startLiveHeart() = packet(LIVE, 1, 1)
  fun stopLiveHeart() = packet(LIVE_STOP, 1, 0, 0)

  internal fun readBattery(p: ByteArray) = Battery(minOf(100, p.u(1)), p.u(2) != 0)
  /** A live pulse, 0 while the sensor is still looking, null when the bracelet reports an error (usually: not worn). */
  internal fun readLiveHeart(p: ByteArray): Int? = if (p.u(2) != 0) null else p.u(3)

  // ---- answers made of several packets ----

  internal fun stepsDone(ps: List<ByteArray>): Boolean {
    val p = ps.last()
    return p.u(1) == 0xFF || (p.u(1) != 0xF0 && p.u(5) + 1 == p.u(6))
  }
  internal fun heartDone(ps: List<ByteArray>): Boolean {
    val p = ps.last()
    if (p.u(1) == 0xFF) return true
    val head = ps.firstOrNull { it.u(1) == 0 } ?: return false
    return p.u(1) == head.u(2) - 1
  }

  internal fun readSteps(ps: List<ByteArray>): Map<String, List<StepSlot>> {
    val days = linkedMapOf<String, MutableList<StepSlot>>()
    for (p in ps) {
      if (p.u(1) == 0xFF || p.u(1) == 0xF0) continue
      val month = fromBcd(p.u(2))
      val date = fromBcd(p.u(3))
      val slot = p.u(4)
      if (month !in 1..12 || date !in 1..31 || slot > 95) continue
      val day = "20${two(fromBcd(p.u(1)))}-${two(month)}-${two(date)}"
      days.getOrPut(day) { mutableListOf() }.add(StepSlot(slot, p.u16(9), p.u16(11)))
    }
    return days
  }

  /** Packets are placed by their number, so a lost one leaves a gap instead of moving the rest. */
  internal fun readHeart(ps: List<ByteArray>): Pair<String, List<HeartSlot>>? {
    val head = ps.firstOrNull { it.u(1) == 0 } ?: return null
    val first = ps.firstOrNull { it.u(1) == 1 } ?: return null
    if (ps.any { it.u(1) == 0xFF }) return null
    val every = if (head.u(3) == 0) 5 else head.u(3)
    val seconds = first.u16(2).toLong() or (first.u16(4).toLong() shl 16)
    val out = mutableListOf<HeartSlot>()
    fun put(i: Int, bpm: Int) {
      val slot = i * every / 5
      if (slot < 288 && bpm in 30..230) out += HeartSlot(slot, bpm)
    }
    for (p in ps) {
      val n = p.u(1)
      if (n == 1) for (i in 0 until 9) put(i, p.u(6 + i))
      else if (n > 1) for (i in 0 until 13) put(9 + (n - 2) * 13 + i, p.u(2 + i))
    }
    return LocalDate.ofEpochDay(seconds / 86_400).toString() to out.sortedBy { it.slot }
  }

  // ---- the second channel, used for sleep ----

  /** CRC-16/MODBUS */
  fun crc16(data: ByteArray): Int {
    var c = 0xFFFF
    for (i in data.indices) {
      c = c xor data.u(i)
      repeat(8) { c = if (c and 1 == 1) (c shr 1) xor 0xA001 else c shr 1 }
    }
    return c
  }
  fun frame(type: Int, body: ByteArray = ByteArray(0)): ByteArray {
    val n = body.size
    val c = crc16(body)
    return bytes(0xBC, type, n and 255, n shr 8, c and 255, c shr 8) + body
  }
  internal fun askSleep() = frame(SLEEP, bytes(0xFF, 1))
  internal fun hello() = frame(HELLO)
  internal fun login(name: String) = frame(LOGIN, bytes(1, 1, 0, 0xFF, 0xFE) + name.toByteArray(Charsets.UTF_16LE))

  /** All nights the bracelet remembers. A night whose parts do not add up is left out, never guessed. */
  internal fun readSleep(b: ByteArray, today: LocalDate): List<Night> {
    val stages = mapOf(2 to SleepStage.LIGHT, 3 to SleepStage.DEEP, 4 to SleepStage.REM, 5 to SleepStage.AWAKE)
    val nights = mutableListOf<Night>()
    if (b.isEmpty()) return nights
    var i = 1
    for (k in 0 until b.u(0)) {
      if (i + 6 > b.size) break
      val ago = b.u(i)
      val start = b.u16(i + 2)
      val end = b.u16(i + 4)
      i += 6
      if (start >= 1440 || end >= 1440) break
      val length = (end - start + 1440) % 1440
      val parts = mutableListOf<SleepPart>()
      var total = 0
      while (total < length && i + 2 <= b.size) {
        val stage = stages[b.u(i)] ?: break
        val minutes = b.u(i + 1)
        if (minutes > 0) parts += SleepPart(stage, minutes)
        total += minutes
        i += 2
      }
      if (length == 0) continue
      if (total != length) break // We no longer know where the next night begins.
      val day = today.minusDays(ago.toLong())
      nights += Night(clock(if (start > end) day.minusDays(1) else day, start), clock(day, end), parts)
    }
    return nights
  }

  private fun two(n: Int) = n.toString().padStart(2, '0')
  private fun clock(day: LocalDate, minutes: Int) = "${day}T${two(minutes / 60)}:${two(minutes % 60)}"
}

/** Long frames arrive in pieces. This puts them back together and drops anything damaged. */
internal class FrameReader {
  private var buffer = ByteArray(0)
  fun push(part: ByteArray): List<Pair<Int, ByteArray>> {
    buffer += part
    val out = mutableListOf<Pair<Int, ByteArray>>()
    while (true) {
      val at = buffer.indexOf(0xBC.toByte())
      if (at < 0) { buffer = ByteArray(0); return out }
      buffer = buffer.copyOfRange(at, buffer.size)
      if (buffer.size < 6) return out
      val n = buffer.u16(2)
      if (n > 4096) { skip(1); continue }
      if (buffer.size < 6 + n) return out
      val body = buffer.copyOfRange(6, 6 + n)
      if (BraceletProtocol.crc16(body) != buffer.u16(4)) { skip(1); continue }
      out += buffer.u(1) to body
      skip(6 + n)
    }
  }
  private fun skip(n: Int) { buffer = buffer.copyOfRange(n, buffer.size) }
}
