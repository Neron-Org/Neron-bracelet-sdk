package com.neron.bracelet

import com.neron.bracelet.BraceletProtocol as P
import java.time.Clock
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

private fun hex(s: String) = s.split(" ").map { it.toInt(16).toByte() }.toByteArray()
private val berlin = ZoneId.of("Europe/Berlin")
private val now = LocalDateTime.of(2026, 12, 18, 14, 7, 9)
private val clock = Clock.fixed(now.atZone(berlin).toInstant(), berlin)

// Real packets recorded from a device that speaks the same language (colmi_r02_client, MIT).
private val steps = listOf("43 f0 05 01 00 00 00 00 00 00 00 00 00 00 00 39", "43 23 08 13 10 00 05 c8 00 30 00 1b 00 00 00 a9", "43 23 08 13 14 01 05 b6 18 aa 04 69 03 00 00 83", "43 23 08 13 18 02 05 38 04 e1 00 95 00 00 00 52", "43 23 08 13 1c 03 05 05 02 6c 00 48 00 00 00 60", "43 23 08 13 4c 04 05 ef 01 63 00 44 00 00 00 6d").map(::hex)
private val heart = listOf(hex("15 00 18 05 00 00 00 00 00 00 00 00 00 00 00 32"), hex("15 01 80 ad b6 66 00 00 00 00 00 00 00 00 00 5f")) + (2 until 24).map {
  when (it) {
    15 -> hex("15 0f 00 00 59 00 00 00 00 00 00 00 00 00 00 7d")
    16 -> hex("15 10 00 6b 00 00 00 00 00 00 00 00 00 00 00 90")
    17 -> hex("15 11 60 00 00 00 00 00 00 00 00 00 00 00 6b f1")
    else -> P.packet(21, it)
  }
}

class BraceletTest {
  private fun client(b: SimulatedBracelet, timeout: Long = 400) = BraceletClient(b, timeout, clock)

  @Test fun packets() {
    assertArrayEquals(hex("03 00 00 00 00 00 00 00 00 00 00 00 00 00 00 03"), P.packet(3))
    (steps + heart).forEach { assertTrue(P.isPacket(it)) }
    assertFalse(P.isPacket(steps[1].copyOf().also { it[9]++ }))
    assertArrayEquals(hex("01 26 12 18 14 07 09 01"), P.setTime(now).copyOf(8))
    assertEquals(Battery(64, false), P.readBattery(hex("03 40 00 00 00 00 00 00 00 00 00 00 00 00 00 43")))
    assertArrayEquals(hex("80 ad b6 66"), P.askHeart(LocalDate.parse("2024-08-10")).copyOfRange(1, 5))
  }
  @Test fun recordedSteps() {
    assertEquals(listOf(false, false, false, false, false, true), (1..6).map { P.stepsDone(steps.take(it)) })
    assertEquals(mapOf("2023-08-13" to listOf(StepSlot(16, 48, 27), StepSlot(20, 1194, 873), StepSlot(24, 225, 149), StepSlot(28, 108, 72), StepSlot(76, 99, 68))), P.readSteps(steps))
  }
  @Test fun recordedHeartRate() {
    assertFalse(P.heartDone(heart.dropLast(1)))
    assertTrue(P.heartDone(heart))
    val full = "2024-08-10" to listOf(HeartSlot(180, 89), HeartSlot(192, 107), HeartSlot(204, 96), HeartSlot(216, 107))
    assertEquals(full, P.readHeart(heart))
    assertEquals("a lost packet must not move the rest", full, P.readHeart(heart.filter { it.u(1) != 5 }))
  }
  @Test fun longFrames() {
    assertEquals(0x4B37, P.crc16("123456789".toByteArray()))
    val r = FrameReader()
    val f = P.frame(0x27, bytes(1, 2, 0xBC, 4, 5))
    val got = (bytes(9, 9) + f).flatMap { r.push(byteArrayOf(it)) }
    assertArrayEquals(bytes(1, 2, 0xBC, 4, 5), got.single().second)
    val bad = f.copyOf().also { it[7] = 99 }
    assertArrayEquals(bytes(1, 2, 0xBC, 4, 5), r.push(bad + f).single().second)
  }
  @Test fun sleep() {
    val today = LocalDate.parse("2026-06-14")
    val n = P.readSleep(bytes(2, 0, 0, 41, 0, 36, 2, 2, 200, 3, 90, 4, 63, 5, 2, 2, 152, 1, 0, 110, 5, 30, 0, 2, 50, 3, 30), today)
    assertEquals(listOf("2026-06-14T00:41" to "2026-06-14T09:08", "2026-06-12T23:10" to "2026-06-13T00:30"), n.map { it.start to it.end })
    assertEquals(505, n[0].asleepMinutes)
    assertTrue(P.readSleep(bytes(1, 0, 0, 0, 0, 60, 0, 2, 30), today).isEmpty())
    assertTrue(P.readSleep(ByteArray(0), today).isEmpty())
  }

  @Test fun fullSync() = runBlocking {
    val b = SimulatedBracelet(clock = clock)
    val c = client(b)
    val r = c.sync()
    assertTrue(r.missing.isEmpty())
    assertEquals(Battery(82, false), r.battery)
    assertEquals((12..18).map { "2026-12-$it" }, r.days.map { it.date })
    assertTrue(r.days.all { it.nights.size == 1 && it.heart.isNotEmpty() && it.totalSteps!! > 0 })
    assertTrue("nothing from the future", r.days[6].steps.all { it.slot * 15 <= 847 } && r.days[6].heart.all { it.slot * 5 <= 847 })
    assertTrue(b.sent.any { it.u(0) == 22 && it.u(1) == 2 && it.u(3) == 5 })
    assertEquals(r.days, c.sync().days)
  }
  @Test fun helloFirstFirmware() = runBlocking {
    assertTrue(client(SimulatedBracelet(needsLogin = true, clock = clock)).sync(0).missing.isEmpty())
  }
  @Test fun unansweredIsMissingNotZero() = runBlocking {
    val r = client(SimulatedBracelet(hasSleep = false, silent = setOf(67), clock = clock), 100).sync(1)
    assertEquals(setOf(Reading.SLEEP, Reading.STEPS), r.missing)
    assertNull(r.days[0].totalSteps)
  }
  @Test fun pulse() = runBlocking {
    val b = SimulatedBracelet(clock = clock)
    assertEquals(67, client(b).measureHeartRate(2000))
    assertEquals(106, b.sent.last().u(0))
    assertNull(client(SimulatedBracelet(isWorn = false, clock = clock)).measureHeartRate(2000))
  }
  @Test fun questionsAtTheSameTimeWaitForEachOther() = runBlocking {
    val c = client(SimulatedBracelet(clock = clock))
    val a = async { c.battery() }
    val s = async { c.sync(0) }
    val b = async { c.battery() }
    assertEquals(listOf(82, 82, 82), listOf(a.await()?.level, s.await().battery?.level, b.await()?.level))
  }
  @Test fun lostConnection() = runBlocking {
    val b = SimulatedBracelet(silent = setOf(3), clock = clock)
    val c = client(b, 5000)
    launch { delay(50); b.close() }
    repeat(2) {
      try { c.battery(); fail("should throw") } catch (e: BraceletException) { assertEquals(BraceletException.Reason.DISCONNECTED, e.reason) }
    }
  }
}
