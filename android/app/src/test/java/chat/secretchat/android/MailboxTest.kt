// SPDX-License-Identifier: AGPL-3.0-only
package chat.secretchat.android

import org.junit.Assert.*
import org.junit.Test
import java.io.IOException

private class FakeMailbox(val keys: Protocol) : Mailbox {
    val peer = keys.contact()
    var directory = listOf(peer)
    val ref = uuid()
    val submitted = mutableListOf<Outgoing>()
    val uploads = mutableListOf<List<OneTime>>()
    val acknowledged = mutableListOf<String>()
    var pull: (Long, Long?) -> Page = { after, _ -> Page(emptyList(), after, after, true) }
    var submitError: Exception? = null
    var ackError: Exception? = null
    var uploadError: Exception? = null
    var receipt = Delivery.ACCEPTED
    var stock = 12
    var claims = 0
    override fun contacts() = directory
    override fun bundle(peer: String) = keys.bundleFor(this.peer).also { claims++ }
    override fun remaining() = stock
    override fun upload(keys: List<OneTime>) { uploads.add(keys); uploadError?.let { throw it } }
    override fun page(after: Long, through: Long?) = pull(after, through)
    override fun ack(reference: String) { acknowledged.add(reference); ackError?.let { throw it } }
    override fun submit(item: Outgoing): String { submitted.add(item); submitError?.let { throw it }; return ref }
    override fun outcome(reference: String) = receipt
}

class MailboxTest {
    private val api = FakeMailbox(Protocol.generate())
    private val local = Protocol.generate()
    private val me = local.contact()
    private val initial = Profile(local, "https://example.test", Account(me.accountId, me.deviceId, "token"), listOf(api.peer))
    private var disk = initial
    private fun restart() = Device(disk, { disk = it }) { 1_000 }

    @Test fun interruptedSubmissionResendsExactEnvelopeAndRequiresDeviceReceipt() {
        val device = restart()
        device.queue(api.peer, "first", api)
        api.submitError = IOException("lost response")
        assertThrows(IOException::class.java) { device.sync(api) }
        assertEquals(Delivery.PENDING, disk.messages.single().status)
        api.submitError = null
        restart().sync(api)
        assertEquals(api.submitted.first(), api.submitted.last())
        assertEquals(Delivery.ACCEPTED, disk.messages.single().status)
        api.receipt = Delivery.RECEIVED
        restart().sync(api)
        assertEquals(Delivery.RECEIVED, disk.messages.single().status)
        assertTrue(disk.outbox.isEmpty())
    }

    @Test fun changedKeyDeviceBlockAndRemovalSuspendPendingAndNewSubmissions() {
        for (newDirectory in listOf(listOf(api.peer.copy(deviceId = uuid())), listOf(api.peer.copy(identityKey = me.identityKey)),
                emptyList(), listOf(api.peer.copy(blocked = true)))) {
            disk = initial
            val device = restart()
            device.queue(api.peer, "pending", api)
            api.directory = newDirectory
            device.sync(api)
            val claimsBefore = api.claims
            assertThrows(IllegalStateException::class.java) { device.queue(api.peer, "again", api) }
            assertEquals(claimsBefore, api.claims)
            assertEquals(1, disk.outbox.size)
            assertTrue(api.submitted.isEmpty())
        }
    }

    private fun incoming(): Envelope {
        val mid = uuid()
        val (_, packet) = api.keys.seal(api.peer.accountId, me, mid, Content.Text("original"), local.bundleFor(me))
        return Envelope(1, uuid(), mid, api.peer.accountId, api.peer.deviceId, 2_000, packet)
    }

    @Test fun crossPageFailurePublishesNothingAndLostAckSurvivesRestart() {
        val message = incoming()
        var breakPage = true
        api.pull = { after, boundary ->
            when (after) {
                0L -> Page(listOf(message), 2, 1, false)
                1L -> {
                    assertEquals(2L, boundary)
                    if (breakPage) throw IOException("second page unavailable")
                    Page(listOf(message.copy(sequence = 2, reference = uuid())), 2, 2, true)
                }
                else -> Page(emptyList(), after, after, true)
            }
        }
        assertThrows(IOException::class.java) { restart().sync(api) }
        assertEquals(initial, disk)
        assertTrue(api.acknowledged.isEmpty())
        breakPage = false
        api.ackError = IOException("ack lost")
        assertThrows(IOException::class.java) { restart().sync(api) }
        assertEquals("original", disk.messages.single().text)
        assertEquals(2, disk.acks.size)
        assertEquals(2L, disk.cursor)
        api.ackError = null
        restart().sync(api)
        assertEquals(1, disk.messages.size)
        assertTrue(disk.acks.isEmpty())
    }

