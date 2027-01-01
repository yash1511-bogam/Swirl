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

/**
 * The emergency stop, as the person hears of it: a way that was in use went away, such as the VPN, so the engine closed every
 * connection and waits. One notification, which goes away by itself once the way is back and transfers go on.
 */
object RouteNotice {
  private const val ID = 0x52_4f_55

  /** `why` everything waits, in the person's language, from the engine. */
  fun post(context: Context, why: String) {
    val text = why + " " + context.getString(R.string.route_goes_on)
    if (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
    val open = PendingIntent.getActivity(context, ID, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    val notification = NotificationCompat.Builder(context, Channels.FAILED).setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue))
      .setContentTitle(context.getString(R.string.route_stopped)).setContentText(text).setStyle(NotificationCompat.BigTextStyle().bigText(text))
      .setCategory(NotificationCompat.CATEGORY_STATUS).setOnlyAlertOnce(true).setAutoCancel(true).setContentIntent(open).build()
    NotificationManagerCompat.from(context).notify(ID, notification)
  }

  fun cancel(context: Context) = NotificationManagerCompat.from(context).cancel(ID)
}
