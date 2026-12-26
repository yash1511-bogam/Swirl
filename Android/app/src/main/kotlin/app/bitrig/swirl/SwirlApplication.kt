package app.bitrig.swirl

import android.app.Application
import androidx.annotation.OptIn
import androidx.media3.common.util.Log
import androidx.media3.common.util.UnstableApi
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.system.Format

@OptIn(UnstableApi::class)
class SwirlApplication : Application() {
  override fun onCreate() {
    super.onCreate()
    Format.use(this)
    Background.start(this)
    // The player would write down what it plays.
    if (!BuildConfig.DEBUG) Log.setLogLevel(Log.LOG_LEVEL_OFF)
  }
}
