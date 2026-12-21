package net.kosyncbleproxy.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs

class MessagesTest {
    private fun decode(s: String) = Messages.decodeRequest(s.toByteArray())
    private fun encode(r: Response): JsonObject =
        Json.parseToJsonElement(Messages.encodeResponse(r).decodeToString()).jsonObject

    @Test
    fun `decodes hello`() {
        val r = decode("""{"id":1,"op":"hello","protocol":1,"device":"Kindle PW4","device_id":"ABC","extra":true}""")
        assertEquals(DecodeResult.Ok(Request.Hello(1, 1, "Kindle PW4", "ABC")), r)
    }

    @Test
    fun `decodes auth_check and get_progress`() {
        assertEquals(DecodeResult.Ok(Request.AuthCheck(2)), decode("""{"id":2,"op":"auth_check"}"""))
        assertEquals(
            DecodeResult.Ok(Request.GetProgress(3, "doc")),
            decode("""{"id":3,"op":"get_progress","document":"doc"}"""),
        )
    }

    @Test
    fun `decodes put_progress with and without device fields`() {
        assertEquals(
            DecodeResult.Ok(Request.PutProgress(4, "doc", "/p[1]", 0.5, "K", "ID")),
            decode("""{"id":4,"op":"put_progress","document":"doc","progress":"/p[1]","percentage":0.5,"device":"K","device_id":"ID"}"""),
        )
        assertEquals(
            DecodeResult.Ok(Request.PutProgress(5, "doc", "12", 1.0, null, null)),
            decode("""{"id":5,"op":"put_progress","document":"doc","progress":"12","percentage":1}"""),
        )
        assertEquals(
            DecodeResult.Ok(Request.PutProgress(6, "doc", "12", 1.0, null, null, title = "Book")),
            decode("""{"id":6,"op":"put_progress","document":"doc","progress":"12","percentage":1,"title":"Book"}"""),
        )
        assertEquals(
            DecodeResult.Ok(Request.GetProgress(7, "doc", title = "Book", reason = "wake")),
            decode("""{"id":7,"op":"get_progress","document":"doc","title":"Book","reason":"wake"}"""),
        )
    }

    @Test
    fun `missing field or unknown op is invalid with id`() {
        assertEquals(DecodeResult.Invalid(3, "missing or invalid 'document'"), decode("""{"id":3,"op":"get_progress"}"""))
        assertEquals(DecodeResult.Invalid(6, "unknown op 'frobnicate'"), decode("""{"id":6,"op":"frobnicate"}"""))
        assertEquals(
            DecodeResult.Invalid(7, "missing or invalid 'percentage'"),
            decode("""{"id":7,"op":"put_progress","document":"d","progress":"p","percentage":"half"}"""),
        )
    }

    @Test
    fun `unparseable or id-less message is invalid without id`() {
        assertIs<DecodeResult.Invalid>(decode("not json")).also { assertEquals(null, it.id) }
        assertIs<DecodeResult.Invalid>(decode("""{"op":"auth_check"}""")).also { assertEquals(null, it.id) }
        assertIs<DecodeResult.Invalid>(decode("""{"id":-1,"op":"auth_check"}""")).also { assertEquals(null, it.id) }
        assertIs<DecodeResult.Invalid>(decode("""[1,2]""")).also { assertEquals(null, it.id) }
    }

    @Test
    fun `encodes minimal response without optional fields`() {
        val o = encode(Response(9, Status.OFFLINE))
        assertEquals(setOf("id", "status"), o.keys)
        assertEquals("offline", o["status"]!!.jsonPrimitive.content)
    }

    @Test
    fun `encodes hello response with null credentials_valid`() {
        val o = encode(
            Response(1, Status.OK, protocol = 1, hello = HelloInfo(Access.PENDING, serverConfigured = false, credentialsValid = null)),
        )
        assertEquals("pending", o["access"]!!.jsonPrimitive.content)
        assertEquals(JsonNull, o["credentials_valid"])
        assertEquals("false", o["server_configured"]!!.jsonPrimitive.content)
        assertEquals("1", o["protocol"]!!.jsonPrimitive.content)
    }

    @Test
    fun `encodes progress and timestamp`() {
        val p = Progress("doc", "/p", 0.25, "K (via BLE proxy)", "ID", 1765900000)
        val o = encode(Response(3, Status.OK, httpStatus = 200, progress = p, timestamp = 5))
        val po = o["progress"]!!.jsonObject
        assertEquals("ID", po["device_id"]!!.jsonPrimitive.content)
        assertEquals("0.25", po["percentage"]!!.jsonPrimitive.content)
        assertEquals("200", o["http_status"]!!.jsonPrimitive.content)
        assertEquals("5", o["timestamp"]!!.jsonPrimitive.content)
        assertFalse("message" in o)
    }
}
