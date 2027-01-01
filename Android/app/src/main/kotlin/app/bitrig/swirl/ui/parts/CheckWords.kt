package app.bitrig.swirl.ui.parts

import android.content.res.Resources
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.CheckStatus
import app.bitrig.swirl.system.Format

/** How far a check of local data got and how long the rest takes, or why it waits. */
fun CheckStatus.words(resources: Resources, activity: Activity): String {
  val percent = Format.percent(progress)
  val left = remaining
  return when {
    isPaused -> resources.getString(R.string.check_paused_at, percent)
    isWaiting -> resources.getString(R.string.waiting_to_check)
    activity == Activity.seeding -> resources.getString(R.string.seeding_checking, percent)
    left != null -> resources.getString(R.string.checking_left, percent, Format.eta(left))
    else -> resources.getString(R.string.checking_percent, percent)
  }
}
