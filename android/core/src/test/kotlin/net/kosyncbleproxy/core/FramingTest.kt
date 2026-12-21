package net.kosyncbleproxy.core

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

class FramingTest {
    private fun bytes(n: Int) = ByteArray(n) { (it % 251).toByte() }

    @Test
    fun `small message is one chunk with header and LAST flag`() {
        val chunks = Framing.split(msgId = 0x1234, message = "hi".toByteArray(), mtu = 23)
        assertEquals(1, chunks.size)
        assertContentEquals(byteArrayOf(0x12, 0x34, 0, 1, 'h'.code.toByte(), 'i'.code.toByte()), chunks[0])
    }

    @Test
    fun `chunks never exceed mtu minus 3 and only the last has LAST flag`() {
        val chunks = Framing.split(msgId = 7, message = bytes(100), mtu = 23)
        assertEquals(7, chunks.size) // 16 payload bytes per chunk
        chunks.forEachIndexed { i, c ->
            assertTrue(c.size <= 20)
            assertEquals(i, c[2].toInt() and 0xFF)
            assertEquals(if (i == chunks.lastIndex) 1 else 0, c[3].toInt())
        }
    }

    @Test
    fun `empty message is a single LAST chunk`() {
        val chunks = Framing.split(1, ByteArray(0), 23)
        assertEquals(1, chunks.size)
        assertEquals(4, chunks[0].size)
    }

    @Test
    fun `rejects oversized messages and tiny mtu`() {
        assertFailsWith<IllegalArgumentException> { Framing.split(1, bytes(4097), 517) }
        assertFailsWith<IllegalArgumentException> { Framing.split(1, bytes(10), 22) }
    }

    @Test
    fun `round trip through reassembler`() {
        val r = Reassembler(clock = { 0L })
        val msg = bytes(1000)
        val out = Framing.split(42, msg, 23).map { r.accept(it) }
        assertTrue(out.dropLast(1).all { it == null })
        assertContentEquals(msg, out.last())
    }

    @Test
    fun `interleaved messages reassemble independently`() {
        val r = Reassembler(clock = { 0L })
        val a = Framing.split(1, bytes(40), 23)
        val b = Framing.split(2, "second".toByteArray(), 23)
        assertNull(r.accept(a[0]))
        assertContentEquals("second".toByteArray(), r.accept(b[0]))
        assertNull(r.accept(a[1]))
        assertContentEquals(bytes(40), r.accept(a[2]))
    }

    @Test
    fun `out of order chunk discards the message`() {
        val r = Reassembler(clock = { 0L })
        val c = Framing.split(5, bytes(40), 23)
        assertNull(r.accept(c[0]))
        assertNull(r.accept(c[2]))
        assertNull(r.accept(c[1]))
        // A fresh send with the same id works again.
        c.dropLast(1).forEach { r.accept(it) }
        assertContentEquals(bytes(40), r.accept(c.last()))
    }

    @Test
    fun `continuation without a first chunk is ignored`() {
        val r = Reassembler(clock = { 0L })
        val c = Framing.split(5, bytes(40), 23)
        assertNull(r.accept(c[1]))
        assertNull(r.accept(c[2]))
    }

    @Test
    fun `partial message expires after timeout`() {
        var now = 0L
        val r = Reassembler(clock = { now })
        val c = Framing.split(9, bytes(40), 23)
        r.accept(c[0])
        r.accept(c[1])
        now = 10_001
        assertNull(r.accept(c[2]))
    }

    @Test
    fun `message exceeding the size limit is discarded`() {
        val r = Reassembler(clock = { 0L })
        // Hand-build 256 chunks of 20 bytes = 5120 bytes > 4096.
        var result: ByteArray? = null
        for (seq in 0 until 256) {
            val chunk = byteArrayOf(0, 3, seq.toByte(), if (seq == 255) 1 else 0) + bytes(20)
            result = r.accept(chunk) ?: result
        }
        assertNull(result)
    }

    @Test
    fun `runt chunk shorter than header is ignored`() {
        val r = Reassembler(clock = { 0L })
        assertNull(r.accept(byteArrayOf(0, 1, 0)))
    }
}
