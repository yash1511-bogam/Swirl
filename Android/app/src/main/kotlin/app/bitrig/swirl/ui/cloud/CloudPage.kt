package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.feel.LocalHaptics
import androidx.compose.runtime.LaunchedEffect
import app.bitrig.swirl.feel.opensInto
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.parts.readable

/** Every connected service, and those that can be added. */
@Composable
fun CloudPage(app: AppModel) {
  val state by app.swirl.cloud.state.collectAsStateWithLifecycle()
  ListPage(stringResource(R.string.cloud_storage), null) {
    state.problem?.let { item("problem") { Note(it, isWarning = true, modifier = Modifier.readable()) } }
    if (state.accounts.isEmpty()) item("welcome") { Empty(stringResource(R.string.cloud_title), stringResource(R.string.cloud_detail), icon = R.drawable.ic_cloud_upload) }
    else item("connected") {
      Column(Modifier.readable(), Arrangement.spacedBy(8.dp)) {
        SectionTitle(stringResource(R.string.connected))
        state.accounts.forEach { ConnectionCard(app, it) }
      }
    }
    item("add") {
      Group(Modifier.readable(), stringResource(R.string.add_storage)) {
        CloudProvider.entries.forEach { provider ->
          row {
            Row(
              Modifier.fillMaxWidth().clickable(role = Role.Button) { app.open("connect/new/${provider.name}") }.padding(horizontal = 16.dp, vertical = 12.dp),
              Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
            ) {
              ProviderIcon(provider, 40.dp)
              Text(provider.title, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
              Icon(painterResource(R.drawable.ic_add), stringResource(R.string.add), tint = MaterialTheme.colorScheme.primary)
            }
          }
        }
      }
    }
    item("note") {
      Row(Modifier.readable().padding(horizontal = 12.dp), Arrangement.spacedBy(12.dp)) {
        Icon(painterResource(R.drawable.ic_shield), null, Modifier.size(20.dp), MaterialTheme.colorScheme.onSurfaceVariant)
        Text(stringResource(R.string.cloud_keys_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      }
    }
  }
}

/** How many downloads are on their way there. */
private fun active(app: AppModel, account: String): Int =
  app.transfers.state.value.torrents.count { it.cloud?.account == account && !it.isComplete } +
    app.swirl.media.items.value.count { it.cloud?.account == account && it.state != MediaItem.State.finished }

@Composable
private fun ConnectionCard(app: AppModel, account: CloudAccount) {
  // Read so that the number stays current.
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val count = remember(transfers) { active(app, account.id) }
  val page = "cloud/${account.id}/"
  Row(
    Modifier.fillMaxWidth().opensInto(page).clip(RoundedCornerShape(24.dp)).background(card).clickable(role = Role.Button) { app.open(page) }.padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 12.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
  ) {
    ProviderIcon(account.provider, 48.dp)
    Column(Modifier.weight(1f)) {
      Text(account.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
      Text(
        if (count > 0) pluralStringResource(R.plurals.on_their_way, count, count) else account.detail, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium,
        maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
    ConnectionMenu(app, account)
  }
}

/** What can be done with a connection as a whole. */
@Composable
fun ConnectionMenu(app: AppModel, account: CloudAccount, removed: () -> Unit = {}) {
  var isOpen by remember { mutableStateOf(false) }
  var isRemoving by remember { mutableStateOf(false) }
  val error = MaterialTheme.colorScheme.error
  Box {
    IconButton({ isOpen = true }) { Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more)) }
    DropdownMenu(isOpen, { isOpen = false }, shape = MaterialTheme.shapes.large) {
      DropdownMenuItem(
        { Text(stringResource(R.string.edit_connection)) },
        {
          isOpen = false
          app.open("connect/edit/${account.id}")
        }, leadingIcon = { Icon(painterResource(R.drawable.ic_edit), null) })
      DropdownMenuItem(
        { Text(stringResource(R.string.remove_connection), color = error) },
        {
          isOpen = false
          isRemoving = true
        }, leadingIcon = { Icon(painterResource(R.drawable.ic_delete), null, tint = error) })
    }
  }
  if (isRemoving) {
    val haptics = LocalHaptics.current
    LaunchedEffect(Unit) { haptics.warning() }
    val count = active(app, account.id)
    AlertDialog(
      { isRemoving = false },
      {
        TextButton({
          isRemoving = false
          app.swirl.cloud.remove(account.id)
          removed()
        }) { Text(stringResource(if (count > 0) R.string.stop_and_remove else R.string.remove), color = error) }
      },
      dismissButton = { TextButton({ isRemoving = false }) { Text(stringResource(R.string.cancel)) } }, title = { Text(stringResource(R.string.remove_one_title, account.name)) },
      text = { Text(if (count > 0) pluralStringResource(R.plurals.remove_connection_active, count, count) else stringResource(R.string.remove_connection_detail)) })
  }
}

/** A service's logo on a white tile, as the companies ask for, which also suits dark screens. */
@Composable
fun ProviderIcon(provider: CloudProvider, size: Dp) {
  val shape = RoundedCornerShape(size * 0.28f)
  val isServer = provider == CloudProvider.sftp || provider == CloudProvider.ftp
  Box(Modifier.size(size).clip(shape).background(Color.White).border(0.5.dp, Color.Black.copy(alpha = 0.12f), shape), Alignment.Center) {
    // Amazon's logo is a tile of its own.
    Icon(
      painterResource(provider.logo), null, Modifier.size(if (provider == CloudProvider.s3) size else size * if (isServer) 0.56f else 0.68f),
      if (isServer) Color(0xFF595959) else Color.Unspecified)
  }
}

@Composable
fun RetryButtons(retry: () -> Unit, edit: () -> Unit) {
  FilledTonalButton(retry) { Text(stringResource(R.string.try_again)) }
  TextButton(edit) { Text(stringResource(R.string.edit_connection)) }
}
