package app.bitrig.swirl.engine.remote

import android.net.ssl.SSLSockets
import android.os.Build
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.RouteNetwork
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.SecureRandom
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLSocket

/** An encrypted connection to a server, and what TLS proved about it. Tests use one in memory. */
interface RemoteLink {
  /** The SHA-256 of this device's SubjectPublicKeyInfo. */
  val ownKey: ByteArray
  /** The SHA-256 of the server's, which TLS checked. */
  val serverKey: ByteArray
  /** 32 bytes from the TLS exporter, the same on both ends of this connection and different on every other; null where Android has no exporter. */
  val binding: ByteArray?
  /** This phone's address on the connection, as the server sees it when nothing is in between: for a peer that's this phone ("Send To"). */
  val localHost: String? get() = null
  /** Waits for bytes, at most `timeout` milliseconds (0 for as long as it takes). -1 when the server ended the connection. */
  fun read(into: ByteArray, timeout: Long = 0): Int
  fun write(bytes: ByteArray)
  fun close()
}

/** Opens links. The real one makes TLS connections, and tests hand out links in memory. */
fun interface RemoteConnector {
  /** @param pin The SHA-256 of the server's key, or null while pairing by code. */
  fun open(address: ServerAddress, pin: ByteArray?, needsBinding: Boolean): RemoteLink
}

/**
 * TLS 1.3 to a Swirl server (Docs/REMOTE.md, "Android"): this device's certificate from the Keystore, only the server key from pairing,
 * the protocol name `swirl-remote`, and a new context for every connection, so that nothing is ever resumed and a recorded connection
 * can't be played again.
 */
