package net.kosyncbleproxy.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import net.kosyncbleproxy.core.Access
import net.kosyncbleproxy.core.Credentials
import net.kosyncbleproxy.core.KosyncResult
import java.text.DateFormat
import java.util.Date

@Composable
private fun Section(title: String, content: @Composable () -> Unit) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            content()
        }
    }
}

@Composable
private fun LabeledSwitch(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        Switch(checked, onChange)
    }
}

private fun time(t: Long): String = DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.MEDIUM).format(Date(t))

@Composable
fun StatusScreen(modifier: Modifier, permissionsGranted: Boolean, requestPermissions: () -> Unit) {
    val context = LocalContext.current
    val graph = context.graph
    val scope = rememberCoroutineScope()
    val running by ProxyService.running.collectAsState()
    val connected by ProxyService.readers.collectAsState()
    val readers by graph.dao.observeReaders().collectAsState(emptyList())
    val queued by graph.dao.observeQueued().collectAsState(emptyList())
    val settings by graph.settings.flow.collectAsState(null)

    Column(
        modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Section("Proxy") {
            if (!permissionsGranted) {
                Text("Bluetooth and notification permissions are needed.")
                Button(requestPermissions) { Text("Grant permissions") }
            } else {
                LabeledSwitch(if (running) "Running" else "Stopped", running) { on ->
                    if (on) ProxyService.start(context) else ProxyService.stop(context)
                }
            }
            if (settings?.credentials == null) Text("No kosync account set up yet (Server tab).", color = MaterialTheme.colorScheme.error)
        }

        // Readers connect only for the length of a sync, so live connections are shown
        // inline here rather than in their own list, where they would flash and vanish.
        val connectedNow = connected.mapTo(HashSet()) { it.address }
        Section("Readers") {
            if (readers.isEmpty()) Text("None yet. A reader appears here after its first hello.")
            readers.forEach { r ->
                Column {
                    Text("${r.device} · ${r.address}")
                    val seen = if (r.address in connectedNow) "connected now" else "last seen ${time(r.lastSeen)}"
                    Text("${r.access.lowercase()} · $seen", style = MaterialTheme.typography.bodySmall)
                    Row {
                        if (r.access != Access.ALLOWED.name) TextButton({ scope.launch { graph.dao.setAccess(r.address, Access.ALLOWED.name); graph.notifications.cancelAccess(r.address) } }) { Text("Allow") }
                        if (r.access != Access.DENIED.name) TextButton({ scope.launch { graph.dao.setAccess(r.address, Access.DENIED.name); graph.notifications.cancelAccess(r.address) } }) { Text("Deny") }
                        TextButton({ scope.launch { graph.dao.deleteReader(r.address) } }) { Text("Forget") }
                    }
                }
                HorizontalDivider()
            }
        }

        Section("Queued writes (${queued.size})") {
            queued.forEach { Text("${it.document.take(12)}… · ${"%.1f".format(it.percentage * 100)}% · ${time(it.queuedAt)}") }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button({ graph.scope.launch { graph.engine.flushAll() } }, enabled = queued.isNotEmpty()) { Text("Flush now") }
                OutlinedButton({ scope.launch { graph.dao.clearQueue() } }, enabled = queued.isNotEmpty()) { Text("Clear") }
            }
        }
    }
}

