package app.bitrig.swirl

import android.app.Application
import android.content.ComponentCallbacks2
import android.os.Process
import androidx.annotation.OptIn
import androidx.media3.common.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.work.Configuration
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.CrashReports
import app.bitrig.swirl.system.Format

@OptIn(UnstableApi::class)
class SwirlApplication : Application(), Configuration.Provider {
  /**
   * WorkManager's own jobs stay below the numbers of the uploads and web downloads jobs (UploadJob, WebDownloadJob), so that
   * neither replaces the other. It counts from 0, so the ones it has already are in the range.
   */
  override val workManagerConfiguration: Configuration
    get() = Configuration.Builder().setJobSchedulerJobIdRange(0, 1_000_000_000).build()

  override fun onCreate() {
    super.onCreate()
    CrashReports.install()
    // FFmpeg's isolated process (ToolService) runs as a user of its own and has none of the app's files: nothing to set up there.
    if (Process.myUid() != applicationInfo.uid) return
    Format.use(this)
    Background.start(this)
    // The player would write down what it plays.
    if (!BuildConfig.DEBUG) Log.setLogLevel(Log.LOG_LEVEL_OFF)
  }

  /** Android wants memory back. The engine lets go of what it can, and keeps less until there's enough again. */
  override fun onTrimMemory(level: Int) {
    super.onTrimMemory(level)
    if (Process.myUid() != applicationInfo.uid) return
    memoryPressure(level)?.let { Swirl.get(this).memoryPressure(it) }
  }

  private companion object {
    /**
     * What Android's levels mean for the engine. Since Android 14 it only says that the app went to the background, and
     * before that also how short it was while the app was in front. Those levels are only known by their numbers here.
     */
    fun memoryPressure(level: Int): String? = when {
      // The process is among the next ones to be ended.
      level >= 80 -> "critical"
      level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND -> "warning"
      // Only the screen is gone, which says nothing about memory.
      level == ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN -> null
      // Running, and the system is very short of memory.
      level >= 15 -> "critical"
      // Running, and the system is getting short of memory.
      level >= 5 -> "warning"
      else -> null
    }
  }
}
