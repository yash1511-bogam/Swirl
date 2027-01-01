package app.bitrig.swirl.ui.settings

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.HeatRule
import app.bitrig.swirl.engine.MobileDataRule
import app.bitrig.swirl.engine.MobileDataUse
import app.bitrig.swirl.engine.RunConditions
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.feeds.TextRow
import app.bitrig.swirl.ui.feeds.durationWords
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import kotlin.math.roundToInt

// The conditions on the Network & Battery page: which Wi-Fi networks, how much mobile data, roaming, charging, the battery, heat and
// whether the screen is on. Kotlin only measures the device (service/Conditions.kt); the engine decides with these, as everywhere.

private val batteryChoices = listOf<Double?>(null, 0.1, 0.2, 0.3, 0.5)
private val idleChoices = listOf<Int?>(null, 60, 5 * 60, 15 * 60, 30 * 60, 3_600)
private const val GIGABYTE = 1_000_000_000L

/** This phone's own conditions, together, as one group, also while a server is shown: they're about this phone's network and battery. */
@Composable
fun ConditionGroups(app: AppModel) {
  // Until this phone's engine has said what it has, nothing is shown, so that nothing is changed on a guess.
  val own = ownSettings(app) ?: return
  val counted = ownStatistics(app).mobileData
  val queue = app.swirl.queue
  ConditionRows(app, own.queue.conditions, "queue/wifi", counted, isHere = true) { change -> queue.changeHere { copy(conditions = this.conditions.change()) } }
}

/** The conditions of the server that's shown, on its Queue page: what holds back the transfers there, which its system measures. */
fun LazyListScope.serverConditionItems(app: AppModel) {
  item("server conditions") { ServerConditionGroups(app) }
}

@Composable
private fun ServerConditionGroups(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val shown by app.transfers.state.collectAsStateWithLifecycle()
  val name = app.swirl.remote.chosenServer?.name.orEmpty()
  ServerSettings(app) {
    ConditionRows(app, settings.queue.conditions, "queue/serverWifi", shown.statistics.mobileData, isHere = false, stringResource(R.string.remote_conditions_note, name)) { change ->
      app.swirl.queue.change { copy(conditions = this.conditions.change()) }
    }
  }
}

/**
 * Every condition as one group, and mobile data as another. This phone's have roaming and the screen; a server's, which a Mac or Swirl Server
 * measures, never roam, and "nobody uses it" is its keyboard and mouse.
 */
@Composable
private fun ConditionRows(
  app: AppModel, conditions: RunConditions, wifiPage: String, counted: MobileDataUse?, isHere: Boolean, footer: String? = null,
  set: (RunConditions.() -> RunConditions) -> Unit,
) {
  val mayChange = isHere || mayChangeSettings(app)
  Column(Modifier.readable(), Arrangement.spacedBy(16.dp)) {
    Group(title = stringResource(R.string.conditions), footer = listOfNotNull(footer, stringResource(R.string.cond_note)).joinToString("\n\n")) {
      row {
        val detail = if (conditions.onlyNetworks.isEmpty() && conditions.avoidedNetworks.isEmpty()) stringResource(R.string.cond_wifi_any)
        else stringResource(R.string.cond_wifi_counts, conditions.onlyNetworks.size, conditions.avoidedNetworks.size)
        LinkRow(stringResource(R.string.cond_wifi), detail, R.drawable.ic_wifi) { app.open(wifiPage) }
      }
      if (isHere) row {
        SwitchRow(stringResource(R.string.cond_roaming), conditions.allowsRoaming, stringResource(R.string.cond_roaming_detail), R.drawable.ic_phone) { on -> set { copy(allowsRoaming = on) } }
      }
      row { SwitchRow(stringResource(R.string.cond_charging), conditions.onlyWhileCharging, icon = R.drawable.ic_bolt) { on -> set { copy(onlyWhileCharging = on) } } }
      row {
        val off = stringResource(R.string.off)
        ChoiceRow(
          stringResource(R.string.low_battery), batteryChoices, conditions.minimumBattery?.let { level -> batteryChoices.minByOrNull { kotlin.math.abs((it ?: 9.0) - level) } },
          { level -> level?.let { (it * 100).roundToInt() }?.let { pluralStringResource(R.plurals.cond_below_percent, it, it) } ?: off }, icon = R.drawable.ic_battery,
        ) { level -> set { copy(minimumBattery = level) } }
      }
      row {
        ChoiceRow(stringResource(R.string.cond_heat), listOf(HeatRule.serious, HeatRule.critical, HeatRule.never), conditions.heat, {
          stringResource(
            when (it) {
              HeatRule.serious -> R.string.cond_heat_serious
              HeatRule.critical -> R.string.cond_heat_critical
              HeatRule.never -> R.string.never
            })
        }, stringResource(R.string.cond_heat_note).takeIf { isHere }, R.drawable.ic_warning) { heat -> set { copy(heat = heat) } }
      }
      row {
        val off = stringResource(R.string.off)
        val choices = if (conditions.idleSeconds == null || conditions.idleSeconds in idleChoices) idleChoices else (idleChoices + conditions.idleSeconds).sortedBy { it ?: -1 }
        ChoiceRow(stringResource(if (isHere) R.string.cond_idle else R.string.cond_idle_server), choices, conditions.idleSeconds, { seconds ->
          seconds?.let { stringResource(R.string.cond_idle_after, durationWords(it.toDouble())) } ?: off
        }, icon = R.drawable.ic_brightness) { seconds -> set { copy(idleSeconds = seconds) } }
      }
    }
    // The data counted is of the same device as the conditions, and "Reset" resets that one.
    MobileDataGroup(app, conditions.mobileData, counted, isHere, mayChange) { rule -> set { copy(mobileData = rule) } }
  }
}

