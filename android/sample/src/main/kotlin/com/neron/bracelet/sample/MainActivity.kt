package com.neron.bracelet.sample

import android.app.Activity
import android.content.pm.PackageManager
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.neron.bracelet.BraceletCentral
import com.neron.bracelet.BraceletClient
import com.neron.bracelet.BraceletException
import com.neron.bracelet.SimulatedBracelet
import com.neron.bracelet.SyncResult
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** A small screen to start from: find the bracelet, connect, read the last week. */
class MainActivity : Activity() {
  private val scope = MainScope()
  private lateinit var text: TextView
  private var job: Job? = null

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    text = TextView(this).apply { text = "Not connected"; textSize = 16f }
    val search = Button(this).apply { text = "Search for my bracelet"; setOnClickListener { searchOrAsk() } }
    val pretend = Button(this).apply { text = "Try with made-up data"; setOnClickListener { read("This data is made up.\n\n") { BraceletClient(SimulatedBracelet()) } } }
    val column = LinearLayout(this).apply {
      orientation = LinearLayout.VERTICAL
      setPadding(48, 48, 48, 48)
      addView(search); addView(pretend); addView(text)
    }
    setContentView(ScrollView(this).apply { fitsSystemWindows = true; addView(column) })
  }
  override fun onDestroy() { scope.cancel(); super.onDestroy() }

  private fun searchOrAsk() {
    if (BraceletCentral.permissions.all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) search()
    else requestPermissions(BraceletCentral.permissions, 1)
  }
  override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
    super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    if (grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }) search()
    else text.text = "Without the Bluetooth permission the bracelet cannot be found."
  }

  private fun search() = read("") {
    val central = BraceletCentral(this)
    val found = withTimeoutOrNull(20_000) { central.scan().first() }
    if (found == null) null else central.connect(found)
  }

  private fun read(note: String, open: suspend () -> BraceletClient?) {
    job?.cancel()
    text.text = "Reading…"
    job = scope.launch {
      var client: BraceletClient? = null
      text.text = try {
        client = open()
        if (client == null) "No bracelet found. Is it charged, close by, and not connected to another phone?" else note + describe(client.sync())
      } catch (e: BraceletException) {
        "Did not work: ${e.reason}"
      } finally {
        client?.disconnect()
      }
    }
  }

  private fun describe(r: SyncResult) = buildString {
    append("Battery ${r.battery?.let { "${it.level} %" } ?: "unknown"}\n")
    if (r.missing.isNotEmpty()) append("No answer about: ${r.missing.joinToString { it.name.lowercase() }}\n")
    for (d in r.days.reversed()) {
      append("\n${d.date}\n${d.totalSteps?.let { "$it steps" } ?: "No steps read"}\n")
      append(d.nights.firstOrNull()?.let { "Slept ${it.asleepMinutes / 60} h ${it.asleepMinutes % 60} min\n" } ?: "No sleep read\n")
      append(if (d.heart.isEmpty()) "No heart rate read\n" else "Heart rate ${d.heart.minOf { it.bpm }} to ${d.heart.maxOf { it.bpm }}\n")
    }
  }
}
