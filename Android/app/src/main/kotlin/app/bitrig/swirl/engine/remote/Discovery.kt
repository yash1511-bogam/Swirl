package app.bitrig.swirl.engine.remote

import android.content.Context
import android.net.Network
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import androidx.annotation.RequiresApi
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.RouteNetwork
import app.bitrig.swirl.system.trace
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Inet4Address
import java.net.InetAddress
import java.util.concurrent.Executors
import kotlin.coroutines.resume

/**
 * Swirl servers in the home network, which announce themselves as `_swirl._tcp` with a TXT record of `v` (the versions they speak) and
 * `id` (the first 16 hexadecimal digits of their key's SHA-256). Anyone can announce anything, so `id` only hints at which paired server
 * it may be: the connection checks the whole key. It only looks while a page that shows them is open, or a server has to be found.
 *
 * Looking sends multicast DNS, so it goes remote control's way, as the connections do: on every network while that's direct, only
 * on the route's network while it's bound (Android 13 and later can keep a search to one), and not at all through the proxy, while it
 * waits or while it's off. It asks before it looks, and again whenever the way changes.
 */
class ServerFinder(context: Context) {
  /** @property id The beginning of its key's fingerprint, as it says itself. */
  data class Found(val name: String, val address: ServerAddress, val id: String?, val speaksOurs: Boolean)

  /** What the finder does, for the page that shows it: looking, or why remote control's way doesn't let it. */
  sealed interface Search {
    /** Nobody wants it to look, or it's asking the route first. */
    data object Idle : Search

    /** On every network, or only on the one remote control's way names. */
    data object Looking : Search

    /** Remote control only goes through one network, and Android 12 and earlier can't keep a search to one. */
    data object NeedsAndroid13 : Search

    /** Remote control goes through the proxy, which can't carry multicast DNS, and looking would go around it. */
    data object ThroughProxy : Search

    /** Its way isn't there now, such as the VPN. The engine's reason, in the person's language, when it gave one. */
    data class Waiting(val message: String?) : Search

    /** Remote control is turned off in the privacy settings. */
    data object Off : Search

    /** Whether remote control's way keeps it from looking now. */
    val isHeldBack: Boolean get() = this != Idle && this != Looking
  }

  /** One search, on every network or only on [network], and the resolving of what it found, which ends with it. */
  private class Browse(val network: Network?, val jobs: CoroutineScope) {
    /** Null until the system took it. */
    var listener: NsdManager.DiscoveryListener? = null
    /** Services that are being resolved. */
    var pending = 0
  }

  private val context = context.applicationContext
  private val manager: NsdManager? = this.context.getSystemService(NsdManager::class.java)
  private val shown = MutableStateFlow(emptyList<Found>())
  val found: StateFlow<List<Found>> = shown
  private val doing = MutableStateFlow<Search>(Search.Idle)
  val search: StateFlow<Search> = doing
  /** What follows remote control's way while someone wants servers found. */
  private var work: CoroutineScope? = null
  /** The search that runs. What an earlier one still reports doesn't count. */
  private var browse: Browse? = null
  private val resolving = Mutex()
  private var users = 0

