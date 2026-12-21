package net.kosyncbleproxy.core

/** A progress write waiting for the server to be reachable. */
data class QueuedPut(val update: ProgressUpdate, val queuedAt: Long)

/** Persistent offline queue, at most one entry per document. */
interface QueueStore {
    /** Stores [entry], replacing any entry for the same document. */
    suspend fun put(entry: QueuedPut)
    suspend fun get(document: String): QueuedPut?
    suspend fun all(): List<QueuedPut>

    /** Removes [entry] only if it is still the stored entry for its document. */
    suspend fun remove(entry: QueuedPut)
}

/** The last server progress the proxy saw for a document (design.md, "Conflict check on flush"). */
sealed interface Baseline {
    /** The server had no progress for the document. */
    data object None : Baseline
    data class Known(val progress: Progress) : Baseline
}

interface BaselineStore {
    /** Null when the proxy has never seen the server's progress for [document]. */
    suspend fun get(document: String): Baseline?
    suspend fun set(document: String, baseline: Baseline)
}

/** The phone's allowlist of readers, keyed by bonded identity address. */
interface ReaderRegistry {
    /** Records a hello; an unknown reader becomes pending and the user is asked. */
    suspend fun onHello(address: String, device: String, deviceId: String): Access
    suspend fun isAllowed(address: String): Boolean
}

data class LogEntry(
    val time: Long,
    val reader: String?,
    val op: String,
    val document: String?,
    val outcome: String,
    val detail: String? = null,
    /** The book's title, when the reader sent one. */
    val title: String? = null,
    /** Reading position, 0.0 … 1.0, when the operation carried one. */
    val percentage: Double? = null,
    /** Why the reader made the request (protocol.md §3.3), when it said. */
    val reason: String? = null,
)

/** Activity log. Implementations must never be handed credentials. */
fun interface ActivityLog {
    fun record(entry: LogEntry)
}