/** Mobile data: allowed, never, or up to a monthly limit, with what this month's data plan has used so far. */
@Composable
private fun MobileDataGroup(app: AppModel, rule: MobileDataRule, use: MobileDataUse?, isHere: Boolean, mayChange: Boolean, change: (MobileDataRule) -> Unit) {
  val haptics = LocalHaptics.current
  val kinds = MobileDataRule.Kind.entries
  Group(title = stringResource(R.string.cond_mobile_title), footer = stringResource(if (isHere) R.string.cond_mobile_note else R.string.remote_mobile_note)) {
    row {
      ChoiceRow(stringResource(R.string.cond_mobile_title), kinds, rule.kind, {
        stringResource(
          when (it) {
            MobileDataRule.Kind.allowed -> R.string.allowed
            MobileDataRule.Kind.never -> R.string.never
            MobileDataRule.Kind.limited -> R.string.cond_mobile_limited
          })
      }, icon = R.drawable.ic_sign_network) { kind ->
        change(
          when (kind) {
            MobileDataRule.Kind.limited -> MobileDataRule(kind, rule.bytes ?: 5 * GIGABYTE, rule.resetDay ?: 1)
            else -> MobileDataRule(kind)
          })
      }
    }
    if (rule.kind == MobileDataRule.Kind.limited) {
      val gigabytes = ((rule.bytes ?: 0L) / GIGABYTE.toDouble()).roundToInt().coerceIn(1, 100_000)
      row { StepperRow(stringResource(R.string.cond_monthly_limit), gigabytes, 1..100_000, unit = stringResource(R.string.unit_gb)) { change(rule.copy(bytes = limitBytes(it.toDouble()))) } }
      row { StepperRow(stringResource(R.string.cond_reset_day), (rule.resetDay ?: 1).coerceIn(1, 31), 1..31, isGrouped = false) { change(rule.copy(resetDay = it)) } }
    }
    use?.let { counted ->
      row {
        val limit = counted.limit ?: rule.bytes.takeIf { rule.kind == MobileDataRule.Kind.limited }
        val part = limit?.takeIf { it > 0 }?.let { (counted.used.toDouble() / it).coerceIn(0.0, 1.0) }
        Row(
          if (limit != null) stringResource(R.string.cond_used_of, Format.bytes(counted.used), Format.bytes(limit)) else stringResource(R.string.cond_used, Format.bytes(counted.used)),
          detail = counted.resets.takeIf { it > 0 }?.let { Format.day(it) }, icon = R.drawable.ic_chart,
          below = if (part == null) null else {
            { Bar(part, if (part >= 1.0) LocalStatusColors.current.error else MaterialTheme.colorScheme.primary, Modifier.fillMaxWidth().padding(top = 8.dp)) }
          },
        )
      }
      if (counted.used > 0) row {
        Row(stringResource(R.string.cond_reset_count), Modifier.clickable(mayChange, role = Role.Button) {
          haptics.select()
          if (isHere) app.swirl.queue.resetMobileDataHere() else app.swirl.queue.resetMobileData()
        }, icon = R.drawable.ic_refresh, isEnabled = mayChange)
      }
    }
  }
}

