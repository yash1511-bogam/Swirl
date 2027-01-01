package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudAccount
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.engine.CloudState
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.opensInto
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Chevron
import app.bitrig.swirl.ui.add.GroupTitle
import app.bitrig.swirl.ui.add.Introduction
import app.bitrig.swirl.ui.add.MoreIcon
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.WidePage
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.add.takes
import app.bitrig.swirl.ui.add.touchCard
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.logo
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.foldMargin
import app.bitrig.swirl.ui.shell.isOverFold
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.isMaterial

/** Every connected service, and those that can be added. On both sides of a fold, what's connected is on the first one. */
@Composable
fun CloudPage(app: AppModel) {
  val state by app.swirl.cloud.state.collectAsStateWithLifecycle()
  if (!isMaterial) return AppleCloudPage(app, state)
  val fold = LocalSides.current
  val add: LazyListScope.() -> Unit = {
    item("add") {
      Group(Modifier.readable(), stringResource(R.string.add_storage)) {
        addable.forEach { provider ->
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
  }
  Split({ SidePage { padding -> LazyColumn(Modifier.fillMaxSize(), contentPadding = roomAround(padding, padding.calculateTopPadding() + sideTop), horizontalAlignment = Alignment.CenterHorizontally, content = add) } }) {
    ListPage(stringResource(R.string.cloud_storage), null) {
      state.problem?.let { item("problem") { Note(it, isWarning = true, modifier = Modifier.readable()) } }
      if (state.accounts.isEmpty()) item("welcome") { Empty(stringResource(R.string.cloud_title), stringResource(R.string.cloud_detail), icon = R.drawable.ic_cloud_upload) }
      else item("connected") {
        Column(Modifier.readable(), Arrangement.spacedBy(8.dp)) {
          SectionTitle(stringResource(R.string.connected))
          state.accounts.forEach { ConnectionCard(app, it) }
        }
      }
      if (fold == null) add()
      item("work") { CloudWorkNote(Modifier.readable().padding(horizontal = 12.dp)) }
      item("note") {
        Row(Modifier.readable().padding(horizontal = 12.dp), Arrangement.spacedBy(12.dp)) {
          Icon(painterResource(R.drawable.ic_shield), null, Modifier.size(20.dp), MaterialTheme.colorScheme.onSurfaceVariant)
          Text(stringResource(R.string.cloud_keys_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        }
      }
    }
  }
}

/** The services that can be added: a retired one is only something an earlier version saved. */
private val addable = CloudProvider.entries.filter { it != CloudProvider.retired }

/** In Swirl's own look, as many cards beside each other as fit. */
@Composable
private fun AppleCloudPage(app: AppModel, state: CloudState) {
  val fold = LocalSides.current
  val add = @Composable {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
      GroupTitle(stringResource(R.string.add_storage))
      Columns(if (hasLargeText) 280.dp else 150.dp, 12.dp) { addable.forEach { AddCard(app, it) } }
    }
  }
  Split({ SidePage { padding -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(roomAround(padding, padding.calculateTopPadding() + sideTop))) { add() } } }) {
    WidePage(stringResource(R.string.cloud)) { padding ->
      Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(roomAround(padding)), Arrangement.spacedBy(24.dp)) {
        state.problem?.let { problem -> Box(Modifier.fillMaxWidth().paper(RoundedCornerShape(20.dp)).padding(vertical = 16.dp)) { Note(problem, isWarning = true) } }
        if (state.accounts.isEmpty()) Introduction(R.drawable.ic_cloud_upload, stringResource(R.string.cloud_title), stringResource(R.string.cloud_detail))
        else Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
          GroupTitle(stringResource(R.string.connected))
          Columns(320.dp, 8.dp) { state.accounts.forEach { account -> key(account.id) { AppleConnectionCard(app, account) } } }
        }
        if (fold == null) add()
        CloudWorkNote(Modifier.padding(horizontal = 4.dp))
        Row(Modifier.padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp)) {
          Icon(painterResource(R.drawable.ic_shield), null, Modifier.size(18.dp), MaterialTheme.colorScheme.onSurfaceVariant)
          Text(stringResource(R.string.cloud_keys_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
        }
      }
    }
  }
}

/** As many columns as fit, all equally wide and equally tall. */
@Composable
private fun Columns(narrowest: Dp, spacing: Dp, content: @Composable () -> Unit) {
  val isFolded = isOverFold
  Layout(content) { measurables, constraints ->
    val across = 12.dp.roundToPx()
    val down = spacing.roundToPx()
    val most = ((constraints.maxWidth + across) / (narrowest.roundToPx() + across)).coerceAtLeast(1)
    val count = if (isFolded && most > 1) most - most % 2 else most
    // Both sides of a fold keep as far away from it as everything else does.
    val more = if (isFolded && count > 1) (foldMargin * 2).roundToPx() - across else 0
    val width = (constraints.maxWidth - across * (count - 1) - more) / count
    val height = measurables.maxOfOrNull { it.maxIntrinsicHeight(width) } ?: 0
    val lines = measurables.map { it.measure(Constraints(width, width, height, Constraints.Infinity)) }.chunked(count)
    layout(constraints.maxWidth, (lines.sumOf { line -> line.maxOf { it.height } } + down * (lines.size - 1)).coerceAtLeast(0)) {
      var y = 0
      lines.forEach { line ->
        line.forEachIndexed { index, card -> card.placeRelative(index * (width + across) + if (index >= count / 2) more else 0, y) }
        y += line.maxOf { it.height } + down
      }
    }
  }
}

@Composable
private fun AddCard(app: AppModel, provider: CloudProvider) {
  val label = stringResource(R.string.add_named, provider.title)
  Row(
    Modifier.touchCard(RoundedCornerShape(22.dp)) { app.open("connect/new/${provider.name}") }.clearAndSetSemantics { contentDescription = label }.heightIn(min = 60.dp).padding(12.dp),
    Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
  ) {
    ProviderIcon(provider, 36.dp)
    Text(provider.title, style = MaterialTheme.typography.labelLarge, maxLines = if (hasLargeText) 3 else 2, overflow = TextOverflow.Ellipsis)
  }
}

@Composable
private fun AppleConnectionCard(app: AppModel, account: CloudAccount) {
  // Read so that the number stays current.
  val transfers by app.transfers.state.collectAsStateWithLifecycle()
  val count = remember(transfers) { active(app, account.id) }
  val page = "cloud/${account.id}/"
  val isRetired = account.isRetired
  Row(
    // A retired connection opens nothing: it says why and can be removed.
    (if (isRetired) Modifier.paper(RoundedCornerShape(22.dp)).semantics(mergeDescendants = true) {} else Modifier.opensInto(page).touchCard(RoundedCornerShape(22.dp)) { app.open(page) })
      .padding(start = 16.dp, end = 6.dp, top = 16.dp, bottom = 16.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    ProviderIcon(account.provider, 46.dp)
    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
      val lines = if (hasLargeText) 3 else 1
      Text(account.name, style = MaterialTheme.typography.titleMedium, maxLines = lines, overflow = TextOverflow.Ellipsis)
      Text(
        account.retired ?: if (count > 0) pluralStringResource(R.plurals.on_their_way, count, count) else account.detail, color = MaterialTheme.colorScheme.onSurfaceVariant,
        style = MaterialTheme.typography.bodyMedium, maxLines = if (isRetired) Int.MAX_VALUE else lines, overflow = TextOverflow.Ellipsis)
    }
    Row(verticalAlignment = Alignment.CenterVertically) {
      if (!isRetired) Chevron()
      Box(Modifier.takes(46.dp)) { ConnectionMenu(app, account) }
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
  val isRetired = account.isRetired
  Row(
    // A retired connection opens nothing: it says why and can be removed.
    Modifier.fillMaxWidth().then(if (isRetired) Modifier else Modifier.opensInto(page)).clip(RoundedCornerShape(24.dp)).background(card)
      .then(if (isRetired) Modifier.semantics(mergeDescendants = true) {} else Modifier.clickable(role = Role.Button) { app.open(page) })
      .padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 12.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
  ) {
    ProviderIcon(account.provider, 48.dp)
    Column(Modifier.weight(1f)) {
      Text(account.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
      Text(
        account.retired ?: if (count > 0) pluralStringResource(R.plurals.on_their_way, count, count) else account.detail, color = MaterialTheme.colorScheme.onSurfaceVariant,
        style = MaterialTheme.typography.bodyMedium, maxLines = if (isRetired) Int.MAX_VALUE else 1, overflow = TextOverflow.Ellipsis)
    }
    ConnectionMenu(app, account)
  }
}

/**
 * What can be done with a connection as a whole.
 * @param more What comes before that in Swirl's own look, where the menu is the only button for it.
 */
@Composable
fun ConnectionMenu(app: AppModel, account: CloudAccount, removed: () -> Unit = {}, more: (@Composable (close: () -> Unit) -> Unit)? = null) {
  var isOpen by remember { mutableStateOf(false) }
  var isRemoving by remember { mutableStateOf(false) }
  val unfinished by app.swirl.unfinished.state.collectAsStateWithLifecycle()
  val error = MaterialTheme.colorScheme.error
  Box {
    IconButton({ isOpen = true }) {
      if (isMaterial) Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more)) else MoreIcon(if (more == null) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface)
    }
    DropdownMenu(isOpen, { isOpen = false }, shape = MaterialTheme.shapes.large) {
      // A retired connection can only be removed.
      if (!account.isRetired) more?.invoke { isOpen = false }
      if (!account.isRetired) DropdownMenuItem(
        { Text(stringResource(R.string.edit_connection)) },
        {
          isOpen = false
          app.open("connect/edit/${account.id}")
        }, leadingIcon = { Icon(painterResource(R.drawable.ic_edit), null) })
      if (!account.isRetired && unfinished.canTidy(account.id)) DropdownMenuItem(
        { Text(stringResource(R.string.unfinished_uploads_menu)) },
        {
          isOpen = false
          app.swirl.unfinished.review(account.id)
          app.open("cloud/${account.id}/")
        }, leadingIcon = { Icon(painterResource(R.drawable.ic_cloud_upload), null) })
      DropdownMenuItem(
        { Text(stringResource(R.string.remove_connection), color = error) },
        {
          isOpen = false
          isRemoving = true
        }, leadingIcon = { Icon(painterResource(if (isMaterial) R.drawable.ic_delete else R.drawable.ic_line_trash), null, tint = error) })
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
  // Those without a logo of their own get a symbol, which is white until it's coloured.
  val isSymbol = provider.logo == R.drawable.ic_storage || provider.logo == R.drawable.ic_cloud_off
  Box(Modifier.size(size).clip(shape).background(Color.White).border(0.5.dp, Color.Black.copy(alpha = 0.12f), shape), Alignment.Center) {
    // Amazon's logo is a tile of its own.
    Icon(
      painterResource(provider.logo), null, Modifier.size(if (provider == CloudProvider.s3) size else size * if (isSymbol) 0.56f else 0.68f),
      if (isSymbol) Color(0xFF595959) else Color.Unspecified)
  }
}

@Composable
fun RetryButtons(retry: () -> Unit, edit: () -> Unit) {
  if (isMaterial) FilledTonalButton(retry) { Text(stringResource(R.string.try_again)) } else Button(retry) { Text(stringResource(R.string.try_again)) }
  TextButton(edit) { Text(stringResource(R.string.edit_connection)) }
}
