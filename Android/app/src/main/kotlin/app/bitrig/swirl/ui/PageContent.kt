package app.bitrig.swirl.ui

import androidx.compose.runtime.Composable
import app.bitrig.swirl.ui.cloud.CloudBrowserPage
import app.bitrig.swirl.ui.cloud.ConnectionPage
import app.bitrig.swirl.ui.detail.DetailPage
import app.bitrig.swirl.ui.settings.SettingsSection

/** What an open page shows. Its name says what it's about, which also survives when Android closes the app. */
@Composable
fun PageContent(app: AppModel, page: String, back: () -> Unit) {
  val kind = page.substringBefore('/')
  val rest = page.substringAfter('/', "")
  when (kind) {
    "transfer" -> DetailPage(app, rest, back)
    "settings" -> SettingsSection(app, rest, back)
    "cloud" -> CloudBrowserPage(app, rest.substringBefore('/'), rest.substringAfter('/', ""), back)
    // "connect/new/s3" or "connect/edit/<account>"
    "connect" -> ConnectionPage(app, rest.startsWith("new/"), rest.substringAfter('/'), back)
  }
}
