package net.kosyncbleproxy.app

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.os.Build
import android.os.ParcelUuid
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import net.kosyncbleproxy.core.Framing
import net.kosyncbleproxy.core.ProxyEngine
import net.kosyncbleproxy.core.ReaderSession
import net.kosyncbleproxy.core.Reassembler
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** GATT layout from protocol.md §1.1. */
object GattIds {
    val SERVICE: UUID = UUID.fromString("d9abbe42-d24a-4cd7-9405-20cf4a89e102")
    val RX: UUID = UUID.fromString("38b30876-2bfa-44c6-a1fe-2fc97fd66bbd")
    val TX: UUID = UUID.fromString("3f49760c-18c6-4266-938e-619d1effe8d8")
    val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
}

data class ConnectedReader(val address: String, val name: String?, val mtu: Int, val subscribed: Boolean)

/**
 * The phone's side of the BLE link: advertises the proxy service, reassembles
 * chunked requests from each connected reader, hands them to [ProxyEngine] and
 * sends the chunked responses back as TX notifications, one at a time.
 *
 * Callers must hold BLUETOOTH_CONNECT and BLUETOOTH_ADVERTISE.
 */
@SuppressLint("MissingPermission")
class GattProxyServer(
    private val context: Context,
    private val engine: ProxyEngine,
    private val scope: CoroutineScope,
) {
    private val manager = context.getSystemService(BluetoothManager::class.java)
    private var server: BluetoothGattServer? = null
    private var tx: BluetoothGattCharacteristic? = null
    private val links = ConcurrentHashMap<String, Link>()

    private val _readers = MutableStateFlow<List<ConnectedReader>>(emptyList())
    val readers: StateFlow<List<ConnectedReader>> = _readers

    private val _advertising = MutableStateFlow(false)
    val advertising: StateFlow<Boolean> = _advertising

    private inner class Link(val device: BluetoothDevice) {
        val session = ReaderSession(device.address)
        val reassembler = Reassembler()
        var mtu = Framing.MIN_MTU
        var subscribed = false
        val outbox = ArrayDeque<ByteArray>()
        var sending = false
        var nextMsgId = 0
    }

    /** Opens the GATT server and starts advertising. False if Bluetooth is unavailable or off. */
    @Synchronized
    fun start(): Boolean {
        if (server != null) return true
        val adapter = manager.adapter ?: return false
        if (!adapter.isEnabled) return false
        val s = manager.openGattServer(context, callback) ?: return false
        server = s
        s.addService(buildService()) // advertising starts in onServiceAdded
        return true
    }

    @Synchronized
    fun stop() {
        manager.adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback)
        _advertising.value = false
        server?.let { s -> links.values.forEach { s.cancelConnection(it.device) }; s.close() }
        server = null
        tx = null
        links.clear()
        publish()
    }

    private fun buildService(): BluetoothGattService {
        val service = BluetoothGattService(GattIds.SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        service.addCharacteristic(
            BluetoothGattCharacteristic(
                GattIds.RX,
                BluetoothGattCharacteristic.PROPERTY_WRITE,
                BluetoothGattCharacteristic.PERMISSION_WRITE_ENCRYPTED,
            ),
        )
        val txChar = BluetoothGattCharacteristic(
            GattIds.TX,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ_ENCRYPTED,
        )
        txChar.addDescriptor(
            BluetoothGattDescriptor(
                GattIds.CCCD,
                BluetoothGattDescriptor.PERMISSION_READ_ENCRYPTED or BluetoothGattDescriptor.PERMISSION_WRITE_ENCRYPTED,
            ),
        )
        service.addCharacteristic(txChar)
        tx = txChar
        return service
    }

    private fun startAdvertising() {
        val advertiser = manager.adapter?.bluetoothLeAdvertiser ?: return
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .build()
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(GattIds.SERVICE))
            .build()
        advertiser.startAdvertising(settings, data, advertiseCallback)
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) { _advertising.value = true }
        override fun onStartFailure(errorCode: Int) {
            Log.w(TAG, "advertising failed: $errorCode")
            _advertising.value = false
        }
    }

    private val callback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            if (status == BluetoothGatt.GATT_SUCCESS) startAdvertising()
            else Log.w(TAG, "addService failed: $status")
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            when (newState) {
                BluetoothProfile.STATE_CONNECTED -> links.getOrPut(device.address) { Link(device) }
                BluetoothProfile.STATE_DISCONNECTED -> links.remove(device.address)
            }
            publish()
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            links[device.address]?.let { synchronized(it) { it.mtu = mtu } }
            publish()
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            val link = links.getOrPut(device.address) { Link(device) }
            val ok = characteristic.uuid == GattIds.RX && !preparedWrite && offset == 0 && value != null
            if (responseNeeded) {
                val status = when {
                    ok -> BluetoothGatt.GATT_SUCCESS
                    offset != 0 -> BluetoothGatt.GATT_INVALID_OFFSET
                    else -> BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                }
                server?.sendResponse(device, requestId, status, 0, null)
            }
            if (!ok) return
            val message = synchronized(link) { link.reassembler.accept(value!!) } ?: return
            scope.launch {
                val response = engine.handle(link.session, message) ?: return@launch
                publish()
                send(link, response)
            }
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            val isCccd = descriptor.uuid == GattIds.CCCD && value != null && value.size == 2
            if (isCccd) {
                links.getOrPut(device.address) { Link(device) }.subscribed = (value!![0].toInt() and 0x01) != 0
                publish()
            }
            if (responseNeeded) {
                server?.sendResponse(
                    device, requestId,
                    if (isCccd) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED,
                    0, null,
                )
            }
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, descriptor: BluetoothGattDescriptor,
        ) {
            val on = links[device.address]?.subscribed == true
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, byteArrayOf(if (on) 1 else 0, 0))
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            links[device.address]?.let { pump(it, sent = true) }
        }
    }

    private fun send(link: Link, message: ByteArray) {
        synchronized(link) {
            if (!link.subscribed) {
                Log.w(TAG, "${link.device.address} not subscribed to TX; dropping response")
                return
            }
            val msgId = link.nextMsgId
            link.nextMsgId = (link.nextMsgId + 1) and 0xFFFF
            link.outbox.addAll(Framing.split(msgId, message, link.mtu))
        }
        pump(link, sent = false)
    }

    /** Sends the next chunk unless one is in flight. [sent]: the previous one completed. */
    private fun pump(link: Link, sent: Boolean) {
        synchronized(link) {
            if (sent) link.sending = false
            while (!link.sending) {
                val chunk = link.outbox.removeFirstOrNull() ?: return
                if (notify(link.device, chunk)) link.sending = true
                else Log.w(TAG, "notify to ${link.device.address} failed; chunk dropped")
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun notify(device: BluetoothDevice, value: ByteArray): Boolean {
        val s = server ?: return false
        val c = tx ?: return false
        return if (Build.VERSION.SDK_INT >= 33) {
            s.notifyCharacteristicChanged(device, c, false, value) == BluetoothStatusCodes.SUCCESS
        } else {
            c.value = value
            s.notifyCharacteristicChanged(device, c, false)
        }
    }

    private fun publish() {
        _readers.value = links.values.map {
            ConnectedReader(it.device.address, it.session.hello?.device, it.mtu, it.subscribed)
        }
    }

    private companion object {
        const val TAG = "GattProxyServer"
    }
}
