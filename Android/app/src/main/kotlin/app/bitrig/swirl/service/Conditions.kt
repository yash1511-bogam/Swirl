package app.bitrig.swirl.service

import android.content.BroadcastReceiver
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.PowerManager
import androidx.core.content.ContextCompat
import app.bitrig.swirl.R
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

/** Whether transfers may run now: there's a network the person wants to use, and enough battery if that matters to them. */
class Conditions(private val context: Application, private val swirl: Swirl) {
  private data class Connection(val isThere: Boolean, val isMetered: Boolean)

  private val connection = MutableStateFlow(Connection(isThere = true, isMetered = false))
  private val savesPower = MutableStateFlow(false)
  private val reason = MutableStateFlow<Int?>(null)

  /** Why everything waits, as a string resource, or null when nothing does. */
  val waiting: StateFlow<Int?> = reason

  fun start() {
    val manager = context.getSystemService(ConnectivityManager::class.java)
    manager.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
      override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
        connection.value = Connection(capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET), !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
      }

      override fun onLost(network: Network) { connection.value = Connection(isThere = false, isMetered = false) }
    })
    if (manager.activeNetwork == null) connection.value = Connection(isThere = false, isMetered = false)

    val power = context.getSystemService(PowerManager::class.java)
    savesPower.value = power.isPowerSaveMode
    ContextCompat.registerReceiver(
      context,
      object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) { savesPower.value = power.isPowerSaveMode }
      }, IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)

    swirl.scope.launch {
      combine(connection, savesPower, swirl.prefs.state, swirl.isRunning) { connection, saves, prefs, isRunning ->
        reason.value = when {
          !connection.isThere -> R.string.no_connection
          prefs.onlyWifi && connection.isMetered -> R.string.waiting_wifi
          prefs.pausesOnLowBattery && saves -> R.string.waiting_battery
          else -> null
        }
        Triple(reason.value == null, connection.isMetered, isRunning)
      }.distinctUntilChanged().collect { (mayRun, isMetered, isRunning) ->
        if (isRunning) swirl.stores.perform { call("app.network", "available" to mayRun, "metered" to isMetered) }
      }
    }
    swirl.scope.launch {
      combine(reason, swirl.transfers.state, swirl.media.items) { reason, _, _ -> reason }.conflate().collect {
        if (swirl.isRunning.value) if (it == R.string.waiting_wifi || it == R.string.waiting_battery) hold() else if (it == null) letGo()
        delay(500)
      }
    }
  }

  /** Pauses what's running and remembers it. Without a network nothing has to be paused: the engine waits by itself. */
  private fun hold() {
    val torrents = swirl.transfers.state.value.torrents.filter { it.activity.isActive || it.activity.isQueued }.map { it.id }
    val media = swirl.media.items.value.filter { it.isActive }.map { it.id }
    if (torrents.isEmpty() && media.isEmpty()) return
    swirl.prefs.update { copy(held = held + torrents, heldMedia = heldMedia + media) }
    if (torrents.isNotEmpty()) swirl.transfers.pause(torrents)
    media.forEach(swirl.media::pause)
  }

  private fun letGo() {
    val prefs = swirl.prefs.values
    if (!swirl.transfers.state.value.hasLoaded || prefs.held.isEmpty() && prefs.heldMedia.isEmpty()) return
    swirl.prefs.update { copy(held = emptySet(), heldMedia = emptySet()) }
    if (prefs.held.isNotEmpty()) swirl.transfers.resume(prefs.held)
    prefs.heldMedia.forEach(swirl.media::resume)
  }
}
