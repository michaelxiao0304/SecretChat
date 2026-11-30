// SPDX-License-Identifier: AGPL-3.0-only
package chat.secretchat.android

import org.json.JSONObject
import java.util.UUID

internal enum class Delivery(val label: String) {
    PENDING("本机待提交"), ACCEPTED("服务端已接收"), RECEIVED("对方设备已收到"),
    EXPIRED("已过期，未获设备确认"), UNCONFIRMED("投递结果未确认"), UNREADABLE("无法解密")
}

internal enum class Recall(val label: String) {
    REQUESTED("已请求撤回"), PROCESSED("对方设备已处理"), REMOVED("对方撤回了一条消息")
}

// A received control is replay-protected by sender and envelope ID. A recall can precede its target.
internal data class HandledControl(val peer: String, val id: String, val recalledTarget: String? = null)

internal data class Message(val id: String, val peer: String, val outgoing: Boolean, val text: String?,
                            val status: Delivery, val reference: String? = null, val recall: Recall? = null)

internal data class Profile(val protocol: Protocol, val root: String? = null, val account: Account? = null,
                           val contacts: List<Contact> = emptyList(), val messages: List<Message> = emptyList(),
                           val outbox: List<Outgoing> = emptyList(), val acks: Set<String> = emptySet(), val cursor: Long = 0,
                           val controls: List<HandledControl> = emptyList()) {
    fun restriction(peer: Contact?): String? {
        val current = peer?.let { selected -> contacts.find { it.accountId == selected.accountId } } ?: return "联系人已变更，请刷新目录"
        if (current.deviceId != peer.deviceId || current.identityKey != peer.identityKey)
            return "联系人设备身份已变化，收发暂停"
        if (current.blocked) return "已拉黑，收发暂停"
        val pin = protocol.bindings[peer.accountId] ?: return null
        return if (pin.device != peer.deviceId || pin.identity != peer.identityKey) "联系人设备身份已变化，收发暂停" else null
    }

    fun consume(item: Envelope, now: Long): Profile {
        val staged = copy(acks = acks + item.reference)
        val peer = contacts.find { it.accountId == item.senderAccountId } ?: return staged
        if (item.expiresAtMs <= now || peer.deviceId != item.senderDeviceId || restriction(peer) != null) return staged
        if (messages.any { !it.outgoing && it.peer == peer.accountId && it.id == item.messageId }) return staged
        if (controls.any { it.peer == peer.accountId && it.id == item.messageId }) return staged
        val removed = controls.any { it.peer == peer.accountId && it.recalledTarget == item.messageId }
        val (next, content) = try {
            protocol.open(requireNotNull(account).accountId, peer, item.messageId, item.ciphertext)
        } catch (_: Exception) {
            return staged.copy(messages = messages + Message(item.messageId, peer.accountId, false, null,
                Delivery.UNREADABLE, recall = if (removed) Recall.REMOVED else null))
        }
        val opened = staged.copy(protocol = next)
        val stamp = HandledControl(peer.accountId, item.messageId)
        return when (content) {
            is Content.Text -> {
                opened.copy(messages = messages + Message(item.messageId, peer.accountId, false,
                    if (removed) null else content.value, Delivery.RECEIVED, recall = if (removed) Recall.REMOVED else null))
            }
            is Content.Recall -> opened.consumeRecall(peer, content.target, stamp, now)
            is Content.RecallAck -> opened.copy(controls = controls + stamp, messages = messages.map {
                if (it.peer == peer.accountId && it.id == content.target && it.outgoing && it.recall == Recall.REQUESTED)
                    it.copy(recall = Recall.PROCESSED) else it
            })
        }
    }

    private fun consumeRecall(peer: Contact, target: String, stamp: HandledControl, now: Long): Profile {
        val incoming = messages.find { !it.outgoing && it.peer == peer.accountId && it.id == target }
        if (incoming == null && messages.any { it.id == target })
            return copy(controls = controls + stamp)
        val removed = copy(controls = controls + stamp.copy(recalledTarget = target), messages = messages.map {
            if (it == incoming) it.copy(text = null, recall = Recall.REMOVED) else it
        })
        return removed.enqueue(peer, Content.RecallAck(target), now)
    }

    fun enqueue(peer: Contact, content: Content, now: Long, bundle: JSONObject? = null): Profile {
        val mid = UUID.randomUUID().toString()
        val (next, ciphertext) = protocol.seal(requireNotNull(account).accountId, peer, mid, content, bundle)
        val envelope = Outgoing(mid, peer.accountId, peer.deviceId, now + 6 * 86_400_000L, ciphertext)
        val history = if (content is Content.Text)
            messages + Message(mid, peer.accountId, true, content.value, Delivery.PENDING) else messages
        return copy(protocol = next, outbox = outbox + envelope, messages = history)
    }
}