// Wi-Fi networks

/** Whether Android tells Swirl the Wi-Fi's name: it needs the location, and the location on. */
private fun maySeeNetworkName(context: Context) =
  ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED

private fun locationIsOn(context: Context) = context.getSystemService(LocationManager::class.java)?.isLocationEnabled != false

private fun isOnWifi(context: Context): Boolean {
  val manager = context.getSystemService(ConnectivityManager::class.java) ?: return false
  return manager.getNetworkCapabilities(manager.activeNetwork)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
}

/**
 * The Wi-Fi networks that transfers only run on, or never run on, by name. Android tells an app the Wi-Fi's name only while the app may know
 * the location, so that's asked for here, once a name is added, with why first, and the page says what happens without it.
 */
@Composable
fun WifiNetworksPage(app: AppModel, back: () -> Unit) {
  val context = LocalContext.current
  // This phone's own networks, also while a server is shown: they're the ones it's in.
  val rules = ownSettings(app)?.queue?.conditions ?: RunConditions()
  val watcher = remember { Background.conditions(context) }
  val current by watcher.wifiName.collectAsStateWithLifecycle()
  var mayKnow by remember { mutableStateOf(maySeeNetworkName(context)) }
  var isLocationOn by remember { mutableStateOf(locationIsOn(context)) }
  var wasAsked by rememberSaveable { mutableStateOf(false) }
  var explains by remember { mutableStateOf(false) }
  LifecycleResumeEffect(Unit) {
    // Back from Android's settings, where it may have been allowed.
    val now = maySeeNetworkName(context)
    if (now && !mayKnow) watcher.lookAgain()
    mayKnow = now
    isLocationOn = locationIsOn(context)
    onPauseOrDispose {}
  }
  val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
    wasAsked = true
    mayKnow = granted[Manifest.permission.ACCESS_FINE_LOCATION] == true || maySeeNetworkName(context)
    // Android only says the name with the next change of the network, unless it's asked again.
    if (mayKnow) watcher.lookAgain()
  }
  fun change(edit: RunConditions.() -> RunConditions) = app.swirl.queue.changeHere { copy(conditions = this.conditions.edit()) }
  fun added() {
    // Only now does it matter what the Wi-Fi is called, so only now is the person asked, with why first.
    if (!mayKnow && !wasAsked) explains = true
  }
  ListPage(stringResource(R.string.cond_wifi), back) {
    item("only") {
      NetworkGroup(stringResource(R.string.wifi_only), stringResource(R.string.wifi_only_note), rules.onlyNetworks, current) { list ->
        change { copy(onlyNetworks = list) }
        if (list.size > rules.onlyNetworks.size) added()
      }
    }
    item("never") {
      NetworkGroup(stringResource(R.string.wifi_never), null, rules.avoidedNetworks, current) { list ->
        change { copy(avoidedNetworks = list) }
        if (list.size > rules.avoidedNetworks.size) added()
      }
    }
    if (rules.onlyNetworks.isNotEmpty() || rules.avoidedNetworks.isNotEmpty()) item("access") {
      Group(Modifier.readable(), footer = stringResource(R.string.wifi_access_note)) {
        when {
          !mayKnow && !wasAsked -> row {
            Row(stringResource(R.string.wifi_allow), icon = R.drawable.ic_wifi) {
              Button({ explains = true }) { Text(stringResource(R.string.allow)) }
            }
          }
          !mayKnow -> {
            row { Note(stringResource(R.string.wifi_denied), Modifier.padding(vertical = 12.dp), isWarning = true) }
            row { LinkRow(stringResource(R.string.open_settings), icon = R.drawable.ic_settings, isOutside = true) { openAppSettings(context) } }
          }
          !isLocationOn -> {
            row { Note(stringResource(R.string.wifi_location_off), Modifier.padding(vertical = 12.dp), isWarning = true) }
            row { LinkRow(stringResource(R.string.open_settings), icon = R.drawable.ic_settings, isOutside = true) { Folders.start(context, Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)) } }
          }
          current != null -> row { InfoRow(stringResource(R.string.wifi_current), current.orEmpty(), icon = R.drawable.ic_wifi) }
          isOnWifi(context) -> row {
            Note(stringResource(R.string.wifi_unknown), Modifier.padding(vertical = 12.dp))
          }
        }
      }
    }
  }
  if (explains) AlertDialog(
    { explains = false },
    {
      TextButton({
        explains = false
        ask.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
      }) { Text(stringResource(R.string.allow)) }
    },
    dismissButton = {
      TextButton({
        explains = false
        wasAsked = true
      }) { Text(stringResource(R.string.not_now)) }
    },
    title = { Text(stringResource(R.string.wifi_ask_title)) }, text = { Text(stringResource(R.string.wifi_access_note)) })
}