    @Test fun storageFailureCannotPublishRatchetOrAck() {
        val device = Device(initial, { throw IOException("disk full") }) { 1_000 }
        val item = incoming()
        api.pull = { _, _ -> Page(listOf(item), 1, 1, true) }
        assertThrows(IOException::class.java) { device.sync(api) }
        assertTrue(api.acknowledged.isEmpty())
        assertEquals(initial, device.state)
        assertThrows(IOException::class.java) { device.queue(api.peer, "outgoing", api) }
        assertTrue(api.submitted.isEmpty())
        assertEquals(initial.protocol.bindings, device.state.protocol.bindings)
    }

    @Test fun ignoredAndUnreadableMessagesAcknowledgeWithoutLeakingText() {
        val item = incoming()
        for (rejected in listOf(item.copy(expiresAtMs = 1_000), item.copy(senderAccountId = uuid()), item.copy(senderDeviceId = uuid()))) {
            val next = initial.consume(rejected, 1_000)
            assertEquals(setOf(item.reference), next.acks)
            assertTrue(next.messages.isEmpty())
        }
        val blocked = initial.copy(contacts = listOf(api.peer.copy(blocked = true))).consume(item, 1_000)
        assertTrue(blocked.messages.isEmpty())
        val unreadable = initial.consume(item.copy(ciphertext = "AAAA"), 1_000)
        assertEquals(Delivery.UNREADABLE, unreadable.messages.single().status)
        assertNull(unreadable.messages.single().text)
        assertEquals(unreadable, unreadable.consume(item, 1_000))
        assertEquals(local, unreadable.protocol)
    }

    @Test fun oneTimeUploadRetriesDurableBatchAndAllocatesNewIds() {
        api.stock = 0
        api.uploadError = IOException()
        assertThrows(IOException::class.java) { restart().sync(api) }
        assertEquals(16, disk.protocol.pool.records.size)
        api.uploadError = null
        restart().sync(api)
        assertEquals(api.uploads[0], api.uploads[1])
        assertTrue(disk.protocol.pool.pending.isEmpty())
        restart().sync(api)
        assertTrue(api.uploads.first().map { it.id }.intersect(api.uploads.last().map { it.id }.toSet()).isEmpty())
    }

    @Test fun serverEvidenceDeterminesExpiredAndUnconfirmedOutcomes() {
        val device = restart()
        device.queue(api.peer, "expires", api)
        api.receipt = Delivery.EXPIRED
        device.sync(api)
        assertEquals(Delivery.EXPIRED, disk.messages.single().status)
        device.queue(api.peer, "lost receipt", api)
        val later = Device(disk, { disk = it }) { Long.MAX_VALUE }
        api.submitError = HttpFailure(400, null)
        later.sync(api)
        assertEquals(Delivery.UNCONFIRMED, disk.messages.last().status)
    }

    @Test fun paginationRejectsMovingBoundaryStalledCursorAndSkippedEnvelope() {
        assertThrows(IllegalArgumentException::class.java) { Page(emptyList(), 6, 6, true).validate(2, 5) }
        assertThrows(IllegalArgumentException::class.java) { Page(emptyList(), 6, 2, false).validate(2, 6) }
        assertThrows(IllegalArgumentException::class.java) { Page(listOf(incoming()), 5, 4, false).validate(0, null) }
    }

    @Test fun recallBeforeOriginalNeverPublishesTextAndOnlyEncryptedAckCompletesRequest() {
        val sender = restart()
        sender.queue(api.peer, "要撤回的文字", api)
        val target = disk.messages.single().id
        val original = disk.outbox.single()
        sender.recall(api.peer, target)
        sender.recall(api.peer, target)
        val recall = disk.outbox.single()
        assertNotEquals(original.messageId, recall.messageId)
        api.receipt = Delivery.RECEIVED
        sender.sync(api)
        assertNull(disk.messages.single().text)
        assertEquals(Recall.REQUESTED, disk.messages.single().recall)
        val remote = Profile(api.keys, account = Account(api.peer.accountId, api.peer.deviceId, "bob"), contacts = listOf(me))
        fun deliver(out: Outgoing, from: Contact) = Envelope(1, uuid(), out.messageId, from.accountId, from.deviceId, 2000, out.ciphertext)
        val instruction = deliver(recall, me)
        val tombstone = remote.consume(instruction, 1000)
        assertTrue(tombstone.messages.isEmpty())
        val handled = tombstone.consume(instruction.copy(reference = uuid()), 1000)
            .consume(deliver(original, me), 1000)
        assertEquals(1, handled.outbox.size)
        assertNull(handled.messages.single().text)
        assertEquals(Recall.REMOVED, handled.messages.single().recall)
        val ack = deliver(handled.outbox.single(), api.peer)
        val finished = disk.consume(ack, 1000)
        assertEquals(Recall.PROCESSED, finished.messages.single().recall)
        assertEquals(finished, finished.consume(ack, 1000))
        val continued = Device(finished, {}) { 1000 }
        continued.queue(api.peer, "撤回后继续聊天", api)
        val last = handled.consume(deliver(continued.state.outbox.single(), me), 1000)
        assertEquals(listOf(null, "撤回后继续聊天"), last.messages.map { it.text })
    }

