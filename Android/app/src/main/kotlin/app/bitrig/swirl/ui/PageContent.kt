package app.bitrig.swirl.ui

import androidx.compose.runtime.Composable
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.ui.cloud.CloudBrowserPage
import app.bitrig.swirl.ui.cloud.ConnectionPage
import app.bitrig.swirl.ui.detail.DetailPage
import app.bitrig.swirl.ui.feeds.FeedPage
import app.bitrig.swirl.ui.remote.RemotePage
import app.bitrig.swirl.ui.settings.QueuePage
import app.bitrig.swirl.ui.settings.SettingsSection

/**
 * What an open page shows. Its name says what it's about, which also survives when Android closes the app.
 * @param isBeside Whether it's beside its list, instead of over it. From a page of the settings there's no way back then.
 */
@Composable
fun PageContent(app: AppModel, page: String, back: () -> Unit, isBeside: Boolean) {
  val kind = page.substringBefore('/')
  val rest = page.substringAfter('/', "")
  when (kind) {
    "transfer" -> DetailPage(app, rest, back, isBeside)
    "settings" -> SettingsSection(app, rest, back.takeUnless { isBeside && app.tab == Tab.settings })
    "cloud" -> CloudBrowserPage(app, rest.substringBefore('/'), rest.substringAfter('/', ""), back)
    // "connect/new/s3" or "connect/edit/<account>"
    "connect" -> ConnectionPage(app, rest.startsWith("new/"), rest.substringAfter('/'), back)
    // "feeds/rule/<id>", "feeds/rule/new/<feed>", "feeds/feed/<id>"
    "feeds" -> FeedPage(app, rest, back)
    // "queue/plan/<id>", "queue/wifi" or "queue/statistics"
    "queue" -> QueuePage(app, rest, back)
    // "remote/pair" or "remote/server/<id>": paired Swirl servers.
    "remote" -> RemotePage(app, rest, back)
  }
}
