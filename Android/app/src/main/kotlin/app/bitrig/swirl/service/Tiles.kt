package app.bitrig.swirl.service

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.TileService
import androidx.annotation.DrawableRes
import androidx.annotation.RequiresApi
import androidx.annotation.StringRes
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.ui.Actions
import kotlinx.coroutines.launch
import android.service.quicksettings.Tile as SystemTile

/** The buttons for Quick Settings. */
enum class Tile(@param:StringRes val title: Int, @param:DrawableRes val icon: Int, val service: Class<out TileService>) {
  Slow(R.string.alternative_speeds, R.drawable.ic_turtle_fill, SlowTile::class.java),
  Pause(R.string.pause_all, R.drawable.ic_pause, PauseTile::class.java),
  Resume(R.string.resume_all, R.drawable.ic_play, ResumeTile::class.java),
  Paste(R.string.add_from_clipboard, R.drawable.ic_paste, PasteTile::class.java);

  /** Android asks whether to add it. */
  @RequiresApi(33)
  fun offer(context: Context, done: (Boolean) -> Unit) {
    context.getSystemService(StatusBarManager::class.java).requestAddTileService(
      ComponentName(context, service), Languages.wrap(context).getString(title), Icon.createWithResource(context, icon), context.mainExecutor) {
      done(it == StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED || it == StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED)
    }
  }

  companion object {
    fun refresh(context: Context) = entries.forEach { TileService.requestListeningState(context, ComponentName(context, it.service)) }
  }
}

/** They act on what the screens show: this phone, or the paired server chosen there, whose name they say. */
abstract class SwirlTile(private val tile: () -> Tile) : TileService() {
  protected val swirl get() = Swirl.get(this)
  protected open val state: Int get() = SystemTile.STATE_INACTIVE
  protected open val detail: String? get() = null
  /** What it needs on a server. A server that only lets this phone look gets a tile that can't be pressed, and says why. */
  protected open val needs = RemoteRight.control
  protected abstract fun press()

  override fun onStartListening() = show()

  private val isAllowed: Boolean get() = swirl.remote.chosenServer?.let { it.rights >= needs } ?: true

  protected fun show() {
    val shown = qsTile ?: return
    val words = Languages.wrap(this)
    val server = swirl.remote.chosenServer
    shown.state = if (isAllowed) state else SystemTile.STATE_UNAVAILABLE
    shown.label = words.getString(tile().title)
    shown.icon = Icon.createWithResource(this, tile().icon)
    shown.subtitle = when {
      server == null -> detail
      !isAllowed -> words.getString(R.string.tile_not_allowed_on, server.name)
      else -> listOfNotNull(server.name, detail).joinToString(" · ")
    }
    shown.updateTile()
  }

  override fun onClick() {
    if (isAllowed) press()
  }

  protected fun perform(command: Command) {
    swirl.scope.launch {
      CommandReceiver.perform(swirl, command)
      show()
    }
  }
}

class SlowTile : SwirlTile({ Tile.Slow }) {
  // A server's speed limits are its settings.
  override val needs = RemoteRight.manage
  override val state get() = if (swirl.settings.values.alternativeSpeedsEnabled) SystemTile.STATE_ACTIVE else SystemTile.STATE_INACTIVE
  override val detail: String get() = Languages.wrap(this).getString(if (swirl.settings.values.alternativeSpeedsEnabled) R.string.on else R.string.off)
  override fun press() {
    perform(Command.ToggleSlow)
    show()
  }
}

class PauseTile : SwirlTile({ Tile.Pause }) {
  override fun press() = perform(Command.PauseAll)
}

class ResumeTile : SwirlTile({ Tile.Resume }) {
  override fun press() = perform(Command.ResumeAll)
}

/** Reading the clipboard is only allowed in a window of the app's own, so this opens it. */
class PasteTile : SwirlTile({ Tile.Paste }) {
  override val needs = RemoteRight.add
  @SuppressLint("StartActivityAndCollapseDeprecated") // Its successor starts with version 34, where it's used below.
  override fun press() {
    val intent = Intent(this, MainActivity::class.java).setAction(Actions.PASTE).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    if (Build.VERSION.SDK_INT >= 34) startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE))
    else {
      @Suppress("DEPRECATION") // The only way before version 34.
      startActivityAndCollapse(intent)
    }
  }
}
