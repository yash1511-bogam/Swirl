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
import app.bitrig.swirl.engine.MobileDataRule
import app.bitrig.swirl.engine.RunConditions
import app.bitrig.swirl.engine.UploadList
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

/**
 * Uploads that the person started go on as a user-initiated data transfer job from Android 14 on. Android lets such a
 * job run for as long as it needs while its conditions hold, unlike the service's types, which end after some hours a day.
 * The job keeps the engine running, says in its notification how far the uploads got, and ends once nothing is left to send.
 * Before Android 14 the transfer service keeps them going, as it does everything else. Seeding, which has no end, always
 * stays in the service.
 */
class UploadJob : JobService() {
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
      // The engine says what's left once it's running. Until then the list is still empty.
      swirl.isRunning.first { it }
      delay(2_000)
      while (true) {
        // Read away from the screens' thread: a long list takes a moment.
        val list = withContext(Dispatchers.Default) { own() }
        if (!UploadRules.hasWork(list)) break
        setNotification(params, NOTIFICATION, notification(this@UploadJob, list), JOB_END_NOTIFICATION_POLICY_REMOVE)
        updateEstimatedNetworkBytes(params, 0, UploadRules.remaining(list))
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
    return Build.VERSION.SDK_INT >= 31 && UploadRules.comesBack(params.stopReason, own())
  }

  /** This phone's own uploads, also while the screens show a server, whose uploads go on there. */
  private fun own() = swirl.ownUploads() ?: UploadList()

  private fun end(params: JobParameters) {
    work?.cancel()
    work = null
    swirl.release(HOLD)
    trace { "Uploads job ended for job ${params.jobId}" }
  }

  override fun onDestroy() {
    scope.cancel()
    super.onDestroy()
  }

  companion object {
    private const val JOB = 0x5357_0C03
    /** Not the ones of the live update (7, 8). */
    const val NOTIFICATION = 9
    private const val HOLD = "uploads"

    /**
     * Asks Android to run the job, if there's something for it. Android only takes a user-initiated job while the app can be
     * seen, so this is called from there. Says whether the job has the uploads now, so that the service doesn't keep them too.
     */
    @RequiresApi(34)
    fun follow(context: Context, list: UploadList, conditions: RunConditions, isVisible: Boolean): Boolean {
      if (!UploadRules.usesJob(Build.VERSION.SDK_INT)) return false
      val scheduler = context.getSystemService(JobScheduler::class.java) ?: return false
      if (scheduler.getPendingJob(JOB) != null) return true
      if (!UploadRules.hasWork(list) || !isVisible) return false
      val job = JobInfo.Builder(JOB, ComponentName(context, UploadJob::class.java))
        .setUserInitiated(true)
        .setRequiredNetworkType(if (UploadRules.needsUnmetered(conditions)) JobInfo.NETWORK_TYPE_UNMETERED else JobInfo.NETWORK_TYPE_ANY)
        .setRequiresCharging(conditions.onlyWhileCharging)
        .setRequiresBatteryNotLow(conditions.minimumBattery != null)
        .setEstimatedNetworkBytes(0, UploadRules.remaining(list))
        // Also after the phone was restarted, which is what the permission to start then is for.
        .setPersisted(true)
        .build()
      return try {
        scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS
      } catch (e: RuntimeException) {
        // Android refused it, such as when it decides the app isn't in front after all. The service keeps them going then.
        trace { "The uploads job couldn't start: ${e::class.simpleName}" }
        false
      }
    }

    private fun notification(context: Context, list: UploadList): Notification {
      val words = Languages.wrap(context)
      val going = list.items.filter { it.problem == null || it.nextTry != null }
      val size = going.sumOf { it.size }
      val sent = going.sumOf { it.sent.coerceIn(0, it.size) }
      val title = going.singleOrNull()?.name ?: words.getString(R.string.uploading_to_cloud)
      val text = if (list.held) words.getString(R.string.uploads_wait) else words.getString(R.string.of_amount, Format.bytes(sent), Format.bytes(size))
      val show = PendingIntent.getActivity(context, NOTIFICATION, Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN), PendingIntent.FLAG_IMMUTABLE)
      val builder = NotificationCompat.Builder(context, Channels.PROGRESS)
        .setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue)).setContentTitle(title).setContentText(text)
        .setContentIntent(show).setOngoing(true).setOnlyAlertOnce(true).setShowWhen(false).setCategory(NotificationCompat.CATEGORY_PROGRESS)
        .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
      if (size > 0) builder.setProgress(1000, (sent * 1000 / size).toInt(), false) else builder.setProgress(0, 0, true)
      return builder.build()
    }
  }
}

/** What the uploads job decides, apart from Android, so that it can be tested. */
object UploadRules {
  /** Whether uploads run in the job: from Android 14 on. Before, the transfer service keeps them going. */
  fun usesJob(sdk: Int) = sdk >= 34

  /** Whether anything is left that goes on by itself: on its way, or waiting to be tried again. */
  fun hasWork(list: UploadList) = list.items.any { it.problem == null || it.nextTry != null }

  /** Bytes still to send, which Android wants to know. */
  fun remaining(list: UploadList) = list.items.filter { it.problem == null || it.nextTry != null }.sumOf { (it.size - it.sent).coerceAtLeast(0) }

  /** Where the conditions keep mobile data out, the job waits for a network that costs nothing. A monthly limit is the engine's to count. */
  fun needsUnmetered(conditions: RunConditions) = conditions.mobileData.kind == MobileDataRule.Kind.never

  /** Whether the job comes back after Android stopped it: unless the person stopped it, or nothing is left. */
  @RequiresApi(31)
  fun comesBack(stopReason: Int, list: UploadList) = stopReason != JobParameters.STOP_REASON_USER && hasWork(list)
}