class TlsLink private constructor(private val socket: SSLSocket, override val ownKey: ByteArray, override val serverKey: ByteArray, override val binding: ByteArray?) :
  RemoteLink {
  private val input: InputStream = socket.inputStream
  private val output: OutputStream = socket.outputStream
  private val writing = Any()
  @Volatile private var hasRead = false

  /** Not the relay's, which is on this phone, nor one that only works with the name of its network. */
  override val localHost: String?
    get() = socket.localAddress?.takeUnless { it.isLoopbackAddress || it.isAnyLocalAddress || it.isLinkLocalAddress }?.hostAddress

  override fun read(into: ByteArray, timeout: Long): Int {
    socket.soTimeout = timeout.coerceIn(0, Int.MAX_VALUE.toLong()).toInt()
    return try {
      input.read(into).also { if (it > 0) hasRead = true }
    } catch (e: SocketTimeoutException) {
      throw RemoteException(RemoteProblem.timedOut)
    } catch (e: SSLException) {
      // In TLS 1.3 the server checks this device's certificate after the handshake has ended here, and says no on the first read.
      throw RemoteException(if (hasRead) RemoteProblem.closed else RemoteProblem.refusedByServer, e.message)
    }
  }

  override fun write(bytes: ByteArray) = synchronized(writing) {
    output.write(bytes)
    output.flush()
  }

  override fun close() {
    attempt { socket.close() }
  }

  companion object : RemoteConnector {
    private const val CONNECT_TIME = 8_000
    private const val HANDSHAKE_TIME = 10_000

    /**
     * Which way remote control's connections go now, as RemoteControl asks the route for them: straight there, only on one
     * network, through Swirl's relay, or not at all. Blocks. Without it, as in tests, they go straight there.
     */
    @Volatile internal var route: (() -> RouteNetwork.Way)? = null

    /** Blocks, so only on a thread that may wait. */
    override fun open(address: ServerAddress, pin: ByteArray?, needsBinding: Boolean): RemoteLink {
      // Pairing proofs are tied to the connection by the exporter, which Android has from version 12 on.
      if (needsBinding && Build.VERSION.SDK_INT < 31) throw RemoteException(RemoteProblem.needsNewerAndroid)
      val way = route?.invoke() ?: RouteNetwork.Way.Direct
      val trust = PinnedTrust(pin)
      val context = SSLContext.getInstance("TLSv1.3")
      context.init(arrayOf(DeviceKey.keyManager()), arrayOf(trust), SecureRandom())
      val plain = try {
        connect(way, address)
      } catch (e: IOException) {
        throw RemoteException(RemoteProblem.unreachable, e.message)
      }
      val socket = try {
        context.socketFactory.createSocket(plain, address.host, address.port, true) as SSLSocket
      } catch (e: IOException) {
        plain.close()
        throw RemoteException(RemoteProblem.unreachable, e.message)
      }
      try {
        socket.sslParameters = socket.sslParameters.apply {
          protocols = arrayOf("TLSv1.3")
          applicationProtocols = arrayOf(RemoteProtocol.APPLICATION_PROTOCOL)
          // The name doesn't count, only the key.
          endpointIdentificationAlgorithm = null
        }
        if (SSLSockets.isSupportedSocket(socket)) SSLSockets.setUseSessionTickets(socket, false)
        socket.startHandshake()
        // Anything else that listens on the port and agreed to something else isn't Swirl.
        if (socket.applicationProtocol != RemoteProtocol.APPLICATION_PROTOCOL || socket.session.protocol != "TLSv1.3") throw RemoteException(RemoteProblem.invalidMessage)
        val serverKey = trust.serverKey ?: throw RemoteException(RemoteProblem.wrongServer)
        val binding = if (needsBinding) exporter(socket) else null
        if (needsBinding && binding?.size != 32) throw RemoteException(RemoteProblem.pairingRefused)
        return TlsLink(socket, DeviceKey.fingerprint(), serverKey, binding)
      } catch (e: RemoteException) {
        socket.close()
        throw e
      } catch (e: SSLHandshakeException) {
        socket.close()
        throw RemoteException(if (trust.refused) RemoteProblem.wrongServer else RemoteProblem.refusedByServer, e.message)
      } catch (e: IOException) {
        socket.close()
        throw RemoteException(if (trust.refused) RemoteProblem.wrongServer else RemoteProblem.unreachable, e.message)
      }
    }

    private fun exporter(socket: SSLSocket): ByteArray? =
      // In TLS 1.3, no context and an empty one are the same (RFC 8446, section 7.5).
      if (Build.VERSION.SDK_INT >= 31) SSLSockets.exportKeyingMaterial(socket, RemoteProtocol.EXPORTER_LABEL, null, 32) else null

    /** A TCP connection to the server, the way the route says. Blocks. */
    private fun connect(way: RouteNetwork.Way, address: ServerAddress): Socket {
      val socket = when (way) {
        is RouteNetwork.Way.Waiting -> throw RemoteException(RemoteProblem.unreachable, way.message)
        is RouteNetwork.Way.Off -> throw RemoteException(RemoteProblem.unreachable, way.message)
        is RouteNetwork.Way.Bound -> way.network.socketFactory.createSocket()
        RouteNetwork.Way.Direct, is RouteNetwork.Way.Proxied -> Socket()
      }
      try {
        when (way) {
          // Names are looked up on that network too, never on another one.
          is RouteNetwork.Way.Bound -> socket.connect(InetSocketAddress(way.network.getByName(address.host), address.port), CONNECT_TIME)
          is RouteNetwork.Way.Proxied -> {
            socket.connect(InetSocketAddress("127.0.0.1", way.access.port), CONNECT_TIME)
            tunnel(socket, way, address)
          }
          else -> socket.connect(InetSocketAddress(address.host, address.port), CONNECT_TIME)
        }
        socket.tcpNoDelay = true
        socket.soTimeout = HANDSHAKE_TIME
        return socket
      } catch (e: Exception) {
        socket.close()
        throw e
      }
    }

    /** HTTP's CONNECT through Swirl's relay on this device, which goes the way the route says and looks the name up there. */
    private fun tunnel(socket: Socket, way: RouteNetwork.Way.Proxied, address: ServerAddress) {
      socket.soTimeout = HANDSHAKE_TIME
      val authority = address.toString()
      val output = socket.getOutputStream()
      output.write("CONNECT $authority HTTP/1.1\r\nHost: $authority\r\nProxy-Authorization: ${way.authorization}\r\n\r\n".encodeToByteArray())
      output.flush()
      // The relay's answer up to its empty line, a byte at a time, so that nothing of the server's TLS is taken with it.
      val input = socket.getInputStream()
      val head = StringBuilder()
      while (!head.endsWith("\r\n\r\n")) {
        val byte = input.read()
        if (byte < 0 || head.length >= 8_192) throw IOException("The relay didn't answer.")
        head.append(byte.toChar())
      }
      if (head.toString().substringBefore("\r\n").split(' ').getOrNull(1) != "200") throw IOException("The relay didn't connect.")
    }
  }
}
