package com.neron.bracelet

import com.neron.bracelet.BraceletProtocol as P
import java.time.Clock
import java.time.LocalDate
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.channels.Channel

/**
 * A pretend bracelet, for tests and for building your app before your bracelet arrives.
 * It answers with the same kind of bytes as a real one. Always tell people that this data is made up.
 */
class SimulatedBracelet(
  hasSleep: Boolean = true,
  /** Answers about sleep only after a hello, like some firmware. */
  private val needsLogin: Boolean = false,
  private val isWorn: Boolean = true,
  /** Commands this bracelet does not answer. */
  private val silent: Set<Int> = emptySet(),
  private val clock: Clock? = null,
) : BraceletTransport {
  override val hasLongChannel = hasSleep
  override val incoming = Channel<Incoming>(Channel.UNLIMITED)
  /** Everything the app has sent so far. */
  val sent: MutableList<ByteArray> = CopyOnWriteArrayList()
  private var loggedIn = false

  override fun close() { incoming.close() }

  override suspend fun send(bytes: ByteArray, channel: BraceletChannel) {
    sent += bytes
    if (channel == BraceletChannel.LONG) {
      if (bytes.u(1) == P.LOGIN) loggedIn = true
      if (bytes.u(1) == P.SLEEP && (!needsLogin || loggedIn)) sleep()
      return
    }
    val command = bytes.u(0)
    if (command in silent) return
    when (command) {
      P.TIME -> say(P.TIME)
      P.BATTERY -> say(P.BATTERY, 82, 0)
      P.HEART_LOG -> say(P.HEART_LOG, bytes.u(1), 1, if (bytes.u(1) == 2) bytes.u(3) else 30)
      P.STEPS_DAY -> steps(bytes.u(1))
      P.HEART_DAY -> heart(IntArray(4) { bytes.u(1 + it) })
      P.LIVE -> if (!isWorn) say(P.LIVE, 1, 1) else for (v in listOf(0, 0, 66, 67, 68, 69, 66)) say(P.LIVE, 1, 0, v)
    }
  }

  private fun say(command: Int, vararg data: Int) { incoming.trySend(Incoming(BraceletChannel.SHORT, P.packet(command, *data))) }

  private fun steps(ago: Int) {
    val day = LocalDate.now(clock ?: Clock.systemDefaultZone()).minusDays(ago.toLong())
    say(P.STEPS_DAY, 0xF0, 60, 1)
    for (i in 0 until 60) {
      val slot = i + 30
      val n = 40 + (slot * 73 + ago * 131) % 9 * (if (slot in 31..39 || slot in 69..75) 95 else 22)
      val m = n * 72 / 100
      say(P.STEPS_DAY, P.toBcd(day.year % 100), P.toBcd(day.monthValue), P.toBcd(day.dayOfMonth), slot, i, 60, 0, 0, n and 255, n shr 8, m and 255, m shr 8)
    }
  }

  private fun heart(midnight: IntArray) {
    val v = IntArray(295) { i -> if (i < 288 && i % 2 == 0) (if (i < 84) 52 + i % 9 else 68 + i * 7 % 31) else 0 }
    say(P.HEART_DAY, 0, 24, 5)
    say(P.HEART_DAY, 1, *midnight, *v.copyOfRange(0, 9))
    for (k in 2 until 24) say(P.HEART_DAY, k, *v.copyOfRange(9 + (k - 2) * 13, 9 + (k - 1) * 13))
  }

  private fun sleep() {
    val body = mutableListOf(7)
    for (ago in 0 until 7) {
      val parts = listOf(2, 40, 3, 55, 4, 20, 2, 70, 5, 4 + ago, 3, 35, 4, 30, 2, 90 + ago * 5, 4, 25)
      val total = parts.filterIndexed { i, _ -> i % 2 == 1 }.sum()
      val from = 23 * 60 + ago * 37 % 60
      val to = (from + total) % 1440
      body += listOf(ago, 0, from and 255, from shr 8, to and 255, to shr 8) + parts
    }
    val f = P.frame(P.SLEEP, bytes(*body.toIntArray()))
    for (i in f.indices step 20) incoming.trySend(Incoming(BraceletChannel.LONG, f.copyOfRange(i, minOf(i + 20, f.size))))
  }
}
