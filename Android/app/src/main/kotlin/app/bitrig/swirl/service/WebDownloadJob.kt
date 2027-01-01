package app.bitrig.swirl.service

import android.app.Notification
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.RunConditions
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.engine.WebState
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.trace
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Web downloads of a known size that the person started go on as a user-initiated data transfer job from Android 14 on,
 * the way uploads do (UploadJob.kt). Android lets such a job run for as long as it needs while its conditions hold, and its
 * notification says how far the downloads got. It keeps the engine running and ends once none of them is left. Before
 * Android 14, and for files whose size the server doesn't say, the transfer service keeps them going with everything else.
 */
class WebDownloadJob : JobService() {
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
  private val swirl by lazy { Swirl.get(this) }
  private var work: Job? = null

  /** Only Android 14 and later are asked to run it (`follow`). */
  override fun onStartJob(params: JobParameters): Boolean = Build.VERSION.SDK_INT >= 34 && start(params)

  @RequiresApi(34)
  private fun start(params: JobParameters): Boolean {
    // At once: the notification is what makes it the person's, and Android stops a job that doesn't show one.
    setNotification(params, NOTIFICATION, notification(this, own()), JOB_END_NOTIFICATION_POLICY_REMOVE)
    swirl.hold(HOLD)
    work = scope.launch {
      // The engine says what's there once it's running. Until then the list is still empty. One that never says leaves no work.
      swirl.isRunning.first { it }
      withTimeoutOrNull(30_000) { while (swirl.ownWeb()?.hasLoaded != true) delay(250) }
      delay(2_000)
      while (true) {
        // Read away from the screens' thread: a long list takes a moment.
        val state = withContext(Dispatchers.Default) { own() }
        if (!WebDownloadRules.hasWork(state)) break
        setNotification(params, NOTIFICATION, notification(this@WebDownloadJob, state), JOB_END_NOTIFICATION_POLICY_REMOVE)
        updateEstimatedNetworkBytes(params, WebDownloadRules.remaining(state), 0)
        delay(1_000)
      }
      jobFinished(params, false)
      end(params)
    }
    return true
  }

  /** Android stopped it: a condition no longer holds, or it needs the room. It comes back then, unless the person stopped it. */
  override fun onStopJob(params: JobParameters): Boolean {
    end(params)
    return Build.VERSION.SDK_INT >= 31 && WebDownloadRules.comesBack(params.stopReason, own())
  }

  /** This phone's own web downloads, also while the screens show a server, whose downloads go on there. */
  private fun own() = swirl.ownWeb() ?: WebState()

  private fun end(params: JobParameters) {
    work?.cancel()
    work = null
    swirl.release(HOLD)
    trace { "Web downloads job ended for job ${params.jobId}" }
  }

  override fun onDestroy() {
    scope.cancel()
    super.onDestroy()
  }

  companion object {
    private const val JOB = 0x5357_0A01
    /** Not the ones of the live update (7, 8) or the uploads job (9). */
    const val NOTIFICATION = 10
    private const val HOLD = "webDownloads"

    /**
     * Asks Android to run the job, if there's something for it. Android only takes a user-initiated job while the app can be
     * seen, so this is called from there. Says whether the job has the downloads now, so that the service doesn't keep them too.
     */
    @RequiresApi(34)
    fun follow(context: Context, state: WebState, conditions: RunConditions, isVisible: Boolean): Boolean {
      if (!WebDownloadRules.usesJob(Build.VERSION.SDK_INT)) return false
      val scheduler = context.getSystemService(JobScheduler::class.java) ?: return false
      if (scheduler.getPendingJob(JOB) != null) return true
      if (!WebDownloadRules.hasWork(state) || !isVisible) return false
      val job = JobInfo.Builder(JOB, ComponentName(context, WebDownloadJob::class.java))
        .setUserInitiated(true)
        .setRequiredNetworkType(if (UploadRules.needsUnmetered(conditions)) JobInfo.NETWORK_TYPE_UNMETERED else JobInfo.NETWORK_TYPE_ANY)
        .setRequiresCharging(conditions.onlyWhileCharging)
        .setRequiresBatteryNotLow(conditions.minimumBattery != null)
        .setEstimatedNetworkBytes(WebDownloadRules.remaining(state), 0)
        // Also after the phone was restarted, which is what the permission to start then is for.
        .setPersisted(true)
        .build()
      return try {
        scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS
      } catch (e: RuntimeException) {
        // Android refused it, such as when it decides the app isn't in front after all. The service keeps them going then.
        trace { "The web downloads job couldn't start: ${e::class.simpleName}" }
        false
      }
    }

    private fun notification(context: Context, state: WebState): Notification {
      val words = Languages.wrap(context)
      val going = state.downloads.filter(WebDownloadRules::covers)
      val size = going.sumOf { it.size ?: 0L }
      val received = going.sumOf { it.received.coerceIn(0L, it.size ?: 0L) }
      val title = going.singleOrNull()?.name ?: words.getString(R.string.downloading_from_web)
      val text = words.getString(R.string.of_amount, Format.bytes(received), Format.bytes(size))
      val show = PendingIntent.getActivity(context, NOTIFICATION, Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN), PendingIntent.FLAG_IMMUTABLE)
      val builder = NotificationCompat.Builder(context, Channels.PROGRESS)
        .setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue)).setContentTitle(title).setContentText(text)
        .setContentIntent(show).setOngoing(true).setOnlyAlertOnce(true).setShowWhen(false).setCategory(NotificationCompat.CATEGORY_PROGRESS)
        .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
      if (size > 0) builder.setProgress(1000, (received * 1000 / size).toInt(), false) else builder.setProgress(0, 0, true)
      return builder.build()
    }
  }
}

/** What the web downloads job decides, apart from Android, so that it can be tested. */
object WebDownloadRules {
  /** Whether web downloads run in the job: from Android 14 on. Before, the transfer service keeps them going. */
  fun usesJob(sdk: Int) = sdk >= 34

  /**
   * Whether the job takes this one: a file whose size is known, that loads or waits for its turn. One that's paused, held by
   * the queue's conditions, done or failed waits without the job, and so does one whose server doesn't say how large it is.
   */
  fun covers(download: WebDownload) = download.size != null && !download.isHeld &&
    (download.isRunning || download.state == WebDownload.State.queued)

  fun hasWork(state: WebState) = state.hasLoaded && state.downloads.any(::covers)

  /** Bytes still to come, which Android wants to know. */
  fun remaining(state: WebState) = state.downloads.filter(::covers).sumOf { ((it.size ?: 0L) - it.received).coerceAtLeast(0) }

  /** Whether the job comes back after Android stopped it: unless the person stopped it, or nothing is left. */
  @RequiresApi(31)
  fun comesBack(stopReason: Int, state: WebState) = stopReason != JobParameters.STOP_REASON_USER && hasWork(state)
}
