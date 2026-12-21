package net.kosyncbleproxy.core

/** A kosync server model: online/offline, account valid/invalid, stores progress. */
class FakeKosync : KosyncApi {
    var online = true
    var authOk = true
    var failWith: Int? = null
    var clock = 1_700_000_000L
    val progress = HashMap<String, Progress>()
    val calls = mutableListOf<String>()

    private fun <T> guard(call: String, ok: () -> KosyncResult<T>): KosyncResult<T> {
        calls += call
        if (!online) return KosyncResult.Failure(Status.OFFLINE, null, "unreachable")
        failWith?.let { return KosyncResult.Failure(if (it >= 500) Status.SERVER_ERROR else Status.BAD_REQUEST, it, "HTTP $it") }
        if (!authOk) return KosyncResult.Failure(Status.AUTH_FAILED, 401, "Unauthorized")
        return ok()
    }

    override suspend fun auth() = guard("auth") { KosyncResult.Success(Unit, 200) }

    override suspend fun getProgress(document: String) =
        guard("get $document") { KosyncResult.Success(progress[document], 200) }

    override suspend fun putProgress(update: ProgressUpdate) = guard("put ${update.document} ${update.progress}") {
        val ts = ++clock
        progress[update.document] =
            Progress(update.document, update.progress, update.percentage, update.device, update.deviceId, ts)
        KosyncResult.Success<Long?>(ts, 200)
    }

    /** Another device writes directly to the server. */
    fun externalWrite(document: String, position: String, deviceId: String = "OTHER") {
        progress[document] = Progress(document, position, 0.9, "Other", deviceId, ++clock)
    }
}

class MemoryQueue : QueueStore {
    val entries = LinkedHashMap<String, QueuedPut>()
    override suspend fun put(entry: QueuedPut) { entries[entry.update.document] = entry }
    override suspend fun get(document: String) = entries[document]
    override suspend fun all() = entries.values.toList()
    override suspend fun remove(entry: QueuedPut) {
        if (entries[entry.update.document] == entry) entries.remove(entry.update.document)
    }
}

class MemoryBaselines : BaselineStore {
    val map = HashMap<String, Baseline>()
    override suspend fun get(document: String) = map[document]
    override suspend fun set(document: String, baseline: Baseline) { map[document] = baseline }
}

class FakeRegistry : ReaderRegistry {
    val access = HashMap<String, Access>()
    val hellos = mutableListOf<String>()
    override suspend fun onHello(address: String, device: String, deviceId: String): Access {
        hellos += address
        return access.getOrPut(address) { Access.PENDING }
    }
    override suspend fun isAllowed(address: String) = access[address] == Access.ALLOWED
}

class MemoryLog : ActivityLog {
    val entries = mutableListOf<LogEntry>()
    override fun record(entry: LogEntry) { entries += entry }
}
