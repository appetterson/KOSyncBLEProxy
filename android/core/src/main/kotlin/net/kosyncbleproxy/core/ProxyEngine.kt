package net.kosyncbleproxy.core

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.ConcurrentHashMap

/** State of one reader connection. */
class ReaderSession(val address: String) {
    @Volatile var hello: Request.Hello? = null
}

sealed interface FlushOutcome {
    val document: String

    data class Sent(override val document: String) : FlushOutcome
    /** Another device synced since; the queued write was discarded. */
    data class Dropped(override val document: String) : FlushOutcome
    /** Could not flush now; the entry stays queued. */
    data class Failed(override val document: String, val status: Status) : FlushOutcome
}

/**
 * Turns reader requests into kosync calls (protocol.md §3) and owns the
 * offline queue (§5). Transport-agnostic: the BLE layer feeds it whole
 * messages per [ReaderSession].
 */
class ProxyEngine(
    private val kosync: () -> KosyncApi?,
    private val queue: QueueStore,
    private val baselines: BaselineStore,
    private val registry: ReaderRegistry,
    private val log: ActivityLog,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    @Volatile var credentialsValid: Boolean? = null
        private set

    private val documentLocks = ConcurrentHashMap<String, Mutex>()

    /** Call when the server URL or account changes. */
    fun onConfigChanged() {
        credentialsValid = null
    }

    /** Decodes and handles one message; returns the encoded response, or null if it cannot be answered. */
    suspend fun handle(session: ReaderSession, message: ByteArray): ByteArray? {
        val response = when (val d = Messages.decodeRequest(message)) {
            is DecodeResult.Ok -> handle(session, d.request)
            is DecodeResult.Invalid -> {
                record(session, "invalid", null, Status.BAD_REQUEST.wire, d.message)
                Response(d.id ?: return null, Status.BAD_REQUEST, message = d.message)
            }
        }
        return Messages.encodeResponse(response)
    }

    suspend fun handle(session: ReaderSession, request: Request): Response {
        val response = dispatch(session, request)
        // Every session starts with a hello; only a failed one is worth a log line.
        if (request is Request.Hello && response.status == Status.OK) return response
        val entry = LogEntry(clock(), readerName(session), request.opName, null, response.status.wire, response.message)
        log.record(
            when (request) {
                is Request.GetProgress -> entry.copy(document = request.document, title = request.title,
                    percentage = response.progress?.percentage, reason = request.reason)
                is Request.PutProgress -> entry.copy(document = request.document, title = request.title,
                    percentage = request.percentage, reason = request.reason)
                else -> entry
            },
        )
        return response
    }

    /** Sends every queued write. */
    suspend fun flushAll(): List<FlushOutcome> =
        queue.all().mapNotNull { entry -> withDocumentLock(entry.update.document) { flush(entry.update.document) } }

    private suspend fun dispatch(session: ReaderSession, request: Request): Response {
        if (request is Request.Hello) return hello(session, request)
        val hello = session.hello
            ?: return Response(request.id, Status.BAD_REQUEST, message = "hello required first")
        if (!registry.isAllowed(session.address)) {
            return Response(request.id, Status.NOT_ALLOWED, message = "reader not allowed on the phone")
        }
        val api = kosync() ?: return Response(request.id, Status.AUTH_FAILED, message = "no kosync account configured")
        return when (request) {
            is Request.AuthCheck -> authCheck(api, request)
            is Request.GetProgress -> withDocumentLock(request.document) { getProgress(api, request) }
            is Request.PutProgress -> withDocumentLock(request.document) { putProgress(api, request, hello) }
            is Request.Hello -> error("unreachable")
        }
    }

    private suspend fun hello(session: ReaderSession, req: Request.Hello): Response {
        if (req.protocol < ProtocolVersion.MIN) {
            return Response(req.id, Status.UNSUPPORTED_VERSION, protocol = ProtocolVersion.MAX,
                message = "proxy needs protocol ${ProtocolVersion.MIN}..${ProtocolVersion.MAX}")
        }
        session.hello = req
        val access = registry.onHello(session.address, req.device, req.deviceId)
        return Response(
            req.id, Status.OK,
            protocol = minOf(req.protocol, ProtocolVersion.MAX),
            hello = HelloInfo(access, serverConfigured = kosync() != null, credentialsValid = credentialsValid),
        )
    }

    private suspend fun authCheck(api: KosyncApi, req: Request.AuthCheck): Response =
        when (val r = track(api.auth())) {
            is KosyncResult.Success -> Response(req.id, Status.OK, r.httpStatus)
            is KosyncResult.Failure -> r.toResponse(req.id)
        }

    private suspend fun getProgress(api: KosyncApi, req: Request.GetProgress): Response {
        val pending = flush(req.document)
        if (pending is FlushOutcome.Failed) return Response(req.id, pending.status, message = "queued write could not be sent")
        return when (val r = track(api.getProgress(req.document))) {
            is KosyncResult.Success -> {
                baselines.set(req.document, r.value?.let(Baseline::Known) ?: Baseline.None)
                if (r.value == null) Response(req.id, Status.NOT_FOUND, r.httpStatus)
                else Response(req.id, Status.OK, r.httpStatus, progress = r.value)
            }
            is KosyncResult.Failure -> r.toResponse(req.id)
        }
    }

    private suspend fun putProgress(api: KosyncApi, req: Request.PutProgress, hello: Request.Hello): Response {
        val update = ProgressUpdate(
            document = req.document,
            progress = req.progress,
            percentage = req.percentage,
            device = withSuffix(req.device ?: hello.device),
            deviceId = req.deviceId ?: hello.deviceId,
        )
        return when (val r = track(api.putProgress(update))) {
            is KosyncResult.Success -> {
                queue.get(req.document)?.let { queue.remove(it) }
                baselines.set(req.document, Baseline.Known(update.asProgress(r.value)))
                Response(req.id, Status.OK, r.httpStatus, timestamp = r.value)
            }
            is KosyncResult.Failure ->
                if (r.isUnreachable()) {
                    queue.put(QueuedPut(update, clock()))
                    Response(req.id, Status.OK, message = "queued: ${r.message}")
                } else {
                    r.toResponse(req.id)
                }
        }
    }

    /** Flushes [document]'s queued write, if any. Caller holds the document lock. */
    private suspend fun flush(document: String): FlushOutcome? {
        val entry = queue.get(document) ?: return null
        val api = kosync() ?: return FlushOutcome.Failed(document, Status.AUTH_FAILED)
        val current = when (val r = track(api.getProgress(document))) {
            is KosyncResult.Success -> r.value
            is KosyncResult.Failure -> return failed(document, r)
        }
        val baseline = baselines.get(document)
        if (baseline != null && !baseline.matches(current)) {
            queue.remove(entry)
            baselines.set(document, current?.let(Baseline::Known) ?: Baseline.None)
            log.record(LogEntry(clock(), null, "flush", document, "dropped",
                "server progress changed since (now from ${current?.device ?: "nobody"})",
                percentage = entry.update.percentage))
            return FlushOutcome.Dropped(document)
        }
        return when (val r = track(api.putProgress(entry.update))) {
            is KosyncResult.Success -> {
                queue.remove(entry)
                baselines.set(document, Baseline.Known(entry.update.asProgress(r.value)))
                log.record(LogEntry(clock(), null, "flush", document, "sent", percentage = entry.update.percentage))
                FlushOutcome.Sent(document)
            }
            is KosyncResult.Failure -> failed(document, r)
        }
    }

    private fun failed(document: String, r: KosyncResult.Failure): FlushOutcome.Failed {
        log.record(LogEntry(clock(), null, "flush", document, r.status.wire, r.message))
        return FlushOutcome.Failed(document, r.status)
    }

    private fun <T> track(r: KosyncResult<T>): KosyncResult<T> {
        when {
            r is KosyncResult.Success -> credentialsValid = true
            r is KosyncResult.Failure && r.status == Status.AUTH_FAILED && r.httpStatus != null -> credentialsValid = false
        }
        return r
    }

    private suspend fun <T> withDocumentLock(document: String, block: suspend () -> T): T =
        documentLocks.computeIfAbsent(document) { Mutex() }.withLock { block() }

    private fun readerName(session: ReaderSession) = session.hello?.device ?: session.address

    private fun record(session: ReaderSession, op: String, document: String?, outcome: String, detail: String?) =
        log.record(LogEntry(clock(), readerName(session), op, document, outcome, detail))

    companion object {
        const val DEVICE_SUFFIX = " (via BLE proxy)"

        fun withSuffix(device: String) = if (device.endsWith(DEVICE_SUFFIX)) device else device + DEVICE_SUFFIX

        private val Request.opName
            get() = when (this) {
                is Request.Hello -> "hello"
                is Request.AuthCheck -> "auth_check"
                is Request.GetProgress -> "get_progress"
                is Request.PutProgress -> "put_progress"
            }

        private fun KosyncResult.Failure.toResponse(id: Long) = Response(id, status, httpStatus, message)

        /** Offline, or a gateway saying the server behind it is unreachable. */
        private fun KosyncResult.Failure.isUnreachable() = status == Status.OFFLINE || httpStatus in 502..504

        private fun ProgressUpdate.asProgress(timestamp: Long?) =
            Progress(document, progress, percentage, device, deviceId, timestamp)

        private fun Baseline.matches(current: Progress?): Boolean = when (this) {
            Baseline.None -> current == null
            is Baseline.Known -> current != null &&
                current.deviceId == progress.deviceId &&
                current.progress == progress.progress &&
                current.percentage == progress.percentage &&
                (current.timestamp == null || progress.timestamp == null || current.timestamp == progress.timestamp)
        }
    }
}
