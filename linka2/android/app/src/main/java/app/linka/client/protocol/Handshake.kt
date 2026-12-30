package app.linka.client.protocol

import java.security.KeyPair

/** Client side of the Linka handshake (PROTOCOL.md §4), mirroring the Swift host. */
class ClientHandshake(
    private val deviceId: ByteArray,
    private val deviceName: String,
    private val link: Int,
    private val keyPair: KeyPair = LinkaCrypto.newKeyPair(),
    private val clientNonce: ByteArray = LinkaCrypto.randomBytes(32),
    private val pairSecretForHost: (ByteArray) -> ByteArray? = { null },
    private val pairingToken: ByteArray? = null,
    private val makePairSecret: () -> ByteArray = { LinkaCrypto.randomBytes(32) },
) {
    sealed interface Event {
        data class Send(val frame: Frame) : Event
        data class NeedSas(val code: String) : Event
        data class Completed(
            val keys: LinkaCrypto.SessionKeys,
            val authMode: Int,
            val hostId: ByteArray,
            val hostName: String,
            val pairSecretToSend: ByteArray?,
        ) : Event
        data class Failed(val reason: Int) : Event
    }

    enum class State { IDLE, AWAITING_HELLO_H, AWAITING_USER, AWAITING_AUTH_H, DONE, FAILED }

    var state: State = State.IDLE
        private set
    var authMode: Int = Proto.AUTH_SAS
        private set
    var keys: LinkaCrypto.SessionKeys? = null
        private set
    var hostId: ByteArray = ByteArray(0)
        private set
    var hostName: String = ""
        private set

    private var helloCBody = ByteArray(0)
    private var transcript = ByteArray(0)

    val authRequired: Boolean get() = link == Proto.LINK_NETWORK

    private fun control(type: Int, body: ByteArray = ByteArray(0)) =
        Frame(Proto.CH_CONTROL, type, body)

    private fun fail(reason: Int): List<Event> {
        state = State.FAILED
        return listOf(Event.Send(control(Proto.T_AUTH_FAIL, byteArrayOf(reason.toByte()))), Event.Failed(reason))
    }

    fun start(): Frame {
        val hello = HelloC(
            deviceId = deviceId,
            deviceName = deviceName,
            link = link,
            authRequired = authRequired,
            clientPub = LinkaCrypto.publicBytes65(keyPair.public),
            clientCommit = LinkaCrypto.sha256(clientNonce),
            pairingMarker = pairingToken?.let { "QR2".toByteArray() },
        )
        helloCBody = hello.encode()
        state = State.AWAITING_HELLO_H
        return control(Proto.T_HELLO_C, helloCBody)
    }

    fun onHelloH(body: ByteArray): List<Event> {
        if (state != State.AWAITING_HELLO_H) return fail(1)
        val hello = try {
            HelloH.decode(body)
        } catch (e: Exception) {
            return fail(1)
        }
        if (hello.authMode == Proto.AUTH_NONE && authRequired) return fail(2)
        if (hello.authMode !in listOf(Proto.AUTH_PAIRED, Proto.AUTH_SAS)) return fail(2)
        if (pairingToken != null && hello.authMode != Proto.AUTH_PAIRED) return fail(2)
        val hostSecret = pairingToken ?: pairSecretForHost(hello.hostId)
        if (hello.authMode == Proto.AUTH_PAIRED && hostSecret == null) return fail(3)
        hostId = hello.hostId
        hostName = hello.hostName
        authMode = hello.authMode
        transcript = LinkaCrypto.transcriptOf(helloCBody, body, clientNonce)
        keys = try {
            val z = LinkaCrypto.sharedSecret(keyPair.private, hello.hostPub)
            val psk = if (authMode == Proto.AUTH_PAIRED) hostSecret else null
            LinkaCrypto.deriveKeys(z, psk, transcript)
        } catch (e: Exception) {
            return fail(1)
        }
        val reveal = Event.Send(control(Proto.T_REVEAL, clientNonce))
        return if (authMode == Proto.AUTH_SAS) {
            state = State.AWAITING_USER
            listOf(reveal, Event.NeedSas(LinkaCrypto.sasCode(transcript)))
        } else {
            state = State.AWAITING_AUTH_H
            listOf(reveal)
        }
    }

    fun userConfirmed(ok: Boolean): List<Event> {
        if (state != State.AWAITING_USER) return emptyList()
        if (!ok) return fail(5)
        state = State.AWAITING_AUTH_H
        return listOf(Event.Send(control(Proto.T_SAS_OK)))
    }

    fun onSasOk(): List<Event> = emptyList()

    fun onAuthH(body: ByteArray): List<Event> {
        val k = keys ?: return emptyList()
        if (state != State.AWAITING_AUTH_H) return emptyList()
        if (!LinkaCrypto.constantTimeEquals(k.macHost(transcript), body)) return fail(4)
        state = State.DONE
        val pairToSend = if (authMode == Proto.AUTH_SAS || pairingToken != null) makePairSecret() else null
        return listOf(
            Event.Send(control(Proto.T_AUTH_C, k.macClient(transcript))),
            Event.Completed(k, authMode, hostId, hostName, pairToSend),
        )
    }
}
