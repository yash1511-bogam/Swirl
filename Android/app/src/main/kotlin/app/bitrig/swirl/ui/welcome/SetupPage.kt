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
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.settings.askForBackground
import app.bitrig.swirl.ui.settings.isUnrestricted
import app.bitrig.swirl.ui.settings.openNotificationSettings
import app.bitrig.swirl.ui.settings.rememberNotificationsAllowed
import app.bitrig.swirl.ui.shell.rememberFolderPicker
import app.bitrig.swirl.ui.theme.LocalStatusColors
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

  Box(Modifier.fillMaxSize().background(canvas), Alignment.TopCenter) {
    Column(Modifier.widthIn(max = 620.dp).fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing)) {
      Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp), Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
        LayeredArrow(96.dp, Modifier.padding(top = 28.dp).onGloballyPositioned { arrowPlaced(it.boundsInRoot()) }.graphicsLayer { alpha = if (isShown) 1f else 0f })
        Text(stringResource(R.string.welcome), Modifier.padding(top = 8.dp).semantics { heading() }, style = MaterialTheme.typography.headlineMediumEmphasized, textAlign = TextAlign.Center)
        Text(
          stringResource(R.string.setup_detail), Modifier.padding(bottom = 14.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
          style = MaterialTheme.typography.bodyLarge)

        Step(0, isShown, R.drawable.ic_notifications_active, stringResource(R.string.notifications), stringResource(R.string.setup_notifications_detail), hasNotifications) {
          Ask { if (Build.VERSION.SDK_INT >= 33) askNotifications.launch(Manifest.permission.POST_NOTIFICATIONS) else openNotificationSettings(context) }
        }
        if (!hasStorage) Step(1, isShown, R.drawable.ic_hard_drive, stringResource(R.string.storage_permission), stringResource(R.string.storage_permission_detail), false) {
          Ask { askStorage.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE) }
        }
        val folder = settings.downloadFolderPath.ifEmpty { remember { Folders.usual(context).path } }
        Step(1, isShown, R.drawable.ic_folder, stringResource(R.string.setup_folder), stringResource(R.string.setup_folder_detail, Folders.title(context, folder)), false) {
          FilledTonalButton({
            haptics.click()
            pickFolder()
          }) { Text(stringResource(R.string.choose)) }
        }
        if (Build.VERSION.SDK_INT >= 37) Step(2, isShown, R.drawable.ic_wifi, stringResource(R.string.local_network), stringResource(R.string.setup_network_detail), hasNetwork) {
          Ask { askNetwork.launch(Manifest.permission.ACCESS_LOCAL_NETWORK) }
        }
        Step(3, isShown, R.drawable.ic_battery, stringResource(R.string.setup_background), stringResource(R.string.setup_background_detail), isFree) { Ask { askForBackground(context) } }
        Step(4, isShown, R.drawable.ic_vibration, stringResource(R.string.haptics), stringResource(R.string.setup_haptics_detail), false) {
          Switch(prefs.haptics, {
            app.swirl.prefs.update { copy(haptics = it) }
            if (it) haptics.success()
          })
        }
        Text(stringResource(R.string.no_analytics), Modifier.padding(vertical = 14.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
      }
      Button({
        haptics.success()
        // Android before 17 doesn't ask, and it's part of how transfers normally work.
        if (!settings.localNetworkRequested && hasNetwork) app.settings.set("localNetworkRequested" to true)
        app.swirl.prefs.update { copy(hasFinishedSetup = true) }
      }, Modifier.fillMaxWidth().padding(20.dp).heightIn(min = 60.dp)) { Text(stringResource(R.string.continue_button), style = MaterialTheme.typography.titleMedium) }
    }
  }
}

@Composable
private fun Ask(ask: () -> Unit) {
  val haptics = LocalHaptics.current
  Button({
    haptics.click()
    ask()
  }) { Text(stringResource(R.string.allow)) }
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
    Arrangement.spacedBy(14.dp), Alignment.CenterVertically,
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