// Owned by a single application-scoped worker. Publish a new snapshot only after storage succeeds.
internal class Device(initial: Profile, private val save: (Profile) -> Unit,
                      private val audit: (String) -> Unit = {},
                      private val clock: () -> Long = System::currentTimeMillis) {
    @Volatile var state = initial
        private set

    fun commit(next: Profile) {
        save(next)
        state = next
    }

    fun queue(peer: Contact, text: String, api: Mailbox) {
        validateText(text)
        state.restriction(peer)?.let { throw IllegalStateException(it) }
        val bundle = if (peer.accountId in state.protocol.bindings) null else api.bundle(peer.accountId)
        commit(state.enqueue(peer, Content.Text(text), clock(), bundle))
    }

    fun recall(peer: Contact, messageId: String) {
        val original = requireNotNull(state.messages.find { it.outgoing && it.peer == peer.accountId && it.id == messageId }) {
            "只能撤回自己发送的消息"
        }
        if (original.recall != null) return
        state.restriction(peer)?.let { throw IllegalStateException(it) }
        // A timed-out submission may already be in the remote mailbox. Drop local retries and always send the control.
        val requested = state.copy(
            outbox = state.outbox.filterNot { it.recipientAccountId == peer.accountId && it.messageId == messageId },
            messages = state.messages.map { if (it == original) it.copy(text = null, recall = Recall.REQUESTED) else it }
        )
        commit(requested.enqueue(peer, Content.Recall(messageId), clock()))
        audit("message.recall.queued")
    }

    fun sync(api: Mailbox) {
        val directory = api.contacts()
        if (state.contacts != directory) commit(state.copy(contacts = directory))
        receive(api)
        acknowledge(api)
        submit(api)
        reconcile(api)
        replenish(api)
    }

    private fun receive(api: Mailbox) {
        var next = state
        var boundary: Long? = null
        do {
            val page = api.page(next.cursor, boundary)
            page.validate(next.cursor, boundary)
            boundary = page.through
            for (envelope in page.envelopes) next = next.consume(envelope, clock())
            next = next.copy(cursor = page.nextAfter)
        } while (!page.done)
        if (next.cursor != state.cursor) {
            val newControls = next.controls.size - state.controls.size
            val confirmed = next.messages.count { it.recall == Recall.PROCESSED } - state.messages.count { it.recall == Recall.PROCESSED }
            commit(next)
            audit("mailbox.received controls=$newControls recallsConfirmed=$confirmed")
        }
    }

    private fun acknowledge(api: Mailbox) {
        for (ref in state.acks) {
            try { api.ack(ref) } catch (failure: HttpFailure) {
                if (failure.status !in listOf(404, 410)) throw failure
            }
            commit(state.copy(acks = state.acks - ref))
        }
    }

    private fun submit(api: Mailbox) {
        for (item in state.outbox) {
            val peer = state.contacts.find { it.accountId == item.recipientAccountId }
            if (state.restriction(peer) != null || peer?.deviceId != item.recipientDeviceId) continue
            val ref = try { api.submit(item) } catch (failure: HttpFailure) {
                if (failure.status == 409) continue
                if (failure.status != 400 || item.expiresAtMs > clock()) throw failure
                null
            }
            val status = if (ref == null) Delivery.UNCONFIRMED else Delivery.ACCEPTED
            val messages = state.messages.map {
                if (it.outgoing && it.peer == item.recipientAccountId && it.id == item.messageId)
                    it.copy(status = status, reference = ref) else it
            }
            commit(state.copy(outbox = state.outbox - item, messages = messages))
            audit("mailbox.submit outcome=" + status.name)
        }
    }

    private fun reconcile(api: Mailbox) {
        for (msg in state.messages.filter { it.outgoing && it.recall == null && it.status == Delivery.ACCEPTED }) {
            val status = try { api.outcome(requireNotNull(msg.reference)) } catch (failure: HttpFailure) {
                if (failure.status != 404) throw failure
                Delivery.UNCONFIRMED
            }
            if (status != msg.status) commit(state.copy(messages = state.messages.map {
                if (it == msg) it.copy(status = status) else it
            }))
        }
    }

    private fun replenish(api: Mailbox) {
        if (state.protocol.pool.pending.isEmpty()) {
            if (api.remaining() >= 4) return
            commit(state.copy(protocol = state.protocol.prepareBatch()))
        }
        api.upload(state.protocol.pool.pending)
        commit(state.copy(protocol = state.protocol.copy(pool = state.protocol.pool.copy(pending = emptyList()))))
    }
}
