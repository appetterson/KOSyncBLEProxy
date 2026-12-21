package net.kosyncbleproxy.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import net.kosyncbleproxy.core.Messages.double
import net.kosyncbleproxy.core.Messages.long
import net.kosyncbleproxy.core.Messages.string
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.security.MessageDigest

/** A kosync account: the username and the MD5 hex of the password, as kosync expects. */
data class Credentials(val username: String, val key: String) {
    override fun toString() = "Credentials(username=$username, key=***)"

    companion object {
        fun keyFor(password: String): String =
            MessageDigest.getInstance("MD5").digest(password.toByteArray()).joinToString("") { "%02x".format(it) }
    }
}

data class ProgressUpdate(
    val document: String,
    val progress: String,
    val percentage: Double,
    val device: String,
    val deviceId: String,
)

sealed interface KosyncResult<out T> {
    data class Success<T>(val value: T, val httpStatus: Int) : KosyncResult<T>
    data class Failure(val status: Status, val httpStatus: Int?, val message: String) : KosyncResult<Nothing>
}

/** The kosync calls the proxy makes. */
interface KosyncApi {
    suspend fun auth(): KosyncResult<Unit>

    /** Success(null) when the server has no progress for [document]. */
    suspend fun getProgress(document: String): KosyncResult<Progress?>

    /** Success(server timestamp, or null if the server sent none). */
    suspend fun putProgress(update: ProgressUpdate): KosyncResult<Long?>
}

class KosyncClient(
    private val http: OkHttpClient,
    private val baseUrl: HttpUrl,
    private val credentials: Credentials?,
) : KosyncApi {

    override suspend fun auth(): KosyncResult<Unit> = authed(get("users/auth")) { }

    override suspend fun getProgress(document: String): KosyncResult<Progress?> =
        authed(request("syncs/progress", document).get()) { obj ->
            obj.string("document")?.let {
                Progress(
                    document = it,
                    progress = obj.string("progress") ?: "",
                    percentage = obj.double("percentage") ?: 0.0,
                    device = obj.string("device") ?: "",
                    deviceId = obj.string("device_id") ?: "",
                    timestamp = obj.long("timestamp"),
                )
            }
        }

    override suspend fun putProgress(update: ProgressUpdate): KosyncResult<Long?> {
        val json = buildJsonObject {
            put("document", update.document)
            put("progress", update.progress)
            put("percentage", update.percentage)
            put("device", update.device)
            put("device_id", update.deviceId)
        }
        return authed(request("syncs/progress").put(json.toBody())) { it.long("timestamp") }
    }

    suspend fun healthcheck(): KosyncResult<Unit> = execute(get("healthcheck")) { }

    /** Creates an account; [password] is the plain password, hashed here. */
    suspend fun register(username: String, password: String): KosyncResult<Unit> {
        val json = buildJsonObject {
            put("username", username)
            put("password", Credentials.keyFor(password))
        }
        return execute(request("users/create").post(json.toBody())) { }
    }

    private fun request(path: String, lastSegment: String? = null): Request.Builder {
        val url = baseUrl.newBuilder().addPathSegments(path)
            .apply { lastSegment?.let(::addPathSegment) }
            .build()
        return Request.Builder().url(url).header("Accept", ACCEPT)
    }

    private fun get(path: String) = request(path).get()

    private suspend fun <T> authed(builder: Request.Builder, parse: (JsonObject) -> T): KosyncResult<T> {
        val c = credentials ?: return KosyncResult.Failure(Status.AUTH_FAILED, null, "no kosync account configured")
        builder.header("x-auth-user", c.username).header("x-auth-key", c.key)
        return execute(builder, parse)
    }

    private suspend fun <T> execute(builder: Request.Builder, parse: (JsonObject) -> T): KosyncResult<T> =
        withContext(Dispatchers.IO) {
            try {
                http.newCall(builder.build()).execute().use { resp ->
                    val body = resp.body?.string().orEmpty()
                    val code = resp.code
                    when {
                        // Every kosync success is a JSON object. Anything else (often a
                        // web app's HTML page) means the URL is not the kosync API.
                        resp.isSuccessful -> {
                            val obj = try { parseObject(body) } catch (e: Exception) { null }
                            if (obj == null) {
                                KosyncResult.Failure(Status.SERVER_ERROR, code, "not a kosync server (response is not JSON)")
                            } else {
                                try {
                                    KosyncResult.Success(parse(obj), code)
                                } catch (e: Exception) {
                                    KosyncResult.Failure(Status.SERVER_ERROR, code, "unreadable response")
                                }
                            }
                        }
                        else -> KosyncResult.Failure(statusFor(code), code, serverMessage(body) ?: "HTTP $code")
                    }
                }
            } catch (e: IOException) {
                KosyncResult.Failure(Status.OFFLINE, null, e.message ?: e.javaClass.simpleName)
            }
        }

    private fun statusFor(code: Int) = when (code) {
        401, 403 -> Status.AUTH_FAILED
        in 400..499 -> Status.BAD_REQUEST
        else -> Status.SERVER_ERROR
    }

    private fun serverMessage(body: String): String? =
        try { parseObject(body).string("message") } catch (e: Exception) { null }

    private fun parseObject(body: String): JsonObject =
        Json.parseToJsonElement(body) as? JsonObject ?: throw IllegalStateException("not an object")

    private fun JsonObject.toBody(): RequestBody = toString().toRequestBody(JSON)

    private companion object {
        const val ACCEPT = "application/vnd.koreader.v1+json"
        val JSON = "application/json".toMediaType()
    }
}
