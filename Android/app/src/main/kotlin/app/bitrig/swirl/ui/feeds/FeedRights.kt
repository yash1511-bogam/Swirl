package app.bitrig.swirl.ui.feeds

import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.remote.shownRight

/**
 * What this device may do with the feeds that are shown: everything with its own, and with a server's only what its rights there allow
 * (RemoteKit's Rights.swift), so that the pages offer nothing the server would refuse.
 * @property downloads Whether items may be downloaded, which adds a transfer.
 * @property marks Whether items may be marked read and feeds looked at again.
 * @property changes Whether feeds, their logins and the rules may be changed. The pages set `LocalMayChange` to it.
 */
internal data class FeedRights(val downloads: Boolean, val marks: Boolean, val changes: Boolean) {
  companion object {
    fun of(right: RemoteRight) = FeedRights(right >= RemoteRight.add, right >= RemoteRight.control, right >= RemoteRight.manage)
  }
}

@Composable
internal fun feedRights(app: AppModel): FeedRights = FeedRights.of(shownRight(app))

/** Whose feeds a page shows and why they can't be changed, while this device may only look at a server's. Null where they can. */
@Composable
internal fun lookOnlyFeedWords(app: AppModel, rights: FeedRights): String? =
  if (rights.changes) null else stringResource(R.string.remote_feeds_look_only, app.swirl.remote.chosenServer?.name.orEmpty())

/** The same words at the top of a page's list. */
internal fun LazyListScope.lookOnlyFeedNote(words: String?, modifier: Modifier) {
  if (words != null) item("look only") { Note(words, modifier) }
}

/** A page of one feed or rule, whose controls follow what may be changed. */
@Composable
internal fun FeedListPage(title: String, back: () -> Unit, rights: FeedRights, actions: @Composable RowScope.() -> Unit = {}, content: LazyListScope.() -> Unit) =
  CompositionLocalProvider(LocalMayChange provides rights.changes) { ListPage(title, back, actions = actions, content = content) }
