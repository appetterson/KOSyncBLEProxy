package net.kosyncbleproxy.core

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class KosyncClientTest {
    private lateinit var server: MockWebServer
    private val creds = Credentials("alice", Credentials.keyFor("secret"))

    @BeforeTest fun start() { server = MockWebServer().also { it.start() } }
    @AfterTest fun stop() { server.shutdown() }

    private fun client(path: String = "/", c: Credentials? = creds) =
        KosyncClient(OkHttpClient(), server.url(path), c)

    @Test
    fun `key is md5 hex of password`() {
        assertEquals("5ebe2294ecd0e0f08eab7690d2a6ee69", Credentials.keyFor("secret"))
    }

    @Test
    fun `auth sends headers and succeeds`() = runTest {
        server.enqueue(MockResponse().setBody("""{"authorized":"OK"}"""))
        assertEquals(KosyncResult.Success(Unit, 200), client().auth())
        val req = server.takeRequest()
        assertEquals("/users/auth", req.path)
        assertEquals("alice", req.getHeader("x-auth-user"))
        assertEquals("5ebe2294ecd0e0f08eab7690d2a6ee69", req.getHeader("x-auth-key"))
        assertEquals("application/vnd.koreader.v1+json", req.getHeader("Accept"))
    }

    @Test
    fun `base url path prefix is kept`() = runTest {
        server.enqueue(MockResponse().setBody("{}"))
        client("/api/koreader/").getProgress("abc")
        assertEquals("/api/koreader/syncs/progress/abc", server.takeRequest().path)
        server.enqueue(MockResponse().setBody("{}"))
        client("/api/koreader").getProgress("abc")
        assertEquals("/api/koreader/syncs/progress/abc", server.takeRequest().path)
    }

    @Test
    fun `get progress parses server fields`() = runTest {
        server.enqueue(
            MockResponse().setBody(
                """{"document":"abc","progress":"/p[3]","percentage":0.42,"device":"Boox","device_id":"D1","timestamp":1700000000}""",
            ),
        )
        val r = client().getProgress("abc")
        assertEquals(KosyncResult.Success(Progress("abc", "/p[3]", 0.42, "Boox", "D1", 1700000000), 200), r)
    }

    @Test
    fun `empty progress is null`() = runTest {
        server.enqueue(MockResponse().setBody("{}"))
        assertEquals(KosyncResult.Success(null, 200), client().getProgress("abc"))
    }

    @Test
    fun `put progress sends body and returns timestamp`() = runTest {
        server.enqueue(MockResponse().setBody("""{"document":"abc","timestamp":1700000001}"""))
        val r = client().putProgress(ProgressUpdate("abc", "/p[4]", 0.5, "Kindle (via BLE proxy)", "K1"))
        assertEquals(KosyncResult.Success(1700000001L, 200), r)
        val req = server.takeRequest()
        assertEquals("PUT", req.method)
        assertEquals("/syncs/progress", req.path)
        val body = Json.parseToJsonElement(req.body.readUtf8()).jsonObject
        assertEquals("K1", body["device_id"]!!.jsonPrimitive.content)
        assertEquals("Kindle (via BLE proxy)", body["device"]!!.jsonPrimitive.content)
        assertEquals("0.5", body["percentage"]!!.jsonPrimitive.content)
    }

    @Test
    fun `error mapping`() = runTest {
        server.enqueue(MockResponse().setResponseCode(401).setBody("""{"message":"Unauthorized"}"""))
        assertEquals(KosyncResult.Failure(Status.AUTH_FAILED, 401, "Unauthorized"), client().auth())

        server.enqueue(MockResponse().setResponseCode(403))
        assertEquals(Status.AUTH_FAILED, (client().auth() as KosyncResult.Failure).status)

        server.enqueue(MockResponse().setResponseCode(400).setBody("""{"message":"Invalid request"}"""))
        assertEquals(KosyncResult.Failure(Status.BAD_REQUEST, 400, "Invalid request"), client().getProgress("x"))

        server.enqueue(MockResponse().setResponseCode(502))
        assertEquals(Status.SERVER_ERROR, (client().getProgress("x") as KosyncResult.Failure).status)

        server.enqueue(MockResponse().setBody("not json"))
        assertEquals(Status.SERVER_ERROR, (client().getProgress("x") as KosyncResult.Failure).status)

        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AT_START))
        val offline = client().getProgress("x") as KosyncResult.Failure
        assertEquals(Status.OFFLINE, offline.status)
        assertNull(offline.httpStatus)
    }

    @Test
    fun `missing credentials fail without a request`() = runTest {
        val r = client(c = null).auth() as KosyncResult.Failure
        assertEquals(Status.AUTH_FAILED, r.status)
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `register posts username and key without auth headers`() = runTest {
        server.enqueue(MockResponse().setResponseCode(201).setBody("""{"username":"bob"}"""))
        assertEquals(KosyncResult.Success(Unit, 201), client(c = null).register("bob", "pw"))
        val req = server.takeRequest()
        assertEquals("/users/create", req.path)
        assertEquals("POST", req.method)
        val body = Json.parseToJsonElement(req.body.readUtf8()).jsonObject
        assertEquals(Credentials.keyFor("pw"), body["password"]!!.jsonPrimitive.content)
        assertNull(req.getHeader("x-auth-user"))
    }

    @Test
    fun `register of existing user is a bad request with server message`() = runTest {
        server.enqueue(MockResponse().setResponseCode(402).setBody("""{"code":2002,"message":"Username is already registered."}"""))
        assertEquals(
            KosyncResult.Failure(Status.BAD_REQUEST, 402, "Username is already registered."),
            client(c = null).register("bob", "pw"),
        )
    }

    @Test
    fun `non-json success is not a kosync server`() = runTest {
        val html = MockResponse().setHeader("Content-Type", "text/html").setBody("<!doctype html><html></html>")
        server.enqueue(html)
        val auth = client().auth() as KosyncResult.Failure
        assertEquals(Status.SERVER_ERROR, auth.status)
        assertEquals("not a kosync server (response is not JSON)", auth.message)
        server.enqueue(html)
        assertEquals(Status.SERVER_ERROR, (client().healthcheck() as KosyncResult.Failure).status)
        server.enqueue(html)
        assertEquals(Status.SERVER_ERROR, (client().putProgress(ProgressUpdate("a", "p", 0.1, "d", "i")) as KosyncResult.Failure).status)
    }

    @Test
    fun `healthcheck`() = runTest {
        server.enqueue(MockResponse().setBody("""{"state":"OK"}"""))
        assertEquals(KosyncResult.Success(Unit, 200), client(c = null).healthcheck())
        assertEquals("/healthcheck", server.takeRequest().path)
    }
}
