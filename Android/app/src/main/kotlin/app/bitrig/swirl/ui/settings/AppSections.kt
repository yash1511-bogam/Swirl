package app.bitrig.swirl.ui.settings

import android.Manifest
import android.app.Activity
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.ToggleButtonDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.app.NotificationManagerCompat
import androidx.core.net.toUri
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.service.Channels
import app.bitrig.swirl.service.Tile
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.store.SwipeAction
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SegmentedControl
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.isFoldable
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.widget.RemainingWidgetReceiver
import app.bitrig.swirl.widget.SlowWidgetReceiver
import app.bitrig.swirl.widget.SpeedsWidgetReceiver
import app.bitrig.swirl.widget.TransfersWidgetReceiver
import app.bitrig.swirl.widget.Widgets
import kotlinx.coroutines.launch

@Composable
fun GeneralSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  val update by Updates.available.collectAsStateWithLifecycle()
  var isChecking by remember { mutableStateOf(false) }
  // The first two are the server's while one is shown, the others this phone's.
  val lookOnly = lookOnlySettingsWords(app, mayChangeSettings(app))
  ListPage(stringResource(Pane.general.title), back) {
    item {
      Group(modifier = Modifier.readable(), footer = lookOnly) {
        row { ServerSettings(app) { SwitchRow(stringResource(R.string.show_add_options), settings.showAddOptions) { app.settings.set(EngineSettings::showAddOptions, it) } } }
        row { ServerSettings(app) { SwitchRow(stringResource(R.string.confirm_removal), settings.confirmRemoval) { app.settings.set(EngineSettings::confirmRemoval, it) } } }
        row { ChoiceRow(stringResource(R.string.first_tab_title), Tab.entries, prefs.firstTab, { stringResource(it.title) }) { app.swirl.prefs.update { copy(firstTab = it) } } }
        row {
          ChoiceRow(stringResource(R.string.language), listOf<String?>(null) + Languages.all, Languages.chosen(context), { if (it == null) stringResource(R.string.system) else Languages.name(it) }, icon = R.drawable.ic_language) {
            if (Languages.choose(context, app.swirl.prefs, it)) (context as? Activity)?.recreate()
          }
        }
      }
    }
    if (Updates.isOffered) item {
      Group(Modifier.readable(), stringResource(R.string.software_update), stringResource(R.string.updates_from)) {
        row { SwitchRow(stringResource(R.string.auto_check), prefs.checksForUpdates) { app.swirl.prefs.update { copy(checksForUpdates = it) } } }
        row {
          val found = update
          if (found != null) UpdateRow(app, found) else Row(
            "Swirl ${BuildConfig.VERSION_NAME}",
            detail = prefs.lastUpdateCheck.takeIf { it > 0 }?.let { stringResource(R.string.last_checked, Format.agoInside(it / 1000.0)) },
          ) {
            when {
              isChecking -> LoadingIndicator()
              else -> FilledTonalButton({
                isChecking = true
                scope.launch {
                  Updates.check(context, app.swirl.prefs).onSuccess { if (it == null) app.news.tryEmit(app.getString(R.string.up_to_date)) }
                    .onFailure { app.swirl.stores.report(Problem(R.string.couldnt_check_updates, if (Updates.isOffline(it)) app.getString(R.string.check_internet) else it.localizedMessage.orEmpty())) }
                  isChecking = false
                }
              }) { Text(stringResource(R.string.check_updates)) }
            }
          }
        }
        update?.takeIf { it.newer.any { release -> release.changes.isNotEmpty() } }?.let { row { WhatsNewRow(it) } }
      }
    }
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.review_setup_detail)) {
        row { LinkRow(stringResource(R.string.swirl_help), icon = R.drawable.ic_sign_help) { app.open("settings/help") } }
        row {
          LinkRow(stringResource(R.string.default_app), stringResource(R.string.default_app_detail), R.drawable.ic_link, true) {
            Folders.start(context, Intent(if (Build.VERSION.SDK_INT >= 31) Settings.ACTION_APP_OPEN_BY_DEFAULT_SETTINGS else Settings.ACTION_APPLICATION_DETAILS_SETTINGS, "package:${context.packageName}".toUri()))
          }
        }
        row { LinkRow(stringResource(R.string.review_setup), icon = R.drawable.ic_waving) { app.swirl.prefs.update { copy(hasFinishedSetup = false) } } }
      }
    }
  }
}

