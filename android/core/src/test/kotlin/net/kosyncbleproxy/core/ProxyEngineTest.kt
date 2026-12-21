package net.kosyncbleproxy.core

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ProxyEngineTest {
    private val server = FakeKosync()
    private var configured = true
    private val queue = MemoryQueue()
    private val baselines = MemoryBaselines()
    private val registry = FakeRegistry()
    private val log = MemoryLog()
    private val engine = ProxyEngine(
        kosync = { if (configured) server else null },
        queue = queue,
        baselines = baselines,
        registry = registry,
        log = log,
        clock = { 1000L },
    )
    private val kindle = ReaderSession("AA:BB")
    private var nextId = 1L

    private suspend fun send(r: (Long) -> Request, s: ReaderSession = kindle) = engine.handle(s, r(nextId++))
    private suspend fun hello(s: ReaderSession = kindle, protocol: Int = 1) =
        send({ Request.Hello(it, protocol, "Kindle PW4", "K1") }, s)
    private suspend fun allowedHello() { registry.access[kindle.address] = Access.ALLOWED; hello() }
    private suspend fun get(doc: String = "doc") = send({ Request.GetProgress(it, doc) })
    private suspend fun put(pos: String, doc: String = "doc", device: String? = null, deviceId: String? = null) =
        send({ Request.PutProgress(it, doc, pos, 0.5, device, deviceId) })

    // --- hello and access ---

    @Test
    fun `operations before hello are bad requests`() = runTest {
        assertEquals(Status.BAD_REQUEST, get().status)
    }

    @Test
    fun `unknown reader is pending and cannot sync`() = runTest {
        val h = hello()
        assertEquals(Status.OK, h.status)
        assertEquals(1, h.protocol)
        assertEquals(HelloInfo(Access.PENDING, serverConfigured = true, credentialsValid = null), h.hello)
        assertEquals(Status.NOT_ALLOWED, get().status)
        assertEquals(Status.NOT_ALLOWED, put("p").status)
        assertTrue(server.calls.isEmpty())
    }

    @Test
    fun `revoked reader loses access mid-session`() = runTest {
        allowedHello()
        assertEquals(Status.NOT_FOUND, get().status)
        registry.access[kindle.address] = Access.DENIED
        assertEquals(Status.NOT_ALLOWED, get().status)
    }

    @Test
    fun `protocol negotiation`() = runTest {
        val old = hello(protocol = 0)
        assertEquals(Status.UNSUPPORTED_VERSION, old.status)
        assertEquals(1, old.protocol)
        assertNull(old.hello)
        assertTrue(registry.hellos.isEmpty())

        val newer = hello(protocol = 7)
        assertEquals(Status.OK, newer.status)
        assertEquals(1, newer.protocol)
    }

    @Test
    fun `hello reports unconfigured server and auth state`() = runTest {
        configured = false
        assertEquals(false, hello().hello!!.serverConfigured)
        configured = true
        registry.access[kindle.address] = Access.ALLOWED
        assertEquals(Status.OK, send({ Request.AuthCheck(it) }).status)
        assertEquals(true, hello().hello!!.credentialsValid)
        server.authOk = false
        assertEquals(Status.AUTH_FAILED, send({ Request.AuthCheck(it) }).status)
        assertEquals(false, hello().hello!!.credentialsValid)
        engine.onConfigChanged()
        assertNull(hello().hello!!.credentialsValid)
    }

    // --- online proxying ---

    @Test
    fun `get returns server progress or not_found`() = runTest {
        allowedHello()
        assertEquals(Status.NOT_FOUND, get().status)
        server.externalWrite("doc", "/p[9]")
        val r = get()
        assertEquals(Status.OK, r.status)
        assertEquals("/p[9]", r.progress!!.progress)
        assertEquals(200, r.httpStatus)
    }

    @Test
    fun `put suffixes device name, keeps device id, defaults from hello`() = runTest {
        allowedHello()
        val r = put("/p[1]")
        assertEquals(Status.OK, r.status)
        assertNotNull(r.timestamp)
        assertEquals("Kindle PW4 (via BLE proxy)", server.progress["doc"]!!.device)
        assertEquals("K1", server.progress["doc"]!!.deviceId)

        put("/p[2]", device = "Custom (via BLE proxy)", deviceId = "X")
        assertEquals("Custom (via BLE proxy)", server.progress["doc"]!!.device)
        assertEquals("X", server.progress["doc"]!!.deviceId)
    }

    @Test
    fun `unconfigured server is auth_failed`() = runTest {
        allowedHello()
        configured = false
        assertEquals(Status.AUTH_FAILED, put("p").status)
        assertEquals(Status.AUTH_FAILED, get().status)
        assertTrue(queue.entries.isEmpty())
    }

    // --- offline queue ---

    @Test
    fun `offline put is queued and reported ok, offline get fails`() = runTest {
        allowedHello()
        server.online = false
        val r = put("/p[3]")
        assertEquals(Status.OK, r.status)
        assertNull(r.timestamp)
        assertEquals("/p[3]", queue.entries["doc"]!!.update.progress)
        assertEquals(Status.OFFLINE, get().status)
    }

    @Test
    fun `gateway errors are queued, other server errors are not`() = runTest {
        allowedHello()
        server.failWith = 503
        assertEquals(Status.OK, put("a", doc = "d1").status)
        server.failWith = 500
        assertEquals(Status.SERVER_ERROR, put("b", doc = "d2").status)
        assertEquals(setOf("d1"), queue.entries.keys)
    }

    @Test
    fun `latest queued write per document wins`() = runTest {
        allowedHello()
        server.online = false
        put("/p[1]")
        put("/p[2]")
        assertEquals(1, queue.entries.size)
        assertEquals("/p[2]", queue.entries["doc"]!!.update.progress)
    }

    @Test
    fun `flush sends queued writes when back online`() = runTest {
        allowedHello()
        server.online = false
        put("/p[1]", doc = "a")
        put("/p[2]", doc = "b")
        server.online = true
        val outcomes = engine.flushAll()
        assertEquals(listOf(FlushOutcome.Sent("a"), FlushOutcome.Sent("b")), outcomes)
        assertTrue(queue.entries.isEmpty())
        assertEquals("/p[2]", server.progress["b"]!!.progress)
        assertEquals("Kindle PW4 (via BLE proxy)", server.progress["b"]!!.device)
    }

    @Test
    fun `flush while still offline keeps the entry`() = runTest {
        allowedHello()
        server.online = false
        put("/p[1]")
        assertEquals(listOf(FlushOutcome.Failed("doc", Status.OFFLINE)), engine.flushAll())
        assertEquals(1, queue.entries.size)
    }

    @Test
    fun `flush drops a queued write when another device synced since`() = runTest {
        allowedHello()
        server.externalWrite("doc", "/p[5]")
        get() // baseline = /p[5]
        server.online = false
        put("/p[6]")
        server.online = true
        server.externalWrite("doc", "/p[50]")
        assertEquals(listOf(FlushOutcome.Dropped("doc")), engine.flushAll())
        assertEquals("/p[50]", server.progress["doc"]!!.progress)
        assertTrue(queue.entries.isEmpty())
        assertTrue(log.entries.any { it.op == "flush" && it.outcome == "dropped" })
    }

    @Test
    fun `flush drops when server had no progress at baseline but has some now`() = runTest {
        allowedHello()
        get() // baseline = none
        server.online = false
        put("/p[1]")
        server.online = true
        server.externalWrite("doc", "/p[2]")
        assertEquals(listOf(FlushOutcome.Dropped("doc")), engine.flushAll())
    }

    @Test
    fun `flush sends when server is unchanged since baseline`() = runTest {
        allowedHello()
        put("/p[1]") // baseline = our own write
        server.online = false
        put("/p[2]")
        server.online = true
        assertEquals(listOf(FlushOutcome.Sent("doc")), engine.flushAll())
        assertEquals("/p[2]", server.progress["doc"]!!.progress)
    }

    @Test
    fun `flush sends when there is no baseline`() = runTest {
        allowedHello()
        server.externalWrite("doc", "/p[7]")
        server.online = false
        put("/p[8]")
        server.online = true
        assertEquals(listOf(FlushOutcome.Sent("doc")), engine.flushAll())
    }

    @Test
    fun `get flushes that document's queued write first`() = runTest {
        allowedHello()
        server.online = false
        put("/p[4]")
        server.online = true
        val r = get()
        assertEquals("/p[4]", r.progress!!.progress)
        assertTrue(queue.entries.isEmpty())
        assertEquals(listOf("get doc", "put doc /p[4]", "get doc"), server.calls.takeLast(3))
    }

    @Test
    fun `successful direct put supersedes a queued write`() = runTest {
        allowedHello()
        server.online = false
        put("/p[1]")
        server.online = true
        put("/p[2]")
        assertTrue(queue.entries.isEmpty())
        assertEquals(emptyList(), engine.flushAll())
        assertEquals("/p[2]", server.progress["doc"]!!.progress)
    }

    // --- bytes in, bytes out ---

    @Test
    fun `raw handling answers bad requests and drops unanswerable ones`() = runTest {
        assertNull(engine.handle(kindle, "garbage".toByteArray()))
        val out = engine.handle(kindle, """{"id":5,"op":"nope"}""".toByteArray())!!
        val o = Json.parseToJsonElement(out.decodeToString()).jsonObject
        assertEquals("5", o["id"]!!.jsonPrimitive.content)
        assertEquals("bad_request", o["status"]!!.jsonPrimitive.content)
    }

    @Test
    fun `operations are logged with reader name`() = runTest {
        allowedHello()
        put("/p[1]")
        val e = log.entries.last()
        assertEquals("Kindle PW4", e.reader)
        assertEquals("put_progress", e.op)
        assertEquals("doc", e.document)
        assertEquals("ok", e.outcome)
        assertEquals(0.5, e.percentage)
    }

    @Test
    fun `successful hellos are not logged, failed ones are`() = runTest {
        allowedHello()
        assertTrue(log.entries.isEmpty())
        hello(protocol = 0)
        assertEquals(listOf("hello" to "unsupported_version"), log.entries.map { it.op to it.outcome })
    }

    @Test
    fun `log carries the book title and percentage`() = runTest {
        allowedHello()
        send({ Request.PutProgress(it, "doc", "/p[1]", 0.42, null, null, title = "The Hobbit", reason = "sleep") })
        server.externalWrite("doc", "/p[9]")
        send({ Request.GetProgress(it, "doc", title = "The Hobbit", reason = "wake") })
        val (put, got) = log.entries
        assertEquals(Triple("The Hobbit", 0.42, "sleep"), Triple(put.title, put.percentage, put.reason))
        assertEquals("The Hobbit" to "wake", got.title to got.reason)
        assertEquals(0.9, got.percentage)
    }
}