  @Synchronized
  fun start() {
    users++
    if (work != null || manager == null) return
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO).also { work = it }
    scope.launch {
      // Before it looks, and whenever the way changes. What an engine that stopped said may be old, so that counts as a change too.
      combine(RouteNetwork.changes(TrafficKind.RemoteControl), Swirl.get(context).isRunning) { _, _ -> }
        .collectLatest { follow(manager, scope, RouteNetwork.way(context, TrafficKind.RemoteControl)) }
    }
  }

  @Synchronized
  fun stop() {
    users = (users - 1).coerceAtLeast(0)
    if (users > 0) return
    end()
    work?.cancel()
    work = null
    doing.value = Search.Idle
  }

  /** Where the server of this name is, if it can be found within a few seconds. Nothing at once while remote control's way doesn't let it look. */
  suspend fun address(name: String): ServerAddress? {
    if (manager == null) return null
    shown.value.firstOrNull { it.name == name }?.let { return it.address }
    start()
    try {
      return withTimeoutOrNull(6_000) {
        val (list, _) = combine(shown, doing) { servers, now -> servers to now }.first { (servers, now) -> now.isHeldBack || servers.any { it.name == name } }
        list.firstOrNull { it.name == name }?.address
      }
    } finally {
      stop()
    }
  }

  /** Looks the way remote control may go now, or stops looking and says why. */
  @Synchronized
  private fun follow(manager: NsdManager, scope: CoroutineScope, way: RouteNetwork.Way) {
    // Stopped meanwhile: nobody wants it anymore.
    if (work !== scope) return
    val why = whyNot(way, Build.VERSION.SDK_INT)
    val network = (way as? RouteNetwork.Way.Bound)?.network
    // Already looking where it may: what it found stays.
    if (why == null && browse?.let { it.listener != null && it.network == network } == true) return
    end()
    if (why != null) {
      doing.value = why
      return
    }
    look(manager, scope, network)
  }

  /** Begins a search on every network, or only on `network`. With the lock held. */
  private fun look(manager: NsdManager, scope: CoroutineScope, network: Network?) {
    val mine = Browse(network, CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job])))
    val discovery = object : NsdManager.DiscoveryListener {
      override fun onServiceFound(info: NsdServiceInfo) {
        // What another network announced would lead around the route.
        if (!isOn(info, network) || !mayResolve(mine)) return
        mine.jobs.launch {
          try {
            resolve(manager, info, network)?.let { keep(mine, it) }
          } finally {
            resolvedOne(mine)
          }
        }
      }

      override fun onServiceLost(info: NsdServiceInfo) = lost(mine, Text.clean(info.serviceName.orEmpty(), 63))

      override fun onDiscoveryStarted(serviceType: String) = Unit
      override fun onDiscoveryStopped(serviceType: String) = Unit
      override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
        trace { "Finding servers failed: $errorCode" }
      }
      override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
    }
    browse = mine
    doing.value = Search.Looking
    // On one network, its answers come on the main thread, in the order they arrive.
    runCatching {
      if (network == null) manager.discoverServices(RemoteProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discovery)
      else if (Build.VERSION.SDK_INT >= 33) manager.discoverServices(RemoteProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, network, context.mainExecutor, discovery)
      else throw IllegalStateException("Android ${Build.VERSION.SDK_INT} can't keep a search to one network")
    }.onSuccess { mine.listener = discovery }.onFailure { trace { "Finding servers failed: ${it::class.simpleName}" } }
  }

  /** Stops the search that runs and what it was resolving, and forgets what it found. With the lock held. */
  private fun end() {
    browse?.let { ending ->
      ending.listener?.let { attempt { manager?.stopServiceDiscovery(it) } }
      ending.jobs.cancel()
    }
    browse = null
    shown.value = emptyList()
  }

  /** Whether what a search found may be resolved: only while it's the one that runs, and no more at a time than are shown at most. */
  @Synchronized
  private fun mayResolve(from: Browse): Boolean {
    if (browse !== from || shown.value.size + from.pending >= LIMIT) return false
    from.pending++
    return true
  }

  @Synchronized
  private fun resolvedOne(from: Browse) {
    from.pending--
  }

  @Synchronized
  private fun keep(from: Browse, found: Found) {
    if (browse === from) shown.update { list -> (list.filter { it.name != found.name } + found).take(LIMIT) }
  }

  @Synchronized
  private fun lost(from: Browse, name: String) {
    if (browse === from) shown.update { list -> list.filter { it.name != name } }
  }

  /** Whether a service was announced on the network a search is kept to. On every network, each one counts. */
  private fun isOn(info: NsdServiceInfo, network: Network?) = network == null || (Build.VERSION.SDK_INT >= 33 && info.network == network)

  private suspend fun resolve(manager: NsdManager, info: NsdServiceInfo, network: Network?): Found? = resolving.withLock {
    // Before Android 14 only one service can be resolved at a time. One found on a single network is resolved there, which it names.
    val resolved = withTimeoutOrNull(5_000) { if (Build.VERSION.SDK_INT >= 34) resolveNow(manager, info) else resolveBefore34(manager, info) } ?: return@withLock null
    if (!isOn(resolved, network)) return@withLock null
    val host = hosts(resolved).sortedBy { if (it is Inet4Address) 0 else 1 }.firstOrNull() ?: return@withLock null
    val port = resolved.port.takeIf { it in 1..65_535 } ?: return@withLock null
    val attributes = runCatching { resolved.attributes }.getOrNull().orEmpty()
    val id = attributes["id"]?.decodeToString()?.takeIf { text -> text.length == 16 && text.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' } }?.lowercase()
    val versions = attributes["v"]?.decodeToString().orEmpty().split(',').mapNotNull { it.trim().toIntOrNull() }
    val address = ServerAddress(host.hostAddress?.substringBefore('%') ?: return@withLock null, port)
    Found(Text.clean(resolved.serviceName.orEmpty(), 63), address, id, versions.isEmpty() || versions.any { it in RemoteProtocol.versions })
  }

  private fun hosts(info: NsdServiceInfo): List<InetAddress> =
    if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(@Suppress("DEPRECATION") info.host)

  @RequiresApi(34)
  private suspend fun resolveNow(manager: NsdManager, info: NsdServiceInfo): NsdServiceInfo? = suspendCancellableCoroutine { continuation ->
    val executor = Executors.newSingleThreadExecutor()
    val callback = object : NsdManager.ServiceInfoCallback {
      private fun answer(value: NsdServiceInfo?) {
        if (continuation.isActive) continuation.resume(value)
        attempt { manager.unregisterServiceInfoCallback(this) }
      }

      override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
        if (continuation.isActive) continuation.resume(null)
        executor.shutdown()
      }

      override fun onServiceUpdated(serviceInfo: NsdServiceInfo) {
        if (serviceInfo.hostAddresses.isNotEmpty()) answer(serviceInfo)
      }

      override fun onServiceLost() = answer(null)
      override fun onServiceInfoCallbackUnregistered() = executor.shutdown()
    }
    val isRegistered = runCatching { manager.registerServiceInfoCallback(info, executor, callback) }.isSuccess
    if (!isRegistered) {
      executor.shutdown()
      continuation.resume(null)
    } else {
      continuation.invokeOnCancellation { attempt { manager.unregisterServiceInfoCallback(callback) } }
    }
  }

  private suspend fun resolveBefore34(manager: NsdManager, info: NsdServiceInfo): NsdServiceInfo? = suspendCancellableCoroutine { continuation ->
    val listener = object : NsdManager.ResolveListener {
      override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
        if (continuation.isActive) continuation.resume(null)
      }

      override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
        if (continuation.isActive) continuation.resume(serviceInfo)
      }
    }
    // Its successor starts with Android 14, where that one is used instead.
    @Suppress("DEPRECATION")
    val isStarted = runCatching { manager.resolveService(info, listener) }.isSuccess
    if (!isStarted && continuation.isActive) continuation.resume(null)
  }

  companion object {
    private const val LIMIT = 32

    /** Why remote control's way doesn't let it look, or null when it may: on every network while direct, only on its own while bound. */
    internal fun whyNot(way: RouteNetwork.Way, sdk: Int): Search? = when (way) {
      RouteNetwork.Way.Direct -> null
      // Android 13 is the first that keeps a search to one network. Before it, the search would go out on every one, around the route.
      is RouteNetwork.Way.Bound -> if (sdk >= 33) null else Search.NeedsAndroid13
      // Multicast DNS can't go through a proxy, and anything else would go around it.
      is RouteNetwork.Way.Proxied -> Search.ThroughProxy
      is RouteNetwork.Way.Waiting -> Search.Waiting(way.message)
      is RouteNetwork.Way.Off -> Search.Off
    }
  }
}
