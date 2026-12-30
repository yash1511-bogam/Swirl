package app.bitrig.swirl.ui.welcome

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.settings.Acceptance
import app.bitrig.swirl.ui.settings.askForBackground
import app.bitrig.swirl.ui.settings.isUnrestricted
import app.bitrig.swirl.ui.settings.openNotificationSettings
import app.bitrig.swirl.ui.settings.rememberNotificationsAllowed
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.Hue
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.offTheFold
import kotlin.math.abs
import kotlinx.coroutines.delay

/** Explains what Swirl can do and asks for each permission where it makes sense. All of it can be changed later. */
@Composable
fun SetupPage(app: AppModel, isShown: Boolean, arrowPlaced: (Rect) -> Unit) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val (hasNotifications, setNotifications) = rememberNotificationsAllowed()
  var isFree by remember { mutableStateOf(isUnrestricted(context)) }
  fun has(permission: String) = ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
  var hasStorage by remember { mutableStateOf(Build.VERSION.SDK_INT > 29 || has(Manifest.permission.WRITE_EXTERNAL_STORAGE)) }
  var hasNetwork by remember { mutableStateOf(Build.VERSION.SDK_INT < 37 || has(Manifest.permission.ACCESS_LOCAL_NETWORK)) }
  LifecycleResumeEffect(Unit) {
    isFree = isUnrestricted(context)
    onPauseOrDispose {}
  }
  val askNotifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
    setNotifications(it)
    if (it) haptics.success() else openNotificationSettings(context)
  }
  val askStorage = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
    hasStorage = it
    // The shared folder can be used now.
    if (it) app.settings.setDownloadLocation(SaveLocation.Folder(Folders.usual(context).path))
  }
  val askNetwork = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
    hasNetwork = it
    if (it) haptics.success()
    app.settings.set("localNetworkRequested" to true, "lpdEnabled" to it)
  }
  val pickFolder = rememberFolderPicker(app) { if (it != null) app.settings.setDownloadLocation(SaveLocation.Folder(it)) }
  val folder = settings.downloadFolderPath.ifEmpty { remember { Folders.usual(context).path } }
  // Its colours come with Android 12.
  val hasMaterialYou = Build.VERSION.SDK_INT >= 31
  fun askForNotifications() = if (Build.VERSION.SDK_INT >= 33) askNotifications.launch(Manifest.permission.POST_NOTIFICATIONS) else openNotificationSettings(context)
  fun setHaptics(isOn: Boolean) {
    app.swirl.prefs.update { copy(haptics = this.haptics.copy(isOn = isOn)) }
    haptics.switched(isOn)
  }
  fun setMaterialYou(isOn: Boolean) {
    app.setMaterialYou(isOn)
    haptics.switched(isOn)
  }
  fun finish() {
    // Android before 17 doesn't ask, and it's part of how transfers normally work.
    if (!settings.localNetworkRequested && hasNetwork) app.settings.set("localNetworkRequested" to true)
    app.swirl.prefs.update { copy(hasFinishedSetup = true) }
  }

  if (!isMaterial) {
    val quiet = MaterialTheme.colorScheme.onSurfaceVariant
    val cards = listOfNotNull(
      SetupCard(R.drawable.ic_sign_notifications, Hue.Coral, stringResource(R.string.notifications), stringResource(R.string.setup_notifications_detail), hasNotifications) { Ask(::askForNotifications) },
      if (hasStorage) null else SetupCard(R.drawable.ic_sign_drive, Hue.Orange, stringResource(R.string.storage_permission), stringResource(R.string.storage_permission_detail)) {
        Ask { askStorage.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE) }
      },
      SetupCard(R.drawable.ic_sign_folder, Hue.Blue, stringResource(R.string.setup_folder), stringResource(R.string.setup_folder_detail, Folders.title(context, folder))) {
        FilledTonalButton(pickFolder) { Text(stringResource(R.string.choose)) }
      },
      if (Build.VERSION.SDK_INT < 37) null else SetupCard(R.drawable.ic_sign_network, Hue.Teal, stringResource(R.string.local_network), stringResource(R.string.setup_network_detail), hasNetwork) {
        Ask { askNetwork.launch(Manifest.permission.ACCESS_LOCAL_NETWORK) }
      },
      SetupCard(R.drawable.ic_sign_battery, Hue.Green, stringResource(R.string.setup_background), stringResource(R.string.setup_background_detail), isFree) {
        Text(stringResource(R.string.battery_how), color = quiet, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center)
        Ask { askForBackground(context) }
      },
      if (!haptics.isAvailable) null else SetupCard(R.drawable.ic_sign_haptics, Hue.Rose, stringResource(R.string.haptics), stringResource(R.string.setup_haptics_detail)) {
        HapticTrack(prefs.haptics.isOn)
        SetupSwitch(stringResource(R.string.haptics), prefs.haptics.isOn, ::setHaptics)
      },
      if (!hasMaterialYou) null else SetupCard(R.drawable.ic_sign_appearance, Hue.Amber, stringResource(R.string.appearance), stringResource(R.string.setup_look_detail)) {
        SetupSwitch(stringResource(R.string.material_you), false, ::setMaterialYou)
      })
    return SetupDeck(cards, isShown, arrowPlaced, ::finish)
  }

  Box(Modifier.fillMaxSize().background(canvas).offTheFold(), Alignment.TopCenter) {
    Column(Modifier.widthIn(max = 620.dp).fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing)) {
      Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
        LayeredArrow(96.dp, Modifier.padding(top = 24.dp).onGloballyPositioned { arrowPlaced(it.boundsInRoot()) }.graphicsLayer { alpha = if (isShown) 1f else 0f })
        Text(stringResource(R.string.welcome), Modifier.padding(top = 8.dp).semantics { heading() }, style = MaterialTheme.typography.headlineMediumEmphasized, textAlign = TextAlign.Center)
        Text(
          stringResource(R.string.setup_detail), Modifier.padding(bottom = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
          style = MaterialTheme.typography.bodyLarge)

        Step(0, isShown, R.drawable.ic_sign_notifications, stringResource(R.string.notifications), stringResource(R.string.setup_notifications_detail), hasNotifications) {
          Ask(::askForNotifications)
        }
        if (!hasStorage) Step(1, isShown, R.drawable.ic_sign_drive, stringResource(R.string.storage_permission), stringResource(R.string.storage_permission_detail), false) {
          Ask { askStorage.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE) }
        }
        Step(1, isShown, R.drawable.ic_sign_folder, stringResource(R.string.setup_folder), stringResource(R.string.setup_folder_detail, Folders.title(context, folder)), false) {
          FilledTonalButton(pickFolder) { Text(stringResource(R.string.choose)) }
        }
        if (Build.VERSION.SDK_INT >= 37) Step(2, isShown, R.drawable.ic_sign_network, stringResource(R.string.local_network), stringResource(R.string.setup_network_detail), hasNetwork) {
          Ask { askNetwork.launch(Manifest.permission.ACCESS_LOCAL_NETWORK) }
        }
        Step(3, isShown, R.drawable.ic_sign_battery, stringResource(R.string.setup_background), stringResource(R.string.setup_background_detail) + " " + stringResource(R.string.battery_how), isFree) { Ask { askForBackground(context) } }
        if (haptics.isAvailable) Step(4, isShown, R.drawable.ic_sign_haptics, stringResource(R.string.haptics), stringResource(R.string.setup_haptics_detail), false) {
          Toggle(prefs.haptics.isOn, ::setHaptics)
        }
        if (hasMaterialYou) Step(5, isShown, R.drawable.ic_sign_appearance, stringResource(R.string.material_you), stringResource(R.string.material_you_detail), false) { Toggle(true, ::setMaterialYou) }
      }
      Button(::finish, Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 16.dp).heightIn(min = 60.dp)) { Text(stringResource(R.string.continue_button), style = MaterialTheme.typography.titleMedium) }
      Acceptance(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 12.dp))
    }
  }
}

