package com.neron.bracelet

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import com.neron.bracelet.BraceletException.Reason
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull

/** Save [address] to connect again later without a search. */
data class FoundBracelet(val address: String, val name: String, val rssi: Int)

/** Finds a bracelet and connects to it over Bluetooth. Ask the person for [permissions] first. */
@SuppressLint("MissingPermission") // Checked in adapter().
class BraceletCentral(context: Context) {
  private val context = context.applicationContext

  companion object {
    /** What to ask the person for, depending on the Android version. Up to Android 11, location must be switched on too. */
    val permissions: Array<String> =
      if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
      else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
  }

  private fun adapter(): BluetoothAdapter {
    if (permissions.any { context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }) throw BraceletException(Reason.BLUETOOTH_NOT_ALLOWED)
    val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter
    if (adapter == null || !adapter.isEnabled) throw BraceletException(Reason.BLUETOOTH_OFF)
    return adapter
  }

  /** Bracelets nearby, until you stop collecting. Pass an empty list to see every Bluetooth device with a name. */
  fun scan(namePrefixes: List<String> = listOf("H59")): Flow<FoundBracelet> = callbackFlow {
    val scanner = adapter().bluetoothLeScanner ?: throw BraceletException(Reason.BLUETOOTH_OFF)
    val callback = object : ScanCallback() {
      override fun onScanResult(callbackType: Int, result: ScanResult) {
        val name = result.scanRecord?.deviceName ?: result.device.name ?: return
        if (namePrefixes.isEmpty() || namePrefixes.any { name.startsWith(it, ignoreCase = true) }) {
          trySend(FoundBracelet(result.device.address, name, result.rssi))
        }
      }
      override fun onScanFailed(errorCode: Int) { close(BraceletException(Reason.SEARCH_FAILED)) }
    }
    scanner.startScan(null, ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), callback)
    awaitClose { runCatching { scanner.stopScan(callback) } }
  }

  suspend fun connect(bracelet: FoundBracelet, timeoutMillis: Long = 20_000) = connect(bracelet.address, timeoutMillis)

  suspend fun connect(address: String, timeoutMillis: Long = 20_000): BraceletClient {
    val device = adapter().getRemoteDevice(address)
    val link = Link()
    var ready = false
    try {
      link.open(context, device)
      withTimeoutOrNull(timeoutMillis) { link.ready.await() } ?: throw BraceletException(Reason.TIMED_OUT)
      ready = true
    } finally {
      if (!ready) link.close()
    }
    return BraceletClient(link)
  }
}

/** One open connection. Android allows one Bluetooth operation at a time, so each step starts when the last one has ended. */
@SuppressLint("MissingPermission")
@Suppress("DEPRECATION") // The older calls are for Android 12 and below.
private class Link : BluetoothGattCallback(), BraceletTransport {
  val ready = CompletableDeferred<Unit>()
  override val incoming = Channel<Incoming>(Channel.UNLIMITED)
  @Volatile override var hasLongChannel = false
    private set
  @Volatile private var gatt: BluetoothGatt? = null
  @Volatile private var closed = false
  @Volatile private var mtu = 23
  @Volatile private var written: CompletableDeferred<Boolean>? = null
  private val writing = Mutex()
  private val found = mutableMapOf<String, BluetoothGattCharacteristic>()
  private val toSubscribe = ArrayDeque<BluetoothGattCharacteristic>()

  fun open(context: Context, device: BluetoothDevice) {
    gatt = device.connectGatt(context, false, this, BluetoothDevice.TRANSPORT_LE)
  }

  override fun close() = end(Reason.DISCONNECTED)

  @Synchronized private fun end(reason: Reason) {
    if (closed) return
    closed = true
    ready.completeExceptionally(BraceletException(reason))
    written?.complete(false)
    incoming.close()
    runCatching { gatt?.disconnect(); gatt?.close() }
  }

  override suspend fun send(bytes: ByteArray, channel: BraceletChannel) = writing.withLock {
    val to = found[if (channel == BraceletChannel.SHORT) BraceletProtocol.WRITE else BraceletProtocol.LONG_WRITE]
    val g = gatt
    if (closed || to == null || g == null) throw BraceletException(Reason.DISCONNECTED)
    val type = if (to.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE != 0) BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
      else BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
    for (from in bytes.indices step mtu - 3) {
      val part = bytes.copyOfRange(from, minOf(from + mtu - 3, bytes.size))
      val wait = CompletableDeferred<Boolean>()
      written = wait
      val started = if (Build.VERSION.SDK_INT >= 33) g.writeCharacteristic(to, part, type) == BluetoothStatusCodes.SUCCESS
        else { to.writeType = type; to.value = part; g.writeCharacteristic(to) }
      // Checked again: the connection may have ended before "written" was set.
      if (!started || closed || !wait.await()) throw BraceletException(Reason.DISCONNECTED)
    }
  }

  override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
    if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) end(Reason.DISCONNECTED)
    else if (newState == BluetoothProfile.STATE_CONNECTED && !g.requestMtu(247)) g.discoverServices()
  }
  override fun onMtuChanged(g: BluetoothGatt, newMtu: Int, status: Int) {
    if (status == BluetoothGatt.GATT_SUCCESS) mtu = newMtu
    if (found.isEmpty()) g.discoverServices()
  }
  override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
    if (found.isNotEmpty()) return
    for (s in g.services) for (c in s.characteristics) found[c.uuid.toString().lowercase()] = c
    val notify = found[BraceletProtocol.NOTIFY]
    if (notify == null || found[BraceletProtocol.WRITE] == null) { end(Reason.NOT_A_BRACELET); return }
    toSubscribe += notify
    val long = found[BraceletProtocol.LONG_NOTIFY]
    if (long != null && found[BraceletProtocol.LONG_WRITE] != null) { hasLongChannel = true; toSubscribe += long }
    subscribeNext(g)
  }

  private fun subscribeNext(g: BluetoothGatt) {
    val c = toSubscribe.firstOrNull() ?: run { ready.complete(Unit); return }
    val d = c.getDescriptor(UUID.fromString("00002902-0000-1000-8000-00805f9b34fb"))
    val on = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
    val started = g.setCharacteristicNotification(c, true) && d != null &&
      (if (Build.VERSION.SDK_INT >= 33) g.writeDescriptor(d, on) == BluetoothStatusCodes.SUCCESS else { d.value = on; g.writeDescriptor(d) })
    if (!started) subscribed(g, false)
  }
  private fun subscribed(g: BluetoothGatt, ok: Boolean) {
    val c = toSubscribe.removeFirstOrNull() ?: return
    if (!ok) {
      if (c.uuid.toString().lowercase() == BraceletProtocol.NOTIFY) { end(Reason.NOT_A_BRACELET); return }
      hasLongChannel = false
    }
    subscribeNext(g)
  }
  override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) = subscribed(g, status == BluetoothGatt.GATT_SUCCESS)
  override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) { written?.complete(status == BluetoothGatt.GATT_SUCCESS) }

  override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) = hear(c, value)
  @Deprecated("Used by Android 12 and below")
  override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
    if (Build.VERSION.SDK_INT < 33) c.value?.let { hear(c, it.copyOf()) }
  }
  private fun hear(c: BluetoothGattCharacteristic, value: ByteArray) {
    when (c.uuid.toString().lowercase()) {
      BraceletProtocol.NOTIFY -> incoming.trySend(Incoming(BraceletChannel.SHORT, value))
      BraceletProtocol.LONG_NOTIFY -> incoming.trySend(Incoming(BraceletChannel.LONG, value))
    }
  }
}