private fun openAppSettings(context: Context) = Folders.start(context, Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, "package:${context.packageName}".toUri()))

/**
 * The Wi-Fi networks of the server that's shown, on a page of their own: "queue/serverWifi". Their names are typed, since this phone
 * doesn't know which networks the server is in, and whether it can tell their names is the server's system's to say.
 */
@Composable
fun ServerWifiPage(app: AppModel, back: () -> Unit) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val rules = settings.queue.conditions
  val mayChange = mayChangeSettings(app)
  val whose = whoseSettingsWords(app, mayChange)
  fun change(edit: RunConditions.() -> RunConditions) = app.swirl.queue.change { copy(conditions = this.conditions.edit()) }
  ListPage(stringResource(R.string.cond_wifi), back) {
    serverSettingsNote(whose)
    item("only") {
      NetworkGroup(stringResource(R.string.wifi_only), stringResource(R.string.wifi_only_note), rules.onlyNetworks, null, mayChange) { list -> change { copy(onlyNetworks = list) } }
    }
    item("never") {
      NetworkGroup(stringResource(R.string.wifi_never), stringResource(R.string.remote_wifi_note), rules.avoidedNetworks, null, mayChange) { list ->
        change { copy(avoidedNetworks = list) }
      }
    }
  }
}

/** Names in a list, each with a way to remove it, and a field and the current Wi-Fi to add one. */
@Composable
private fun NetworkGroup(title: String, footer: String?, names: List<String>, current: String?, mayChange: Boolean = true, change: (List<String>) -> Unit) {
  val haptics = LocalHaptics.current
  var typed by rememberSaveable { mutableStateOf("") }
  fun add(name: String) {
    val list = withNetwork(names, name) ?: run {
      haptics.failure()
      return
    }
    haptics.success()
    change(list)
    typed = ""
  }
  Group(Modifier.readable(), title, footer) {
    names.forEach { name ->
      row {
        val remove = stringResource(R.string.wifi_remove, name)
        Row(name, Modifier.semantics { if (mayChange) customActions = listOf(CustomAccessibilityAction(remove) { change(names - name); true }) }, icon = R.drawable.ic_wifi) {
          ActionIcon(R.drawable.ic_remove, remove, isEnabled = mayChange, color = MaterialTheme.colorScheme.error) {
            haptics.select()
            change(names - name)
          }
        }
      }
    }
    if (mayChange) row {
      Column {
        TextRow(stringResource(R.string.wifi_name), typed, { typed = it.take(64) }, "", KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done))
        if (networkName(typed).isNotEmpty()) OutlinedButton({ add(typed) }, Modifier.padding(start = 16.dp, bottom = 8.dp), enabled = names.size < MOST_NETWORKS) { Text(stringResource(R.string.add)) }
      }
    }
    if (current != null && names.none { it.equals(current, ignoreCase = true) }) row {
      LinkRow(stringResource(R.string.wifi_add_current, current), icon = R.drawable.ic_add, isEnabled = names.size < MOST_NETWORKS) { add(current) }
    }
  }
}
