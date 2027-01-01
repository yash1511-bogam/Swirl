package app.bitrig.swirl.system

import android.content.Context
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.RelayAccess
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.RouteNetwork.Decision
import app.bitrig.swirl.system.RouteNetwork.Way
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.io.IOException
import java.net.Authenticator
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.PasswordAuthentication
import java.net.Proxy
import java.net.URI
import java.net.URL
import java.net.URLConnection

/** Nothing was loaded, because the route doesn't let this kind of traffic go now. The message says why, in the person's language. */
class RouteClosed(message: String) : IOException(message)

/**
 * The one place where Kotlin opens web connections: app updates, preview pictures, links looked at before adding, and what the
 * player loads. Each goes the way the route says for its kind of traffic: straight there, only on the route's network (names too),
 * through Swirl's relay on this device, or not at all. Addresses on this device go there as they are. What's open is closed as soon
 * as its way isn't the way anymore, like the engine's own connections.
 */
object RoutedHttp {
  /** How long a load waits for its way, as the relay does. */
  const val WAIT = 30_000L

  /** A connection made the way the route said, not connected yet, and what watches that way. Close it when it's done. */
  class Opened internal constructor(val connection: HttpURLConnection, internal val access: RelayAccess?, private val watch: Job?) : AutoCloseable {
    /** Runs what talks to the server, on this thread. Through the relay, Java asks for its password meanwhile ([RelayLogin]). */
    fun <T> signedIn(work: () -> T): T = RelayLogin.during(access, work)

    override fun close() {
      watch?.cancel()
      connection.disconnect()
    }
  }

  /**
   * Loads `url` the way the route says for `kind`, and disconnects afterwards. `use` connects and reads it as usual, on an IO thread,
   * without suspending; cancelling closes the connection at once. Throws [RouteClosed] when the kind can't go now.
   */
  suspend fun <T> load(context: Context, kind: TrafficKind, url: URL, waitMillis: Long = WAIT, use: (HttpURLConnection) -> T): T {
    var hasRetried = false
    while (true) {
      val opened = open(context, kind, url, waitMillis)
      try {
        return coroutineScope {
          val work = async(Dispatchers.IO) { opened.signedIn { use(opened.connection) } }
          try {
            work.await()
          } catch (e: CancellationException) {
            // A read that waits for the server wouldn't notice.
            opened.close()
            throw e
          }
        }
      } catch (e: ConnectException) {
        // The relay may have started anew on another port: the next way through it asks the engine again.
        if (hasRetried || opened.access == null) throw e
        hasRetried = true
        RouteNetwork.forgetRelay()
      } finally {
        opened.close()
      }
    }
  }

  /**
   * Waits until `kind` may go, at most `waitMillis`, and opens a connection to `url` the way it says, not connected yet. Throws
   * [RouteClosed] when the kind is off or its way doesn't come in time.
   */
  suspend fun open(context: Context, kind: TrafficKind, url: URL, waitMillis: Long = WAIT): Opened {
    if (url.protocol != "http" && url.protocol != "https") throw IOException("Not a web address: ${url.protocol}")
    if (isOnThisDevice(url.toString())) return Opened(url.openConnection(Proxy.NO_PROXY) as HttpURLConnection, null, null)
    val swirl = Swirl.get(context)
    repeat(3) {
      val way = RouteNetwork.ready(context, kind, waitMillis) ?: throw closed(context, kind)
      val decision = RouteNetwork.changes(kind).first()
      // It changed in between: once more, with the new way.
      if (!fits(way, decision)) return@repeat
      val connection = connect(way, url)
      // Closed at once when the way isn't the way anymore, such as when the VPN goes away. Off the main thread, because closing TLS writes.
      val watch = swirl.scope.launch(Dispatchers.IO) {
        RouteNetwork.changes(kind).first { it != decision }
        connection.disconnect()
      }
      return Opened(connection, (way as? Way.Proxied)?.access, watch)
    }
    throw closed(context, kind)
  }

