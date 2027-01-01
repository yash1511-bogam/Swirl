package app.bitrig.swirl.ui.categories

import app.bitrig.swirl.R
import app.bitrig.swirl.ui.AppModel

/**
 * "Move files to…": the chosen transfers' files go to a folder as one batch in the engine, which notes every move before it begins,
 * copies and compares before an original on another drive goes, and goes on after the app was closed in the middle. The notice at the
 * edge of the screen follows it and can undo it. While a server is shown, the folder and the batch are the server's.
 */
fun AppModel.moveFiles(ids: Collection<String>, folder: String) {
  // Only transfers there are: a selection can hold a mark that's no transfer at all.
  val known = transfers.state.value.torrents.mapTo(HashSet()) { it.id }
  val chosen = ids.filterTo(LinkedHashSet()) { it in known }
  if (chosen.isEmpty()) return
  val store = swirl.categories
  val name = folder.trimEnd('/').substringAfterLast('/').ifEmpty { folder }
  BatchNotices.begin(localized.getString(R.string.moving_to, name), store.state.value.batches)
  store.moveFiles(chosen, folder)
}