@Composable
private fun Ask(ask: () -> Unit) = if (isMaterial) Button(ask) { Text(stringResource(R.string.allow)) } else FilledTonalButton(ask) { Text(stringResource(R.string.allow)) }

@Composable
private fun SetupSwitch(title: String, isOn: Boolean, change: (Boolean) -> Unit) = Row(
  Modifier.fillMaxWidth().holdsCard().heightIn(min = 48.dp).toggleable(isOn, null, null, role = Role.Switch, onValueChange = change), Arrangement.SpaceBetween, Alignment.CenterVertically) {
  Text(title, Modifier.weight(1f), style = MaterialTheme.typography.labelLarge)
  Toggle(isOn, null, Modifier.slides(isOn, change))
}

/** A switch can be slid as well as touched. Without this, sliding it would push the card away that it's on. */
@Composable
private fun Modifier.slides(isOn: Boolean, change: (Boolean) -> Unit): Modifier {
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  val now by rememberUpdatedState(isOn)
  val set by rememberUpdatedState(change)
  return pointerInput(isMirrored) {
    var way = 0f
    detectHorizontalDragGestures({ way = 0f }, { if (abs(way) > 8.dp.toPx() && way > 0 != now) set(way > 0) }) { touch, distance ->
      touch.consume()
      way += if (isMirrored) -distance else distance
    }
  }
}

/** One permission. The cards come up one after the other, and a granted one turns its badge into a flower. */
@Composable
private fun Step(order: Int, isShown: Boolean, icon: Int, title: String, detail: String, isDone: Boolean, control: @Composable () -> Unit) {
  var isUp by remember { mutableStateOf(false) }
  LaunchedEffect(isShown) {
    if (!isShown) return@LaunchedEffect
    delay(60L * order)
    isUp = true
  }
  val rise by animateFloatAsState(if (isUp) 1f else 0f, spring(0.72f, 220f), label = "rise")
  val turn by animateFloatAsState(if (isDone) 180f else 0f, spring(0.55f, 120f), label = "turn")
  Row(
    Modifier.fillMaxWidth().graphicsLayer {
      alpha = rise.coerceIn(0f, 1f)
      translationY = (1 - rise) * 60.dp.toPx()
    }.clip(MaterialTheme.shapes.extraLarge).background(card).padding(16.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    Box(Modifier.size(48.dp), Alignment.Center) {
      Box(
        Modifier.size(48.dp).graphicsLayer { rotationZ = turn }.clip((if (isDone) MaterialShapes.Cookie9Sided else MaterialShapes.Circle).toShape())
          .background(if (isDone) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.primaryContainer))
      Icon(painterResource(icon), null, Modifier.size(24.dp), if (isDone) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onPrimaryContainer)
    }
    Column(Modifier.weight(1f)) {
      Text(title, style = MaterialTheme.typography.titleMedium)
      Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    }
    AnimatedContent(isDone, label = "done") { done ->
      if (done) Icon(painterResource(R.drawable.ic_check_circle), stringResource(R.string.allowed), Modifier.size(28.dp), LocalStatusColors.current.upload) else control()
    }
  }
}
