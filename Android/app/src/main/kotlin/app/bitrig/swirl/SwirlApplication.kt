package app.bitrig.swirl

import android.app.Application
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.system.Format

class SwirlApplication : Application() {
  override fun onCreate() {
    super.onCreate()
    Format.use(this)
    Background.start(this)
  }
}
