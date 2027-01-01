package app.bitrig.swirl.ui.detail

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.WebSeed
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import kotlin.math.ceil

/** What the engine takes as a web seed's address. It says more when it doesn't. */
internal val webSeedAddress = Regex("^https?://[^\\s/]+.*", RegexOption.IGNORE_CASE)

/**
 * The web seeds of a transfer, below its trackers, in both looks: web servers with the torrent's files, each with its state
 * and speed, to add, remove and turn off, alone or all of them.
 */
fun LazyListScope.webSeedItems(app: AppModel, torrent: Torrent, seeds: List<WebSeed>, isOff: Boolean) {
  item(key = "webSeeds") { WebSeedsGroup(app, torrent, seeds, isOff) }
}

@Composable
private fun WebSeedsGroup(app: AppModel, torrent: Torrent, seeds: List<WebSeed>, isOff: Boolean) {
  val haptics = LocalHaptics.current
  var isAdding by remember { mutableStateOf(false) }
  val footer = stringResource(if (torrent.isPrivate) R.string.web_seeds_private else R.string.web_seeds_detail)
  // A server takes changes from a device that may control the transfer, and a new address only from one that manages it.
  val rights = transferRights(app)
  Group(Modifier.readable(), title = stringResource(R.string.web_seeds), footer = footer) {
    row { SwitchRow(stringResource(R.string.use_web_seeds), !isOff) { app.transfers.setWebSeedsEnabled(torrent.id, it) } }
    seeds.forEach { seed ->
      row {
        WebSeedRow(
          seed, copy = { app.copy(seed.url) }, toggle = if (rights.controls) { { app.transfers.setWebSeedEnabled(torrent.id, seed.url, !seed.isEnabled) } } else null,
          remove = if (rights.controls) { { app.transfers.removeWebSeed(torrent.id, seed.url) } } else null)
      }
    }
    if (!torrent.isPrivate && rights.manages) row { LinkRow(stringResource(R.string.add_web_seed), icon = R.drawable.ic_add) { isAdding = true } }
  }
  if (isAdding) TextDialog(
    stringResource(R.string.add_web_seed), "", stringResource(R.string.address), stringResource(R.string.add), { isAdding = false },
    detail = stringResource(R.string.web_seed_address_detail), hint = "https://example.org/files/", isValid = { webSeedAddress.matches(it.trim()) }) {
    isAdding = false
    haptics.success()
    app.transfers.addWebSeed(torrent.id, it.trim())
  }
}

/** Without `toggle` or `remove`, they aren't offered. */
@Composable
private fun WebSeedRow(seed: WebSeed, copy: () -> Unit, toggle: (() -> Unit)?, remove: (() -> Unit)?) {
  var hasMenu by remember { mutableStateOf(false) }
  val status = LocalStatusColors.current
  val color = when (seed.state) {
    WebSeed.State.downloading -> status.download
    WebSeed.State.connecting, WebSeed.State.waiting -> status.warning
    WebSeed.State.failed -> status.error
    else -> status.resting
  }
  Row(
    seed.host.ifEmpty { seed.url }, detail = summary(seed), detailColor = if (seed.state == WebSeed.State.failed) status.error else MaterialTheme.colorScheme.onSurfaceVariant,
    start = { Box(Modifier.size(10.dp).clip(CircleShape).background(color).semantics { contentDescription = seed.stateText }) },
    end = {
      Box {
        IconButton({ hasMenu = true }) { Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
        DropdownMenu(hasMenu, { hasMenu = false }, shape = MaterialTheme.shapes.large) {
          DropdownMenuItem({ Text(stringResource(R.string.copy_url)) }, { hasMenu = false; copy() }, leadingIcon = { Icon(painterResource(R.drawable.ic_copy), null) })
          if (toggle != null) DropdownMenuItem({ Text(stringResource(if (seed.isEnabled) R.string.turn_off else R.string.turn_on)) }, { hasMenu = false; toggle() })
          if (remove != null) DropdownMenuItem(
            { Text(stringResource(R.string.remove_web_seed), color = MaterialTheme.colorScheme.error) }, { hasMenu = false; remove() },
            leadingIcon = { Icon(painterResource(R.drawable.ic_delete), null, tint = MaterialTheme.colorScheme.error) })
        }
      }
    },
  )
}

/** Its state, and its speed or why it waits or isn't used. */
@Composable
private fun summary(seed: WebSeed): String {
  val parts = mutableListOf(seed.stateText)
  if (seed.isScript) parts += stringResource(R.string.web_seed_script)
  if (seed.state == WebSeed.State.downloading && seed.downloadRate > 0) parts += Format.rate(seed.downloadRate)
  if (seed.downloaded > 0) parts += stringResource(R.string.web_seed_received, Format.bytes(seed.downloaded))
  seed.retryDate?.let { (it - System.currentTimeMillis() / 1000.0) / 60 }?.takeIf { it > 0 }?.let { parts += stringResource(R.string.web_seed_again, ceil(it).toInt().coerceAtLeast(1)) }
  seed.message?.let { parts += it }
  return parts.filter { it.isNotBlank() }.joinToString(" · ")
}
