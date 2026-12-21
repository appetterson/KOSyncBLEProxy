package net.kosyncbleproxy.app

import android.app.Application
import android.content.Context
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import net.kosyncbleproxy.core.ActivityLog
import net.kosyncbleproxy.core.KosyncClient
import net.kosyncbleproxy.core.ProxyEngine

class ProxyApp : Application() {
    lateinit var graph: AppGraph
        private set

    override fun onCreate() {
        super.onCreate()
        graph = AppGraph(this)
    }
}

val Context.graph: AppGraph get() = (applicationContext as ProxyApp).graph

/** Process-wide objects shared by the service, receivers and UI. */
class AppGraph(context: Context) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val settings = SettingsRepo(context)
    val dao = AppDb.open(context).dao()
    val notifications = Notifications(context)

    @Volatile private var kosync: KosyncClient? = null

    private val activityLog = ActivityLog { e ->
        scope.launch {
            val (document, title) = e.document to e.title
            if (document != null && !title.isNullOrBlank()) dao.upsertBook(BookEntity(document, title))
            dao.insertLog(LogEntity(0, e.time, e.reader, e.op, e.document, e.outcome, e.detail, e.title, e.percentage, e.reason))
            dao.pruneLog(LOG_KEEP)
        }
    }

    val engine = ProxyEngine(
        kosync = { kosync },
        queue = RoomQueueStore(dao),
        baselines = RoomBaselineStore(dao),
        registry = RoomReaderRegistry(dao) { address, device -> notifications.askAccess(address, device) },
        log = activityLog,
    )

    init {
        scope.launch {
            settings.flow
                .map { Triple(it.serverUrl, it.credentials, it.trustUserCas) }
                .distinctUntilChanged()
                .collect { (url, creds, trust) ->
                    kosync = if (creds == null) null else Http.kosync(url, creds, trust)
                    engine.onConfigChanged()
                }
        }
    }

    companion object {
        const val LOG_KEEP = 500
    }
}
