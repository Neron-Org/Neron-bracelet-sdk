package com.neron.bracelet

import com.neron.bracelet.BraceletException.Reason
import com.neron.bracelet.BraceletProtocol as P
import java.time.Clock
import java.time.LocalDateTime
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

enum class BraceletChannel { SHORT, LONG }
class Incoming(val channel: BraceletChannel, val bytes: ByteArray)

/** Anything that can carry bytes to a bracelet: Bluetooth ([BraceletCentral]) or a pretend one ([SimulatedBracelet]). */
interface BraceletTransport {
  /** Missing on some firmware, and then there is no sleep. */
  val hasLongChannel: Boolean
  /** What the bracelet sends, in order. Closed when the connection is lost. Read by one [BraceletClient] only. */
  val incoming: ReceiveChannel<Incoming>
  suspend fun send(bytes: ByteArray, channel: BraceletChannel)
  fun close()
}

/** Asks the bracelet questions, one at a time. A lost connection throws [BraceletException]. */
class BraceletClient(
  private val transport: BraceletTransport,
  private val timeoutMillis: Long = 4000,
  private val clock: Clock? = null,
) {
  private val line = Mutex()

  /** null when the bracelet does not answer. */
  suspend fun battery(): Battery? = ask(P.askBattery())?.let { P.readBattery(it[0]) }

  /**
   * Sets the bracelet's clock, then reads today and the days before it.
   * A question without an answer ends up in [SyncResult.missing].
   */
  suspend fun sync(daysBack: Int = 6): SyncResult {
    require(daysBack in 0..28)
    ask(P.setTime(now()))
    val log = ask(P.askHeartLog())?.first()
    if (log != null && (log.u(2) != 1 || log.u(3) != 5)) ask(P.setHeartLog(5))
    val battery = battery()
    val now = now()
    val today = now.toLocalDate()
    val minutes = now.hour * 60 + now.minute
    val days = sortedMapOf<String, Day>()
    val missing = mutableSetOf<Reading>()
    fun change(date: String, f: (Day) -> Day) { days[date] = f(days[date] ?: Day(date)) }
    // The bracelet can hold old readings in slots of today that have not happened yet.
    fun past(date: String, from: Int) = date < today.toString() || (date == today.toString() && from <= minutes)
    for (ago in 0..daysBack) {
      val steps = ask(P.askSteps(ago), done = P::stepsDone)
      if (steps == null) missing += Reading.STEPS
      else for ((date, list) in P.readSteps(steps)) change(date) { d -> d.copy(steps = list.filter { past(date, it.slot * 15) }) }
      val heart = ask(P.askHeart(today.minusDays(ago.toLong())), done = P::heartDone)
      if (heart == null) missing += Reading.HEART
      else P.readHeart(heart)?.let { (date, list) -> change(date) { d -> d.copy(heart = list.filter { past(date, it.slot * 5) }) } }
    }
    val sleep = sleep()
    if (sleep == null) missing += Reading.SLEEP
    else for (night in P.readSleep(sleep, today)) change(night.end.take(10)) { it.copy(nights = it.nights + night) }
    return SyncResult(battery, days.values.filter { it.date <= today.toString() }, missing)
  }

  /** Measures the pulse now: the middle of 5 readings, or null when there was no clear pulse. Takes up to [limitMillis]. */
  suspend fun measureHeartRate(limitMillis: Long = 40_000, onReading: (Int) -> Unit = {}): Int? = line.withLock {
    forgetOldAnswers()
    val seen = mutableListOf<Int>()
    try {
      transport.send(P.startLiveHeart(), BraceletChannel.SHORT)
      withTimeoutOrNull(limitMillis) {
        while (seen.size < 5) {
          val m = next()
          if (m.channel != BraceletChannel.SHORT || !P.isPacket(m.bytes) || m.bytes.u(0) != P.LIVE) continue
          val bpm = P.readLiveHeart(m.bytes) ?: break
          if (bpm in 30..230) { seen += bpm; onReading(bpm) }
        }
      }
    } finally {
      // Also when the caller gives up: the sensor must not stay on.
      withContext(NonCancellable) { runCatching { transport.send(P.stopLiveHeart(), BraceletChannel.SHORT) } }
    }
    if (seen.size == 5) seen.sorted()[2] else null
  }

  fun disconnect() = transport.close()

  private fun now(): LocalDateTime = LocalDateTime.now(clock ?: Clock.systemDefaultZone())

  private suspend fun sleep(): ByteArray? {
    if (!transport.hasLongChannel) return null
    askLong(P.askSleep())?.let { return it }
    // Some firmware answers only after a hello that carries a name.
    line.withLock {
      transport.send(P.login("neron"), BraceletChannel.LONG)
      transport.send(P.hello(), BraceletChannel.LONG)
    }
    return askLong(P.askSleep())
  }

  private suspend fun next(): Incoming = transport.incoming.receiveCatching().getOrNull() ?: throw BraceletException(Reason.DISCONNECTED)
  private fun forgetOldAnswers() { while (transport.incoming.tryReceive().isSuccess) Unit }

  private suspend fun ask(question: ByteArray, done: (List<ByteArray>) -> Boolean = { true }): List<ByteArray>? = line.withLock {
    forgetOldAnswers()
    withTimeoutOrNull(timeoutMillis) {
      transport.send(question, BraceletChannel.SHORT)
      val got = mutableListOf<ByteArray>()
      val command = question.u(0)
      while (true) {
        val m = next()
        val p = m.bytes
        if (m.channel != BraceletChannel.SHORT || !P.isPacket(p)) continue
        if (p.u(0) == command or 0x80) return@withTimeoutOrNull null // not supported
        if (p.u(0) != command) continue
        // A new first packet: what came before belongs to an older question.
        if ((command == P.HEART_DAY && p.u(1) == 0) || (command == P.STEPS_DAY && p.u(1) == 0xF0)) got.clear()
        got += p
        if (done(got)) break
      }
      got
    }
  }

  private suspend fun askLong(question: ByteArray): ByteArray? = line.withLock {
    forgetOldAnswers()
    val frames = FrameReader()
    withTimeoutOrNull(timeoutMillis) {
      transport.send(question, BraceletChannel.LONG)
      var answer: ByteArray? = null
      while (answer == null) {
        val m = next()
        if (m.channel == BraceletChannel.LONG) answer = frames.push(m.bytes).firstOrNull { it.first == question.u(1) && it.second.size > 1 }?.second
      }
      answer
    }
  }
}