/** A few choices next to each other; the chosen one changes its shape. */
@Composable
fun <T> Segments(choices: List<T>, chosen: T, name: @Composable (T) -> String, modifier: Modifier = Modifier, icon: ((T) -> Int)? = null, isFelt: Boolean = true, background: Color = card, choose: (T) -> Unit) {
  val haptics = LocalHaptics.current
  if (!isMaterial) return SegmentedControl(choices, chosen, name, modifier) {
    if (isFelt && it != chosen) haptics.select()
    choose(it)
  }
  Row(modifier, Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
    choices.forEachIndexed { index, choice ->
      ToggleButton(
        choice == chosen,
        {
          if (isFelt && choice != chosen) haptics.select()
          choose(choice)
        }, Modifier.weight(1f),
        shapes = when (index) {
          0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
          choices.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
          else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
        },
        colors = ToggleButtonDefaults.colors(containerColor = background),
      ) {
        if (icon != null) Icon(painterResource(icon(choice)), null, Modifier.padding(end = 8.dp))
        Text(name(choice), maxLines = 1, overflow = TextOverflow.Ellipsis)
      }
    }
  }
}

/** Swirl's own look has choices on a card, like everything else on a page of settings. */
@Composable
internal fun Framed(content: @Composable () -> Unit) {
  if (isMaterial) content() else Card(Modifier.readable()) { Box(Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) { content() } }
}

@Composable
fun AppearanceSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  ListPage(stringResource(Pane.appearance.title), back) {
    item {
      Framed {
        Segments(
          listOf("system", "light", "dark"), settings.appearance, { stringResource(if (it == "light") R.string.light else if (it == "dark") R.string.dark else R.string.system) }, Modifier.readable(),
          { if (it == "light") R.drawable.ic_light_mode else if (it == "dark") R.drawable.ic_dark_mode else R.drawable.ic_sign_appearance }) { app.settings.set(EngineSettings::appearance, it) }
      }
    }
    if (Build.VERSION.SDK_INT >= 31) item {
      Group(modifier = Modifier.readable()) {
        row { SwitchRow(stringResource(R.string.material_you), prefs.usesMaterialYou, stringResource(R.string.material_you_detail), R.drawable.ic_palette, change = app::setMaterialYou) }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.glass)) {
        row { SwitchRow(stringResource(R.string.reduce_transparency), prefs.reduceTransparency, stringResource(R.string.reduce_transparency_detail)) { app.swirl.prefs.update { copy(reduceTransparency = it) } } }
        row { SwitchRow(stringResource(R.string.follow_tilt), prefs.followsTilt, stringResource(R.string.follow_tilt_detail), isEnabled = !prefs.reduceTransparency) { app.swirl.prefs.update { copy(followsTilt = it) } } }
      }
    }
    item { Group(Modifier.readable(), stringResource(R.string.transfers)) { row { SwitchRow(stringResource(R.string.compact_list), settings.compactRows, icon = R.drawable.ic_rows) { app.settings.set(EngineSettings::compactRows, it) } } } }
  }
}

