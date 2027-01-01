package app.bitrig.swirl.service

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationManagerCompat
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.widget.WidgetPlaces
import app.bitrig.swirl.widget.Widgets
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** What notifications, widgets and tiles can do without opening the app. */
enum class Command { PauseAll, ResumeAll, ToggleSlow, Pause, Resume, PauseMedia, ResumeMedia }

class CommandReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    val command = Command.entries.firstOrNull { it.name == intent.getStringExtra(COMMAND) } ?: return
    intent.getIntExtra(NOTIFICATION, 0).takeIf { it != 0 }?.let { NotificationManagerCompat.from(context).cancel(it) }
    if (command == Command.PauseAll) pausedFrom = if (intent.getStringExtra(ID) == LIVE) intent.getStringExtra(PLACE) ?: WidgetPlaces.SHOWN else null
    val result = goAsync()
    val swirl = Swirl.get(context)
    swirl.scope.launch {
      try {
        perform(swirl, command, intent.getStringExtra(ID), intent.getStringExtra(PLACE), context.applicationContext)
        Widgets.refresh(context)
      } finally {
        result.finish()
      }
    }
  }

  companion object {
    /** Marks what came from the notification about progress. */
    const val LIVE = "live"
    /** Where everything was paused from there, which leaves a way to resume it there, or null. */
    var pausedFrom: String? = null
    private const val COMMAND = "command"
    private const val ID = "id"
    private const val NOTIFICATION = "notification"
    private const val PLACE = "place"

    /** @param place Where a widget's button acts: the place it shows (WidgetPlaces.kt), or null for what the screens show. */
    fun plain(context: Context, command: Command, id: String? = null, notification: Int = 0, place: String? = null): Intent = Intent(context, CommandReceiver::class.java)
      // Different actions, or Android would take all of them for the same one.
      .setAction("${command.name}/${id.orEmpty()}/${place.orEmpty()}").putExtra(COMMAND, command.name).putExtra(ID, id).putExtra(NOTIFICATION, notification)
      .putExtra(PLACE, place)

    /**
     * A notification's button.
     * @param place What it acts on, whatever the screens show by the time it's pressed: this phone's own engine, also while a server is
     * shown, unless the notification is about a server's transfers.
     */
    fun intent(context: Context, command: Command, id: String? = null, notification: Int = 0, place: String = WidgetPlaces.DEVICE): PendingIntent =
      PendingIntent.getBroadcast(context, 0, plain(context, command, id, notification, place), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    suspend fun perform(swirl: Swirl, command: Command, id: String? = null, place: String? = null, context: Context? = null) {
      // A place that isn't what the screens show: this phone's own engine, or a server with a connection of its own.
      if (context != null && WidgetPlaces.perform(context, swirl, command, id, place)) return
      shown(swirl, command, id)
    }

    private suspend fun shown(swirl: Swirl, command: Command, id: String?) = swirl.withEngine("command") {
      val ids = listOfNotNull(id)
      when (command) {
        Command.PauseAll -> transfers.pauseAll().join()
        Command.ResumeAll -> transfers.resumeAll().join()
        Command.ToggleSlow -> settings.set(EngineSettings::alternativeSpeedsEnabled, !settings.values.alternativeSpeedsEnabled)
        Command.Pause -> transfers.pause(ids).join()
        Command.Resume -> transfers.resume(ids).join()
        Command.PauseMedia -> id?.let { media.pause(it).join() }
        Command.ResumeMedia -> id?.let { media.retry(it).join() }
      }
      // Long enough for the next update, after which the service keeps the engine running if there's something to do.
      delay(1_300)
    }
  }
}
