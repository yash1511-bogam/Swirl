package app.bitrig.swirl.service

import android.app.Application
import android.content.ComponentCallbacks
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.AppIcon
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.ui.Actions
import app.bitrig.swirl.ui.transfers.downloadRate
import app.bitrig.swirl.widget.Widgets
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import java.util.concurrent.TimeUnit

/** Everything that happens around the interface: starting the service, notifications, widgets and checking for updates. */
object Background {
  private var conditions: Conditions? = null
  private var isWatching = false
  var isVisible = false
    private set

  fun conditions(context: Context): Conditions = conditions ?: Conditions(context.applicationContext as Application, Swirl.get(context)).also {
    conditions = it
    it.start()
  }

  fun liveState(context: Context): LiveUpdate.State {
    val swirl = Swirl.get(context)
    val transfers = swirl.transfers.state.value
    val media = swirl.media.items.value
    return LiveUpdate.State(
      transfers.torrents, media, downloadRate(transfers, media), transfers.statistics.uploadRate, conditions(context).waiting.value,
      swirl.prefs.values.run { held.isNotEmpty() || heldMedia.isNotEmpty() }, swirl.cloud.uploads.value.items)
  }

  /** Called when the process starts. The engine itself only starts when something needs it. */
  fun start(context: Context) {
    if (isWatching) return
    isWatching = true
    val app = context.applicationContext
    val swirl = Swirl.get(app)
    Channels.make(app)
    ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
      override fun onStart(owner: LifecycleOwner) {
        isVisible = true
        swirl.hold("interface")
        conditions(app)
        swirl.scope.launch { Updates.checkSometimes(app, swirl.prefs) }
      }

      override fun onStop(owner: LifecycleOwner) {
        isVisible = false
        swirl.release("interface")
        // Not while the app is open: Android closes one whose icon changes.
        AppIcon.follow(app, swirl.prefs.values)
      }
    })

    val notifier = Notifier(app, swirl)
    swirl.scope.launch {
      swirl.completed.collect {
        if (!isVisible) swirl.prefs.update { copy(finishedWhileAway = finishedWhileAway + 1) }
        notifier.finished(it)
      }
    }
    swirl.scope.launch { swirl.failed.collect(notifier::failed) }
    swirl.scope.launch {
      combine(swirl.transfers.state, swirl.media.items) { transfers, media ->
        if (transfers.hasLoaded && swirl.media.hasLoaded) transfers.torrents.mapTo(HashSet()) { it.id } + media.map { it.id } else null
      }.distinctUntilChanged().collect { if (it != null) notifier.tidy(it) }
    }
    AppIcon.follow(app, swirl.prefs.values)
    // The wallpaper has changed, or it's evening.
    app.registerComponentCallbacks(object : ComponentCallbacks {
      override fun onConfigurationChanged(newConfig: Configuration) { if (!isVisible) AppIcon.follow(app, swirl.prefs.values) }
      @Deprecated("Android doesn't call it any more")
      override fun onLowMemory() = Unit
    })
    swirl.scope.launch {
      combine(swirl.transfers.state, swirl.media.items, swirl.cloud.uploads) { _, _, _ -> }.conflate().collect {
        if (swirl.transfers.state.value.hasLoaded) {
          val isMoving = liveState(app).isMoving
          if (isMoving && swirl.isRunning.value) TransferService.start(app)
          // So that they go on after the phone was restarted, or Swirl updated.
          if (swirl.isRunning.value && swirl.prefs.values.wasMoving != isMoving) swirl.prefs.update { copy(wasMoving = isMoving) }
          Widgets.publish(app, swirl, isVisible)
        }
        delay(1_500)
      }
    }
    swirl.scope.launch { swirl.settings.state.map { it.alternativeSpeedsEnabled }.distinctUntilChanged().collect { Tile.refresh(app) } }
    swirl.scope.launch { swirl.feeds.state.map { state -> state.feeds.any { it.autoDownloadFilter.isNotBlank() } }.distinctUntilChanged().collect { if (swirl.isRunning.value) FeedWorker.schedule(app, it) } }
    swirl.scope.launch { swirl.transfers.state.map { state -> state.torrents.sortedByDescending { it.addedDate }.take(2).map { it.id to it.name } }.distinctUntilChanged().collect { recent(app, it) } }
  }

  /** Tells Android which of them are used, so that it can suggest them. */
  fun opened(context: Context, id: String) = ShortcutManagerCompat.reportShortcutUsed(context, id)

  /** The newest transfers, when the app's icon is held down. */
  private fun recent(context: Context, transfers: List<Pair<String, String>>) = ShortcutManagerCompat.setDynamicShortcuts(context, transfers.map { (id, name) ->
    ShortcutInfoCompat.Builder(context, id).setShortLabel(name.take(24)).setLongLabel(name).setIcon(IconCompat.createWithResource(context, R.drawable.shortcut_transfer))
      .setIntent(Intent(context, MainActivity::class.java).setAction(Actions.SHOW_TRANSFER).putExtra(Actions.ID, id)).build()
  })
}

/** Looks at feeds that download by themselves, also while the app is closed. */
class FeedWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
  override suspend fun doWork(): Result {
    Swirl.get(applicationContext).withEngine("feeds") {
      attempt { call("feed.refreshAll") }
      // New downloads start the service, where Android allows it.
      delay(3_000)
    }
    return Result.success()
  }

  companion object {
    private const val NAME = "feeds"

    fun schedule(context: Context, isNeeded: Boolean) {
      val manager = WorkManager.getInstance(context)
      if (!isNeeded) {
        manager.cancelUniqueWork(NAME)
        return
      }
      val request = PeriodicWorkRequestBuilder<FeedWorker>(1, TimeUnit.HOURS)
        .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).setRequiresBatteryNotLow(true).build()).build()
      manager.enqueueUniquePeriodicWork(NAME, ExistingPeriodicWorkPolicy.KEEP, request)
    }
  }
}