    @Test fun recallAfterOriginalAcrossPagesCommitsErasureAndReplyTogether() {
        val remote = Device(Profile(api.keys, account = Account(api.peer.accountId, api.peer.deviceId, "bob"), contacts = listOf(me)), {}) { 1000 }
        val first = uuid()
        val (next, packet) = api.keys.seal(api.peer.accountId, me, first, Content.Text("远端文字"), local.bundleFor(me))
        remote.commit(remote.state.copy(protocol = next, messages = listOf(Message(first, me.accountId, true, "远端文字", Delivery.ACCEPTED))))
        remote.recall(me, first)
        val control = remote.state.outbox.single()
        val original = Envelope(1, uuid(), first, api.peer.accountId, api.peer.deviceId, 2000, packet)
        val recall = original.copy(sequence = 2, reference = uuid(), messageId = control.messageId, ciphertext = control.ciphertext)
        api.pull = { after, _ -> when (after) {
            0L -> Page(listOf(original), 2, 1, false)
            1L -> Page(listOf(recall), 2, 2, true)
            else -> Page(emptyList(), after, after, true)
        } }
        val snapshots = mutableListOf<Profile>()
        val receiver = Device(initial, snapshots::add) { 1000 }
        receiver.sync(api)
        assertFalse(snapshots.any { snap -> snap.messages.any { it.text != null } })
        assertEquals(Recall.REMOVED, receiver.state.messages.single().recall)
        assertEquals(1, api.submitted.size)
        assertThrows(IllegalArgumentException::class.java) { receiver.recall(api.peer, first) }
    }

    @Test fun recallAndReplyOnlyModifyTheMatchingPeerAndDirection() {
        val peer = api.peer
        val target = uuid()
        fun deliver(content: Content, messages: List<Message>): Profile {
            val mid = uuid()
            val (_, sealed) = api.keys.seal(peer.accountId, me, mid, content, local.bundleFor(me))
            val frame = Envelope(1, uuid(), mid, peer.accountId, peer.deviceId, 2000, sealed)
            return initial.copy(messages = messages).consume(frame, 1000)
        }
        val ours = Message(target, peer.accountId, true, "自己发的消息", Delivery.ACCEPTED)
        val theirs = ours.copy(outgoing = false)
        val other = ours.copy(peer = uuid(), recall = Recall.REQUESTED, text = null)
        val rejected = deliver(Content.Recall(target), listOf(ours))
        assertEquals(listOf(ours), rejected.messages)
        assertTrue(rejected.outbox.isEmpty())
        val pending = ours.copy(recall = Recall.REQUESTED, text = null)
        val gotAck = deliver(Content.RecallAck(target), listOf(theirs, ours, other, pending))
        assertEquals(listOf(theirs, ours, other, pending.copy(recall = Recall.PROCESSED)), gotAck.messages)
        assertTrue(gotAck.outbox.isEmpty())
        val unrelated = theirs.copy(peer = uuid())
        val wrongConversation = deliver(Content.Recall(target), listOf(unrelated))
        assertEquals(listOf(unrelated), wrongConversation.messages)
        assertTrue(wrongConversation.outbox.isEmpty())
        val removed = deliver(Content.Recall(target), listOf(theirs, unrelated))
        assertEquals(listOf(theirs.copy(text = null, recall = Recall.REMOVED), unrelated), removed.messages)
    }

    @Test fun nicknameChangesRefreshTitlesWithoutSuspendingPinnedSession() {
        val sender = restart()
        sender.queue(api.peer, "之前", api)
        val renamed = api.peer.copy(nickname = "小河")
        api.directory = listOf(renamed)
        sender.sync(api)
        assertEquals("小河", disk.contacts.single().displayName)
        sender.queue(api.peer, "之后", api)
        assertEquals(1, api.claims)
        assertFalse(api.peer.displayName.contains(api.peer.accountId.take(8)))
    }
}
