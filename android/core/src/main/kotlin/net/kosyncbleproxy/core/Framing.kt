package net.kosyncbleproxy.core

import java.io.ByteArrayOutputStream

/** Chunk framing from protocol.md §2. */
object Framing {
    const val HEADER_SIZE = 4
    const val MAX_MESSAGE_BYTES = 4096
    const val MAX_CHUNKS = 256
    const val MIN_MTU = 23
    const val FLAG_LAST = 0x01

    /** Largest payload per chunk for a negotiated ATT MTU. */
    fun payloadSize(mtu: Int): Int = mtu - 3 - HEADER_SIZE

    fun split(msgId: Int, message: ByteArray, mtu: Int): List<ByteArray> {
        require(mtu >= MIN_MTU) { "ATT MTU $mtu below minimum $MIN_MTU" }
        require(message.size <= MAX_MESSAGE_BYTES) { "message of ${message.size} bytes exceeds $MAX_MESSAGE_BYTES" }
        val per = payloadSize(mtu)
        val count = maxOf(1, (message.size + per - 1) / per)
        require(count <= MAX_CHUNKS) { "message needs $count chunks" }
        return List(count) { seq ->
            val from = seq * per
            val to = minOf(message.size, from + per)
            val chunk = ByteArray(HEADER_SIZE + (to - from))
            chunk[0] = (msgId shr 8).toByte()
            chunk[1] = msgId.toByte()
            chunk[2] = seq.toByte()
            chunk[3] = if (seq == count - 1) FLAG_LAST.toByte() else 0
            message.copyInto(chunk, HEADER_SIZE, from, to)
            chunk
        }
    }
}

/**
 * Reassembles chunks of one direction of one connection into messages.
 * Malformed, out-of-order, oversized and expired messages are dropped silently.
 * Not thread-safe; feed it from one thread per connection.
 */
class Reassembler(
    private val clock: () -> Long = System::currentTimeMillis,
    private val timeoutMs: Long = 10_000,
) {
    private class Partial(val startedAt: Long) {
        var nextSeq = 0
        val data = ByteArrayOutputStream()
    }

    private val partials = HashMap<Int, Partial>()

    /** Returns the complete message when [chunk] is its last chunk, else null. */
    fun accept(chunk: ByteArray): ByteArray? {
        val now = clock()
        partials.entries.removeIf { now - it.value.startedAt > timeoutMs }
        if (chunk.size < Framing.HEADER_SIZE) return null

        val msgId = ((chunk[0].toInt() and 0xFF) shl 8) or (chunk[1].toInt() and 0xFF)
        val seq = chunk[2].toInt() and 0xFF
        val last = (chunk[3].toInt() and Framing.FLAG_LAST) != 0

        val partial = if (seq == 0) {
            Partial(now).also { partials[msgId] = it }
        } else {
            partials[msgId] ?: return null
        }
        if (seq != partial.nextSeq) {
            partials.remove(msgId)
            return null
        }
        partial.nextSeq++
        partial.data.write(chunk, Framing.HEADER_SIZE, chunk.size - Framing.HEADER_SIZE)
        if (partial.data.size() > Framing.MAX_MESSAGE_BYTES) {
            partials.remove(msgId)
            return null
        }
        if (!last) return null
        partials.remove(msgId)
        return partial.data.toByteArray()
    }
}