@Composable
fun TouchSettings(app: AppModel, back: (() -> Unit)?) {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val isFoldable = isFoldable
  ListPage(stringResource(Pane.touch.title), back) {
    if (isFoldable) item {
      Group(Modifier.readable(), footer = stringResource(R.string.left_handed_note)) {
        row { SwitchRow(stringResource(R.string.left_handed), prefs.isLeftHanded, icon = R.drawable.ic_sign_touch) { app.swirl.prefs.update { copy(isLeftHanded = it) } } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.gestures), stringResource(R.string.swipe_note)) {
        row { ChoiceRow(stringResource(R.string.swipe_right), SwipeAction.entries, prefs.swipeRight, { stringResource(it.title) }, icon = prefs.swipeRight.icon) { app.swirl.prefs.update { copy(swipeRight = it) } } }
        row { ChoiceRow(stringResource(R.string.swipe_left), SwipeAction.entries, prefs.swipeLeft, { stringResource(it.title) }, icon = prefs.swipeLeft.icon) { app.swirl.prefs.update { copy(swipeLeft = it) } } }
      }
    }
    item { Text(if (isMaterial) stringResource(R.string.gestures_note) else stringResource(R.string.gestures_menu_note, stringResource(R.string.queue_order)), Modifier.readable().padding(horizontal = 16.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium) }
  }
}

/** Whether Swirl may show notifications, looked at again whenever the app comes forward. */
@Composable
fun rememberNotificationsAllowed(): Pair<Boolean, (Boolean) -> Unit> {
  val context = LocalContext.current
  var isAllowed by remember { mutableStateOf(NotificationManagerCompat.from(context).areNotificationsEnabled()) }
  LifecycleResumeEffect(Unit) {
    isAllowed = NotificationManagerCompat.from(context).areNotificationsEnabled()
    onPauseOrDispose {}
  }
  return isAllowed to { isAllowed = it }
}

fun openNotificationSettings(context: Context, channel: String? = null) {
  Folders.start(
    context,
    if (channel != null) Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName).putExtra(Settings.EXTRA_CHANNEL_ID, channel)
    else Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
}

@Composable
fun NotificationSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val (isAllowed, allowed) = rememberNotificationsAllowed()
  val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
    allowed(granted)
    // Once it's been refused, Android doesn't ask again.
    if (!granted) openNotificationSettings(context)
  }
  ListPage(stringResource(Pane.notifications.title), back) {
    item {
      Group(modifier = Modifier.readable()) {
        row {
          SwitchRow(stringResource(R.string.allow_notifications), isAllowed, if (isAllowed) null else stringResource(R.string.notifications_off), R.drawable.ic_sign_notifications) { on ->
            if (on && Build.VERSION.SDK_INT >= 33) ask.launch(Manifest.permission.POST_NOTIFICATIONS) else openNotificationSettings(context)
          }
        }
      }
    }
    item {
      Group(modifier = Modifier.readable()) {
        row { SwitchRow(stringResource(R.string.notify_completion), settings.notifyOnCompletion, isEnabled = isAllowed) { app.settings.set(EngineSettings::notifyOnCompletion, it) } }
        row { SwitchRow(stringResource(R.string.play_sound), settings.playCompletionSound, isEnabled = isAllowed && settings.notifyOnCompletion) { app.settings.set(EngineSettings::playCompletionSound, it) } }
        row { SwitchRow(stringResource(R.string.notify_errors), settings.notifyOnErrors, isEnabled = isAllowed) { app.settings.set(EngineSettings::notifyOnErrors, it) } }
        row { LinkRow(stringResource(R.string.sounds_and_more), icon = R.drawable.ic_volume, isOutside = true) { openNotificationSettings(context, Channels.FINISHED) } }
      }
    }
    item {
      Group(modifier = Modifier.readable()) {
        row { SwitchRow(stringResource(R.string.live_update), settings.showLiveActivity, stringResource(R.string.live_update_detail), R.drawable.ic_notification) { app.settings.set(EngineSettings::showLiveActivity, it) } }
        if (Build.VERSION.SDK_INT >= 36 && !NotificationManagerCompat.from(context).canPostPromotedNotifications()) row {
          LinkRow(stringResource(R.string.live_update_allow), isOutside = true) {
            if (!Folders.start(context, Intent(Settings.ACTION_APP_NOTIFICATION_PROMOTION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))) openNotificationSettings(context)
          }
        }
      }
    }
  }
}

@Composable
fun WidgetSettings(app: AppModel, back: (() -> Unit)?) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  val manager = remember { AppWidgetManager.getInstance(context) }
  ListPage(stringResource(Pane.widgets.title), back) {
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.widgets_note)) {
        row { SwitchRow(stringResource(R.string.include_completed), settings.widgetsIncludeCompleted) { app.settings.set(EngineSettings::widgetsIncludeCompleted, it) } }
        if (manager.isRequestPinAppWidgetSupported) {
          row { LinkRow(stringResource(R.string.add_widget), stringResource(R.string.transfers), R.drawable.ic_sign_widgets) { manager.requestPinAppWidget(ComponentName(context, TransfersWidgetReceiver::class.java), null, null) } }
          row { LinkRow(stringResource(R.string.add_widget), stringResource(R.string.widget_speeds), R.drawable.ic_speed) { manager.requestPinAppWidget(ComponentName(context, SpeedsWidgetReceiver::class.java), null, null) } }
          row { LinkRow(stringResource(R.string.add_widget), stringResource(R.string.widget_remaining), R.drawable.ic_timer) { manager.requestPinAppWidget(ComponentName(context, RemainingWidgetReceiver::class.java), null, null) } }
          row { LinkRow(stringResource(R.string.add_widget), stringResource(R.string.alternative_speeds), R.drawable.ic_turtle) { manager.requestPinAppWidget(ComponentName(context, SlowWidgetReceiver::class.java), null, null) } }
        }
        row { LinkRow(stringResource(R.string.refresh_widgets), icon = R.drawable.ic_refresh) { scope.launch { Widgets.refresh(context) } } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.quick_settings), stringResource(R.string.quick_settings_note)) {
        Tile.entries.forEach { tile ->
          row {
            if (Build.VERSION.SDK_INT >= 33) LinkRow(stringResource(tile.title), stringResource(R.string.add_tile), tile.icon) { tile.offer(context) { if (it) app.news.tryEmit(app.getString(R.string.tile_added)) } }
            else Row(stringResource(tile.title), icon = tile.icon)
          }
        }
      }
    }
  }
}
