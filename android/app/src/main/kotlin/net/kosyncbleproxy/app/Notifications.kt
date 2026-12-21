package net.kosyncbleproxy.app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import kotlinx.coroutines.launch
import net.kosyncbleproxy.core.Access

class Notifications(private val context: Context) {
    private val nm = context.getSystemService(NotificationManager::class.java)

    init {
        nm.createNotificationChannel(
            NotificationChannel(CH_SERVICE, "Proxy service", NotificationManager.IMPORTANCE_LOW),
        )
        nm.createNotificationChannel(
            NotificationChannel(CH_ACCESS, "Reader access requests", NotificationManager.IMPORTANCE_HIGH),
        )
    }

    fun service(text: String): Notification =
        Notification.Builder(context, CH_SERVICE)
            .setSmallIcon(R.drawable.ic_stat_kosync)
            .setContentTitle("KOSync proxy running")
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(openApp())
            .build()

    fun updateService(text: String) = post(SERVICE_ID, service(text))

    /** Asks the user whether a new reader may sync through this phone. */
    fun askAccess(address: String, device: String) {
        fun action(label: String, access: Access) = Notification.Action.Builder(
            null, label,
            PendingIntent.getBroadcast(
                context, (address + access).hashCode(),
                Intent(context, AccessReceiver::class.java)
                    .putExtra(AccessReceiver.EXTRA_ADDRESS, address)
                    .putExtra(AccessReceiver.EXTRA_ACCESS, access.name),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            ),
        ).build()

        post(
            accessId(address),
            Notification.Builder(context, CH_ACCESS)
                .setSmallIcon(R.drawable.ic_stat_kosync)
                .setContentTitle("Allow “$device” to sync?")
                .setContentText("It wants to sync reading progress through this phone ($address).")
                .setOnlyAlertOnce(true)
                .setContentIntent(openApp())
                .addAction(action("Allow", Access.ALLOWED))
                .addAction(action("Deny", Access.DENIED))
                .build(),
        )
    }

    fun cancelAccess(address: String) = nm.cancel(accessId(address))

    private fun post(id: Int, n: Notification) {
        if (Build.VERSION.SDK_INT < 33 ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            nm.notify(id, n)
        }
    }

    private fun openApp() = PendingIntent.getActivity(
        context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
    )

    private fun accessId(address: String) = 1000 + (address.hashCode() and 0xFFFF)

    companion object {
        const val SERVICE_ID = 1
        private const val CH_SERVICE = "service"
        private const val CH_ACCESS = "access"
    }
}

/** Handles the Allow / Deny buttons of an access notification. */
class AccessReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val address = intent.getStringExtra(EXTRA_ADDRESS) ?: return
        val access = intent.getStringExtra(EXTRA_ACCESS)?.let(Access::valueOf) ?: return
        val graph = context.graph
        val pending = goAsync()
        graph.scope.launch {
            try {
                graph.dao.setAccess(address, access.name)
                graph.notifications.cancelAccess(address)
            } finally {
                pending.finish()
            }
        }
    }

    companion object {
        const val EXTRA_ADDRESS = "address"
        const val EXTRA_ACCESS = "access"
    }
}

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        val pending = goAsync()
        context.graph.scope.launch {
            try {
                if (context.graph.settings.current().startOnBoot) ProxyService.start(context)
            } finally {
                pending.finish()
            }
        }
    }
}
