package app.bitrig.swirl.service

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import app.bitrig.swirl.store.Swirl

/** Transfers that were moving go on after the phone was restarted or Swirl was updated. Otherwise they'd wait until it's opened. */
class RestartReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    if (intent.action != Intent.ACTION_BOOT_COMPLETED && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
    if (Swirl.get(context).prefs.values.wasMoving) TransferService.start(context)
  }
}
