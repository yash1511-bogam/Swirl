package app.bitrig.swirl.service

import android.Manifest
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.AfterwardsNotice
import app.bitrig.swirl.ui.Actions

/** What a category does once a transfer is finished, that only Android can: a notification, and a broadcast for Tasker. */
object Afterwards {
  /**
   * The broadcast, which Tasker's "Intent Received" event and other apps can wait for. Its extras: id, name, category, automation
   * (the name the category gives, to tell them apart), path (where the files are), results and problems. It's only sent for
   * categories where the person named an automation, because every app can receive it.
   */
  const val ACTION = "app.bitrig.swirl.action.TRANSFER_FINISHED"

  fun notify(context: Context, notice: AfterwardsNotice) {
    if (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
    val body = notice.body.orEmpty()
    val open = PendingIntent.getActivity(
      context, ("afterwards" + notice.id).hashCode(), Intent(context, MainActivity::class.java).setAction(Actions.SHOW_TRANSFER).putExtra(Actions.ID, notice.id),
      PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    val notification = NotificationCompat.Builder(context, Channels.FINISHED_QUIET).setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue))
      .setContentTitle(notice.title ?: notice.name).setContentText(body.lineSequence().firstOrNull()).setStyle(NotificationCompat.BigTextStyle().bigText(body))
      .setCategory(NotificationCompat.CATEGORY_STATUS).setAutoCancel(true).setContentIntent(open).build()
    NotificationManagerCompat.from(context).notify(("afterwards" + notice.id).hashCode(), notification)
  }

  fun broadcast(context: Context, notice: AfterwardsNotice) {
    val intent = Intent(ACTION).putExtra("id", notice.id).putExtra("name", notice.name).putExtra("category", notice.category).putExtra("automation", notice.automation)
      .putExtra("path", notice.path).putExtra("results", notice.results.toTypedArray()).putExtra("problems", notice.problems.toTypedArray())
    context.sendBroadcast(intent)
  }
}