  /** Null once `kind` may go, waiting for that at most `waitMillis`, and otherwise why it can't, in the person's words. */
  suspend fun whyNot(context: Context, kind: TrafficKind, waitMillis: Long = WAIT): String? =
    if (RouteNetwork.ready(context, kind, waitMillis) != null) null else closed(context, kind).message

  /**
   * Files, and addresses whose traffic never leaves this device, such as the engine's own servers for the player. Of the names only
   * `localhost` itself, as NetworkRoute's `RouteHost.isLoopback` says: names under `.localhost` are looked up with the network's name
   * server, which may answer with any address, so a stranger's `x.localhost` takes the route too.
   */
  fun isOnThisDevice(address: String): Boolean {
    if (address.startsWith("/")) return true
    val uri = runCatching { URI(address) }.getOrNull() ?: return false
    return when (uri.scheme?.lowercase()) {
      "file", "content", "android.resource" -> true
      "http", "https" -> uri.host?.trim('[', ']')?.lowercase()?.let { it == "localhost" || isLoopback(it) } == true
      else -> false
    }
  }

  /** 127.0.0.0/8 and ::1, written as numbers: only digits, without a sign. */
  internal fun isLoopback(host: String): Boolean {
    if (host == "::1" || host == "0:0:0:0:0:0:0:1") return true
    val parts = host.split('.')
    return parts.size == 4 && parts[0] == "127" && parts.all { part -> part.length in 1..3 && part.all { it in '0'..'9' } && part.toInt() <= 255 }
  }

  /** Whether a way is still the one the engine says, so that a connection made with it may stay. */
  internal fun fits(way: Way, decision: Decision): Boolean = when (way) {
    Way.Direct -> decision == Decision.Direct
    is Way.Bound -> decision is Decision.Bound && decision.handle == way.network.networkHandle
    is Way.Proxied -> decision == Decision.Proxied
    is Way.Waiting, is Way.Off -> false
  }

  private fun connect(way: Way, url: URL): HttpURLConnection {
    val connection: URLConnection = when (way) {
      Way.Direct -> url.openConnection()
      // Names are looked up on that network too, never on another one.
      is Way.Bound -> way.network.openConnection(url)
      // The relay looks the name up, the way the route says: Java doesn't for a proxy.
      is Way.Proxied -> url.openConnection(way.proxy)
      is Way.Waiting, is Way.Off -> throw IllegalStateException("$way")
    }
    return connection as HttpURLConnection
  }

  /** Why it can't go, in the person's words: what the engine said, or that it waits for the way the privacy settings choose. */
  private suspend fun closed(context: Context, kind: TrafficKind): RouteClosed {
    val words = Languages.wrap(context)
    val message = when (val way = RouteNetwork.way(context, kind)) {
      is Way.Waiting -> way.message
      is Way.Off -> way.message ?: words.getString(R.string.route_turned_off)
      else -> null
    }
    return RouteClosed(message ?: words.getString(R.string.route_waits))
  }

  /**
   * Java asks for a proxy's name and password when it answers 407, also for HTTPS, whose tunnel then carries them while nothing inside
   * it does. This answers only for the relay on this device, and only for the connection being made on this thread.
   */
  private object RelayLogin : Authenticator() {
    private val current = ThreadLocal<RelayAccess?>()

    @Volatile
    private var isInstalled = false

    fun <T> during(access: RelayAccess?, work: () -> T): T {
      if (access == null) return work()
      install()
      val before = current.get()
      current.set(access)
      try {
        return work()
      } finally {
        current.set(before)
      }
    }

    private fun install() {
      if (isInstalled) return
      synchronized(this) {
        if (isInstalled) return
        Authenticator.setDefault(this)
        isInstalled = true
      }
    }

    override fun getPasswordAuthentication(): PasswordAuthentication? {
      val access = current.get() ?: return null
      val isRelay = requestingHost == "127.0.0.1" || requestingHost == "localhost" || requestingSite?.isLoopbackAddress == true
      if (requestorType != Authenticator.RequestorType.PROXY || requestingPort != access.port || !isRelay) return null
      return PasswordAuthentication(access.username, access.password.toCharArray())
    }
  }
}