@Composable
fun SettingsScreen(modifier: Modifier) {
    val graph = LocalContext.current.graph
    val scope = rememberCoroutineScope()
    val saved by graph.settings.flow.collectAsState(null)

    var url by remember { mutableStateOf("") }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var trust by remember { mutableStateOf(false) }
    var boot by remember { mutableStateOf(false) }
    var loaded by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(saved) {
        val s = saved ?: return@LaunchedEffect
        if (!loaded) {
            url = s.serverUrl; username = s.username; trust = s.trustUserCas; boot = s.startOnBoot
            loaded = true
        }
    }

    fun pending(): AppSettings? {
        val s = saved ?: return null
        return s.copy(
            serverUrl = url.trim(), username = username.trim(), trustUserCas = trust, startOnBoot = boot,
            key = if (password.isNotEmpty()) Credentials.keyFor(password) else s.key,
        )
    }

    fun describe(r: KosyncResult<*>) = when (r) {
        is KosyncResult.Success -> "OK (HTTP ${r.httpStatus})"
        is KosyncResult.Failure -> "${r.status.wire}${r.httpStatus?.let { " (HTTP $it)" } ?: ""}: ${r.message}"
    }

    Column(
        modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        OutlinedTextField(url, { url = it }, Modifier.fillMaxWidth(), label = { Text("Server URL") },
            placeholder = { Text("https://sync.koreader.rocks") }, singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
        OutlinedTextField(username, { username = it }, Modifier.fillMaxWidth(), label = { Text("Username") }, singleLine = true)
        OutlinedTextField(password, { password = it }, Modifier.fillMaxWidth(), singleLine = true,
            label = { Text(if (saved?.key.isNullOrEmpty()) "Password" else "Password (saved; type to change)") },
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
        LabeledSwitch("Trust user-installed CAs (self-signed servers)", trust) { trust = it }
        LabeledSwitch("Start proxy on boot", boot) { boot = it }

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button({
                val s = pending() ?: return@Button
                scope.launch { graph.settings.save(s); password = ""; result = "Saved" }
            }) { Text("Save") }
            OutlinedButton({
                val s = pending() ?: return@OutlinedButton
                val client = Http.kosync(s.serverUrl, s.credentials, s.trustUserCas)
                if (client == null) { result = "Invalid server URL"; return@OutlinedButton }
                result = "Testing…"
                scope.launch {
                    // /healthcheck is optional; some servers (e.g. BookOrbit) don't have it.
                    val health = when (val h = client.healthcheck()) {
                        is KosyncResult.Failure if h.httpStatus == 404 -> "no /healthcheck (optional, fine)"
                        else -> describe(h)
                    }
                    val auth = if (s.credentials == null) "no account entered" else describe(client.auth())
                    result = "Server: $health\nLogin: $auth"
                }
            }) { Text("Test") }
            OutlinedButton({
                val s = pending() ?: return@OutlinedButton
                val client = Http.kosync(s.serverUrl, null, s.trustUserCas)
                if (client == null || s.username.isEmpty() || password.isEmpty()) {
                    result = "Enter server URL, username and password to register"; return@OutlinedButton
                }
                result = "Registering…"
                scope.launch {
                    val r = client.register(s.username, password)
                    result = "Register: ${describe(r)}"
                    if (r is KosyncResult.Success) { graph.settings.save(s); password = "" }
                }
            }) { Text("Register") }
        }
        result?.let { Text(it) }
        Spacer(Modifier.width(1.dp))
        Text(
            "The password is stored only as the MD5 key kosync uses. Readers never receive it.",
            style = MaterialTheme.typography.bodySmall,
        )
    }
}

@Composable
fun LogScreen(modifier: Modifier) {
    val graph = LocalContext.current.graph
    val scope = rememberCoroutineScope()
    val entries by graph.dao.observeLog(AppGraph.LOG_KEEP).collectAsState(emptyList())
    val listState = rememberLazyListState()
    // Newest entries are at the top. Keyed items keep the scroll anchored on the old
    // first entry, so new ones would land above the view. If the user was looking at
    // the old newest entry, scroll up to the new ones; if they had scrolled down, stay.
    var shownNewest by remember { mutableStateOf<Long?>(null) }
    val newestId = entries.firstOrNull()?.id
    LaunchedEffect(newestId) {
        val previousTop = entries.indexOfFirst { it.id == shownNewest }
        if (previousTop > 0 && listState.firstVisibleItemIndex <= previousTop) listState.animateScrollToItem(0)
        shownNewest = newestId
    }
    Column(modifier.fillMaxSize().padding(horizontal = 16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("${entries.size} entries", Modifier.weight(1f))
            TextButton({ scope.launch { graph.dao.clearLog() } }) { Text("Clear") }
        }
        LazyColumn(state = listState, verticalArrangement = Arrangement.spacedBy(6.dp)) {
            items(entries, key = { it.id }) { e ->
                Column {
                    Text("${time(e.time)} · ${e.reader ?: "proxy"}", style = MaterialTheme.typography.bodySmall)
                    Text(logLine(e))
                    e.detail?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                }
                HorizontalDivider()
            }
        }
    }
}

private fun logLine(e: LogEntity): String {
    val action = when (e.op) {
        "get_progress" -> "Pull"
        "put_progress" -> "Push"
        "flush" -> "Sent queued"
        "auth_check" -> "Checked account"
        "hello" -> "Connect"
        "invalid" -> "Bad message"
        else -> e.op
    }
    val book = e.title?.takeIf { it.isNotBlank() } ?: e.document?.let { "${it.take(12)}…" }
    val pct = e.percentage?.let { " at ${Math.round(it * 100)}%" }.orEmpty()
    val outcome = if (e.outcome == "ok") "" else " → ${e.outcome}"
    val why = e.reason?.let { r ->
        " · " + when (r) {
            "manual" -> "Manual"
            "open" -> "Open book"
            "wake" -> "Wake"
            "sleep" -> "Sleep"
            "close" -> "Close book"
            "pages" -> "Page turn"
            else -> r
        }
    }.orEmpty()
    return listOfNotNull(action, book).joinToString(" ") + pct + why + outcome
}
