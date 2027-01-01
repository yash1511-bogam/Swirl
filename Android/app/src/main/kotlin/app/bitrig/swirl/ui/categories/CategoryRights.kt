package app.bitrig.swirl.ui.categories

import androidx.compose.foundation.layout.PaddingValues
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
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.shownRight

/**
 * Whether the categories, their rules and the files every transfer leaves out may be changed from here: always while this phone's
 * own are shown, and a server's with the right to manage it there, which takes them from no other device. The pages set `LocalMayChange`
 * to it, which their switches, choices, steps and fields follow by themselves; their rows that add, remove or move ask it.
 */
@Composable
internal fun mayChangeCategories(app: AppModel) = shownRight(app) >= RemoteRight.manage

/** Whether transfers may be put into a category from here, and such a change stopped or undone, which needs the right to control them. */
@Composable
internal fun mayMoveIntoCategories(app: AppModel) = shownRight(app) >= RemoteRight.control

/** Whose categories a page shows and why they can't be changed, while this device may only look at a server's. Null where they can. */
@Composable
internal fun lookOnlyCategoryWords(app: AppModel, mayChange: Boolean): String? =
  if (mayChange) null else stringResource(R.string.remote_categories_look_only, app.swirl.remote.chosenServer?.name.orEmpty())

/** The same words at the top of a page's list. */
internal fun LazyListScope.lookOnlyCategoryNote(words: String?) {
  if (words != null) item("look only") { Note(words, Modifier.readable()) }
}

/** The page of all categories and rules, whose controls follow `mayChange`. */
@Composable
internal fun CategoryPageFrame(title: String, back: (() -> Unit)?, mayChange: Boolean, content: @Composable (PaddingValues) -> Unit) =
  CompositionLocalProvider(LocalMayChange provides mayChange) { PageFrame(title, back = back, content = content) }

/** A page of one category or rule, whose controls follow `mayChange`. */
@Composable
internal fun CategoryListPage(title: String, back: () -> Unit, mayChange: Boolean, actions: @Composable RowScope.() -> Unit = {}, content: LazyListScope.() -> Unit) =
  CompositionLocalProvider(LocalMayChange provides mayChange) { ListPage(title, back, actions = actions, content = content) }
