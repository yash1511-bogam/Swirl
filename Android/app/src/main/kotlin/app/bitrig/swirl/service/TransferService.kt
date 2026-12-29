package app.bitrig.swirl.service

import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.trace
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch

/** Keeps transfers going while the app isn't open. It's there only while something moves, and says so in a notification. */
class TransferService : Service() {
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
  private val swirl by lazy { Swirl.get(this) }
  private var locks = emptyList<Lock>()
  private var idleSince = 0L

  private class Lock(val take: () -> Unit, val drop: () -> Unit)

  override fun onBind(intent: Intent?): IBinder? = null

  override fun onCreate() {
    super.onCreate()
    swirl.hold("service")
    getSystemService(NotificationManager::class.java).cancel(LiveUpdate.PAUSED)
    show()
    makeLocks()
    scope.launch {
      // Also when nothing changes for a while, so that the locks below are taken again in time.
      val ticks = flow { while (true) { emit(Unit); delay(20_000) } }
      val begin = System.currentTimeMillis()
      combine(swirl.transfers.state, swirl.media.items, swirl.cloud.uploads, Background.conditions(this@TransferService).waiting, ticks) { _, _, _, _, _ -> }.conflate().collect {
        val state = Background.liveState(this@TransferService)
        show(state)
        // Processor and Wi-Fi may sleep whenever nothing really moves.
        val moves = state.isMoving && state.waiting == null
        locks.forEach { if (moves) it.take() else it.drop() }
        // After a restart the engine takes a moment to know what there is.
        val isStarting = !swirl.transfers.state.value.hasLoaded && System.currentTimeMillis() - begin < 60_000
        if (state.isMoving || isStarting) idleSince = 0
        else if (idleSince == 0L) idleSince = System.currentTimeMillis()
        else if (System.currentTimeMillis() - idleSince > 4_000) stopSelf()
        delay(1_000)
      }
    }
  }

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    show()
    // Android starts it again after it had to close it, and the engine carries on where it was.
    return START_STICKY
  }

  private fun show(state: LiveUpdate.State = Background.liveState(this)) {
    val type = when {
      // The other types end after some hours, and a large torrent or seeding can take longer.
      Build.VERSION.SDK_INT >= 34 -> ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
      else -> ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
    }
    try {
      ServiceCompat.startForeground(this, LiveUpdate.ID, LiveUpdate.build(this, state), type)
    } catch (e: RuntimeException) {
      trace { "Couldn't stay in the foreground: ${e::class.simpleName}" }
      stopSelf()
    }
  }

  private fun makeLocks() {
    val wake = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "swirl:transfers").apply { setReferenceCounted(false) }
    val manager = applicationContext.getSystemService(WifiManager::class.java)
    @Suppress("DEPRECATION") // Its successor only works while the screen is on.
    val wifi = manager.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "swirl:transfers").apply { setReferenceCounted(false) }
    // Without it Android drops the messages that peers on the same network find each other with.
    val local = manager.createMulticastLock("swirl:discovery").apply { setReferenceCounted(false) }
    locks = listOf(
      // Taken again and again while something moves. If that ever stops, the phone can sleep after a minute.
      Lock({ wake.acquire(60_000) }, { if (wake.isHeld) wake.release() }), Lock({ wifi.acquire() }, { if (wifi.isHeld) wifi.release() }),
      Lock({ if (swirl.settings.values.lpdEnabled) local.acquire() }, { if (local.isHeld) local.release() }))
  }

  /** Android ends services of the type for downloads after six hours a day. The engine saves, and goes on when the app is opened. */
  override fun onTimeout(startId: Int, fgsType: Int) = stopSelf()

  override fun onDestroy() {
    locks.forEach { it.drop() }
    scope.cancel()
    ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
    if (CommandReceiver.pausedFromNotification) LiveUpdate.paused(this)
    CommandReceiver.pausedFromNotification = false
    swirl.release("service")
    super.onDestroy()
  }

  companion object {
    fun start(context: Context) {
      try {
        ContextCompat.startForegroundService(context, Intent(context, TransferService::class.java))
      } catch (e: IllegalStateException) {
        // Not allowed from the background. Transfers go on until Android closes the app, and again when it's opened.
        trace { "The service couldn't start: ${e::class.simpleName}" }
      }
    }
  }
}
