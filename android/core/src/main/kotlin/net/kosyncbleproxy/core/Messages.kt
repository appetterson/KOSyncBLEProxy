package net.kosyncbleproxy.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

/** Protocol versions this proxy speaks (protocol.md §6). */
object ProtocolVersion {
    const val MIN = 1
    const val MAX = 1
}

/** Requests from protocol.md §3. */
sealed interface Request {
    val id: Long

    data class Hello(override val id: Long, val protocol: Int, val device: String, val deviceId: String) : Request
    data class AuthCheck(override val id: Long) : Request
    /** [title] and [reason] (why the reader asked) are for the activity log only. */
    data class GetProgress(
        override val id: Long,
        val document: String,
        val title: String? = null,
        val reason: String? = null,
    ) : Request
    data class PutProgress(
        override val id: Long,
        val document: String,
        val progress: String,
        val percentage: Double,
        val device: String?,
        val deviceId: String?,
        /** The book's title and why the reader pushed, for the activity log only. */
        val title: String? = null,
        val reason: String? = null,
    ) : Request
}

sealed interface DecodeResult {
    data class Ok(val request: Request) : DecodeResult

    /** [id] is null when the message cannot be answered (no usable id). */
    data class Invalid(val id: Long?, val message: String) : DecodeResult
}

enum class Status(val wire: String) {
    OK("ok"),
    NOT_FOUND("not_found"),
    OFFLINE("offline"),
    AUTH_FAILED("auth_failed"),
    SERVER_ERROR("server_error"),
    NOT_ALLOWED("not_allowed"),
    BAD_REQUEST("bad_request"),
    UNSUPPORTED_VERSION("unsupported_version"),
}

enum class Access(val wire: String) { ALLOWED("allowed"), PENDING("pending"), DENIED("denied") }

data class HelloInfo(
    val access: Access,
    val serverConfigured: Boolean,
    val credentialsValid: Boolean?,
)

/** Progress as the kosync server stores it. */
data class Progress(
    val document: String,
    val progress: String,
    val percentage: Double,
    val device: String,
    val deviceId: String,
    val timestamp: Long?,
)

data class Response(
    val id: Long,
    val status: Status,
    val httpStatus: Int? = null,
    val message: String? = null,
    val protocol: Int? = null,
    val hello: HelloInfo? = null,
    val progress: Progress? = null,
    val timestamp: Long? = null,
)

object Messages {
    private const val MAX_ID = Int.MAX_VALUE.toLong()

    fun decodeRequest(bytes: ByteArray): DecodeResult {
        val obj = try {
            Json.parseToJsonElement(bytes.decodeToString()) as? JsonObject
        } catch (e: Exception) {
            null
        } ?: return DecodeResult.Invalid(null, "not a JSON object")

        val id = obj.long("id")?.takeIf { it in 0..MAX_ID }
            ?: return DecodeResult.Invalid(null, "missing or invalid 'id'")
        val op = obj.string("op") ?: return DecodeResult.Invalid(id, "missing or invalid 'op'")

        fun missing(field: String) = DecodeResult.Invalid(id, "missing or invalid '$field'")

        val request = when (op) {
            "hello" -> Request.Hello(
                id = id,
                protocol = obj.long("protocol")?.toInt() ?: return missing("protocol"),
                device = obj.string("device") ?: return missing("device"),
                deviceId = obj.string("device_id") ?: return missing("device_id"),
            )
            "auth_check" -> Request.AuthCheck(id)
            "get_progress" -> Request.GetProgress(
                id = id,
                document = obj.string("document") ?: return missing("document"),
                title = obj.string("title"),
                reason = obj.string("reason"),
            )
            "put_progress" -> Request.PutProgress(
                id = id,
                document = obj.string("document") ?: return missing("document"),
                progress = obj.string("progress") ?: return missing("progress"),
                percentage = obj.double("percentage") ?: return missing("percentage"),
                device = obj.string("device"),
                deviceId = obj.string("device_id"),
                title = obj.string("title"),
                reason = obj.string("reason"),
            )
            else -> return DecodeResult.Invalid(id, "unknown op '$op'")
        }
        return DecodeResult.Ok(request)
    }

    fun encodeResponse(r: Response): ByteArray = buildJsonObject {
        put("id", r.id)
        put("status", r.status.wire)
        r.httpStatus?.let { put("http_status", it) }
        r.message?.let { put("message", it) }
        r.protocol?.let { put("protocol", it) }
        r.hello?.let { h ->
            put("access", h.access.wire)
            put("server_configured", h.serverConfigured)
            put("credentials_valid", h.credentialsValid?.let(::JsonPrimitive) ?: JsonNull)
        }
        r.progress?.let { put("progress", it.toJson()) }
        r.timestamp?.let { put("timestamp", it) }
    }.toString().encodeToByteArray()

    fun Progress.toJson(): JsonObject = buildJsonObject {
        put("document", document)
        put("progress", progress)
        put("percentage", percentage)
        put("device", device)
        put("device_id", deviceId)
        timestamp?.let { put("timestamp", it) }
    }

    private fun JsonObject.prim(key: String): JsonPrimitive? = (this[key] as? JsonPrimitive)?.takeIf { it !is JsonNull }
    internal fun JsonObject.string(key: String): String? = prim(key)?.takeIf { it.isString }?.content
    internal fun JsonObject.long(key: String): Long? = prim(key)?.takeIf { !it.isString }?.longOrNull
    internal fun JsonObject.double(key: String): Double? = prim(key)?.takeIf { !it.isString }?.doubleOrNull
}
