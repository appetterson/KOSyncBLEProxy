package net.kosyncbleproxy.app

import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.util.Log
import androidx.lifecycle.LifecycleService
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch

/**
 * Foreground service that runs the GATT server while the proxy is on, and
 * flushes the offline queue whenever the network comes back.
 */
class ProxyService : LifecycleService() {
    private lateinit var server: GattProxyServer
    private val graph get() = applicationContext.graph

    override fun onCreate() {
        super.onCreate()
        try {
            startForeground(
                Notifications.SERVICE_ID,
                graph.notifications.service("Starting…"),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } catch (e: SecurityException) {
            // Bluetooth permissions missing: the UI asks for them before starting.
            Log.w(TAG, "cannot start foreground service", e)
            stopSelf()
            return
        }

        server = GattProxyServer(this, graph.engine, graph.scope)
        _readers.value = emptyList()
        _running.value = true

        registerReceiver(bluetoothState, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))
        getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(network)
        server.start()

        lifecycleScope.launch { server.readers.collect { _readers.value = it } }
        lifecycleScope.launch {
            combine(server.readers, server.advertising, graph.dao.observeQueued()) { readers, adv, queued ->
                buildString {
                    append(if (adv) "Advertising" else "Bluetooth off or unavailable")
                    append(" · ${readers.size} connected")
                    if (queued.isNotEmpty()) append(" · ${queued.size} queued")
                }
            }.collect { graph.notifications.updateService(it) }
        }
        graph.scope.launch { graph.engine.flushAll() }
    }

    override fun onDestroy() {
        if (_running.value) {
            unregisterReceiver(bluetoothState)
            getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(network)
            server.stop()
        }
        _running.value = false
        _readers.value = emptyList()
        super.onDestroy()
    }

    private val bluetoothState = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, -1)) {
                BluetoothAdapter.STATE_ON -> server.start()
                BluetoothAdapter.STATE_TURNING_OFF, BluetoothAdapter.STATE_OFF -> server.stop()
            }
        }
    }

    private val network = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            graph.scope.launch {
                delay(2_000) // let DNS and routes settle
                graph.engine.flushAll()
            }
        }
    }

    companion object {
        private const val TAG = "ProxyService"

        private val _running = MutableStateFlow(false)
        val running: StateFlow<Boolean> = _running

        private val _readers = MutableStateFlow<List<ConnectedReader>>(emptyList())
        val readers: StateFlow<List<ConnectedReader>> = _readers

        fun start(context: Context) {
            context.startForegroundService(Intent(context, ProxyService::class.java))
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, ProxyService::class.java))
        }
    }
}
