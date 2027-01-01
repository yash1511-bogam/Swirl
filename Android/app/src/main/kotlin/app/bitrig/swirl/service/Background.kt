package app.bitrig.swirl.service

import android.app.Application
import android.content.ComponentCallbacks
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Build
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
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.UploadList
import app.bitrig.swirl.engine.WebState
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.AppIcon
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.ui.Actions
import app.bitrig.swirl.ui.transfers.downloadRate
import app.bitrig.swirl.widget.WidgetPlaces
import app.bitrig.swirl.widget.Widgets
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

/** Everything that happens around the interface: starting the service, notifications, widgets and checking for updates. */
object Background {
  private var conditions: Conditions? = null
  private var isWatching = false
  var isVisible = false
    private set
  /** Whether uploads go on in a job of their own (Android 14 and later), so that the service doesn't keep them too. */
  var uploadsInJob = false
    private set
  /** The same for web downloads of a known size (WebDownloadJob.kt). */
  var webInJob = false
    private set

  fun conditions(context: Context): Conditions = conditions ?: Conditions(context.applicationContext as Application, Swirl.get(context)).also {
    conditions = it
    it.start()
  }

  fun liveState(context: Context): LiveUpdate.State {
    val swirl = Swirl.get(context)
    val transfers = swirl.transfers.state.value
    val media = swirl.media.items.value
    // What the web downloads job has, it shows itself.
    val web = swirl.web.state.value.downloads.filter { !webInJob || !WebDownloadRules.covers(it) }
    return LiveUpdate.State(
      transfers.torrents, media, downloadRate(transfers, media) + web.sumOf { if (it.isRunning) it.speed else 0.0 }, transfers.statistics.uploadRate,
      conditions(context).waiting.value,
      // Media that waits with the transfers is paused until the engine lets everything go on, which needs the engine to keep running.
      transfers.statistics.waiting != null && media.any { it.state == MediaItem.State.paused }, if (uploadsInJob) emptyList() else swirl.cloud.uploads.value.items,
      web, swirl.remote.chosen.value ?: WidgetPlaces.DEVICE)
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
        // What Android has left may be quite different now, and it no longer warns an app on screen.
        swirl.cameToFront()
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
    swirl.scope.launch { swirl.uploadsFinished.collect(notifier::uploaded) }
    // What finishes or stops on the paired servers that aren't shown, while the app runs.
    swirl.scope.launch { swirl.remote.notices.collect(notifier::server) }
    // What was said of a transfer goes once it's gone from the list of the place it's about, this phone's own or the shown server's,
    // whatever the screens show meanwhile, and what was said of a failure once that's over there. Read away from the screens' thread,
    // at most every two seconds, and only while there may be something to take away.
    swirl.scope.launch {
      withContext(Dispatchers.IO) { swirl.remote.load() }
      val reader = NoticeReader()
      var last: NoticePlaces.Lists? = null
      val changes = listOf<Flow<Any?>>(swirl.transfers.state, swirl.media.items, swirl.web.state, swirl.remote.ownUpdate, swirl.remote.chosen, swirl.remote.servers)
      combine(changes) {}.conflate().collect {
        if (notifier.mayTidy) {
          val lists = withContext(Dispatchers.Default) { reader.read(swirl.remote) }
          if (lists != last) notifier.tidy(lists)
          last = lists
        } else {
          reader.forget()
          last = null
        }
        delay(2_000)
      }
    }
    AppIcon.follow(app, swirl.prefs.values)
    FolderWatch.start(app)
    // The wallpaper has changed, or it's evening.
    app.registerComponentCallbacks(object : ComponentCallbacks {
      override fun onConfigurationChanged(newConfig: Configuration) { if (!isVisible) AppIcon.follow(app, swirl.prefs.values) }
      @Deprecated("Android doesn't call it any more")
      override fun onLowMemory() = Unit
    })
    swirl.scope.launch {
      combine(swirl.transfers.state, swirl.media.items, swirl.cloud.uploads, swirl.web.state, swirl.work) { _, _, _, _, _ -> }.conflate().collect {
        if (swirl.transfers.state.value.hasLoaded) {
          // From Android 14 on, uploads go on in a job of their own, which Android lets run for as long as they need. Only this
          // phone's own: a server's run there, and need no job on this phone. They're read away from the screens' thread, and wait for
          // this phone's own conditions, also while a server's are shown.
          val ownUploads = withContext(Dispatchers.Default) { swirl.ownUploads() } ?: UploadList()
          val conditions = swirl.ownSettings().queue.conditions
          uploadsInJob = Build.VERSION.SDK_INT >= 34 && UploadJob.follow(app, ownUploads, conditions, isVisible)
          // Web downloads of a known size too.
          val ownWeb = withContext(Dispatchers.Default) { swirl.ownWeb() } ?: WebState()
          webInJob = Build.VERSION.SDK_INT >= 34 && WebDownloadJob.follow(app, ownWeb, conditions, isVisible)
          // While a server is shown, this phone's own transfers still keep the service as long as they move, and its folders kept
          // in step, unpacking and moves always do, which the transfers don't show.
          val work = swirl.work.value
          val isMoving = liveState(app).isMoving || work.isWorkingBeyondTransfers || (swirl.remote.chosen.value != null && work.isMoving)
          if (isMoving && swirl.isRunning.value) TransferService.start(app)
          // So that they go on after the phone was restarted, or Swirl updated.
          if (swirl.isRunning.value && swirl.prefs.values.wasMoving != isMoving) swirl.prefs.update { copy(wasMoving = isMoving) }
          Widgets.publish(app, swirl, isVisible)
        }
        delay(1_500)
      }
    }
    swirl.scope.launch { swirl.settings.state.map { it.alternativeSpeedsEnabled }.distinctUntilChanged().collect { Tile.refresh(app) } }
    // Tiles name the server that's shown, and what it lets this phone do.
    swirl.scope.launch {
      combine(swirl.remote.chosen, swirl.remote.servers) { id, servers -> servers.firstOrNull { it.id == id }?.let { it.name to it.rights } }.distinctUntilChanged()
        .collect { Tile.refresh(app) }
    }
    swirl.scope.launch { swirl.feeds.state.map { state -> state.downloadsAutomatically || state.feeds.any { it.autoDownloadFilter.isNotBlank() } }.distinctUntilChanged().collect { if (swirl.isRunning.value) FeedWorker.schedule(app, it) } }
    swirl.scope.launch {
      swirl.transfers.state.map { state -> state.torrents.sortedByDescending { it.addedDate }.take(2).map { it.id to it.name } }.distinctUntilChanged()
        .collect { recent(app, it, swirl.remote.chosen.value) }
    }
  }

  /** Tells Android which of them are used, so that it can suggest them. */
  fun opened(context: Context, id: String) = ShortcutManagerCompat.reportShortcutUsed(context, id)

  /** The newest transfers, when the app's icon is held down: this phone's, or the shown server's, which opens that server first. */
  private fun recent(context: Context, transfers: List<Pair<String, String>>, server: String?) = ShortcutManagerCompat.setDynamicShortcuts(context, transfers.map { (id, name) ->
    ShortcutInfoCompat.Builder(context, id).setShortLabel(name.take(24)).setLongLabel(name).setIcon(IconCompat.createWithResource(context, R.drawable.shortcut_transfer))
      .setIntent(Intent(context, MainActivity::class.java).setAction(Actions.SHOW_TRANSFER).putExtra(Actions.ID, id).putExtra(Actions.SERVER, server ?: WidgetPlaces.DEVICE)).build()
  })
}

/** Looks at feeds that download by themselves, also while the app is closed. */
class FeedWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
  override suspend fun doWork(): Result {
    Swirl.get(applicationContext).withEngine("feeds") {
      // Only the ones that are due: each feed has its own pace, and a server may have asked to be left alone.
      attempt { call("feed.refreshDue") }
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
