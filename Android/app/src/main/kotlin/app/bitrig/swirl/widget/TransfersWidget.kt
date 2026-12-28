package app.bitrig.swirl.widget

import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.annotation.DrawableRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.GlanceTheme
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalContext
import androidx.glance.LocalSize
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.LinearProgressIndicator
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.actionSendBroadcast
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.components.CircleIconButton
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxHeight
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.size
import androidx.glance.layout.width
import androidx.glance.material3.ColorProviders
import androidx.glance.semantics.contentDescription
import androidx.glance.semantics.semantics
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.service.Command
import app.bitrig.swirl.service.CommandReceiver
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.ui.Actions
import app.bitrig.swirl.ui.theme.appleDark
import app.bitrig.swirl.ui.theme.appleLight

/** Speeds, progress and controls on the home screen, in as much detail as there's room for. */
class TransfersWidget : GlanceAppWidget() {
  private companion object {
    val small = DpSize(110.dp, 100.dp)
    val smallTall = DpSize(110.dp, 140.dp)
    // Each is as tall as what's in it: a transfer with its button takes 46, and what's around the transfers of the large ones 166.
    val wide = DpSize(250.dp, 100.dp)
    val wideMedium = DpSize(250.dp, 122.dp)
    val wideTall = DpSize(250.dp, 170.dp)
    val large = DpSize(250.dp, 258.dp)
    val tall = DpSize(250.dp, 304.dp)
    val tallest = DpSize(250.dp, 350.dp)
  }

  override val sizeMode = SizeMode.Responsive(setOf(small, smallTall, wide, wideMedium, wideTall, large, tall, tallest))
  override val previewSizeMode = SizeMode.Responsive(setOf(small, smallTall, wide, wideMedium, wideTall, large, tall, tallest))

  override suspend fun provideGlance(context: Context, id: GlanceId) {
    Format.use(context)
    val state = Widgets.read(context)?.now()
    provideContent { WidgetTheme(context) { Content(state) } }
  }

  override suspend fun providePreview(context: Context, widgetCategory: Int) {
    Format.use(context)
    provideContent { WidgetTheme(context) { Content(WidgetState.sample) } }
  }

  @Composable
  private fun Content(state: WidgetState?) {
    val size = LocalSize.current
    val open = actionStartActivity(Intent(LocalContext.current, MainActivity::class.java).setAction(Intent.ACTION_MAIN))
    Box(GlanceModifier.fillMaxSize().background(widgetBack()).rounded().clickable(open).padding(if (LocalIsMaterialWidget.current) 12.dp else 14.dp)) {
      when {
        state == null -> Nothing()
        size.width < wide.width -> Small(state, size.height >= smallTall.height)
        size.height < large.height -> Wide(state, if (size.height < wideTall.height) 2 else 3, size.height < wideMedium.height)
        else -> Large(state, if (size.height < tall.height) 2 else if (size.height < tallest.height) 3 else 4)
      }
    }
  }
}

private val LocalIsMaterialWidget = staticCompositionLocalOf { false }

/** The look from the iPhone, with its accent on the buttons. */
private val swirlColors = ColorProviders(
  appleLight.copy(background = Color.White, secondaryContainer = Color(0xFFDCECFF), onSecondaryContainer = appleLight.primary, tertiary = Color(0xFF34C759), onSurfaceVariant = Color(0xFF8A8A8E), outline = Color(0xFF8E8E93)),
  appleDark.copy(background = Color(0xFF1B1C1F), secondaryContainer = Color(0xFF16324B), onSecondaryContainer = appleDark.primary, tertiary = Color(0xFF30D158), onSurfaceVariant = Color(0xFF98989F), outline = Color(0xFF8E8E93)))

/** Widgets follow what's chosen in the app's appearance settings. */
@Composable
private fun WidgetTheme(context: Context, content: @Composable () -> Unit) {
  val isMaterial = Swirl.get(context).prefs.values.usesMaterialYou
  CompositionLocalProvider(LocalIsMaterialWidget provides isMaterial) { if (isMaterial) GlanceTheme(content = content) else GlanceTheme(swirlColors, content) }
}

@Composable
private fun widgetBack() = if (LocalIsMaterialWidget.current) GlanceTheme.colors.widgetBackground else GlanceTheme.colors.background

/** Rounded like the system's own widgets, from the first version that has a say in it. */
private fun GlanceModifier.rounded() = if (Build.VERSION.SDK_INT >= 31) cornerRadius(android.R.dimen.system_app_widget_background_radius) else this

@Composable
private fun word(id: Int, vararg values: Any): String = Languages.wrap(LocalContext.current).getString(id, *values)

@Composable
private fun words(id: Int, count: Int, vararg values: Any): String = Languages.wrap(LocalContext.current).resources.getQuantityString(id, count, *values)

@Composable
private fun Words(text: String, modifier: GlanceModifier = GlanceModifier, size: TextUnit = 12.sp, weight: FontWeight = FontWeight.Normal, color: ColorProvider = GlanceTheme.colors.onSurface) =
  Text(text, modifier, TextStyle(color, size, weight), maxLines = 1)

@Composable
private fun Nothing() = Column(GlanceModifier.fillMaxSize(), Alignment.CenterVertically, Alignment.CenterHorizontally) {
  Image(ImageProvider(R.drawable.ic_arrows), null, GlanceModifier.size(44.dp))
  Spacer(GlanceModifier.height(8.dp))
  Text(word(R.string.open_to_see), style = TextStyle(GlanceTheme.colors.onSurfaceVariant, 13.sp, textAlign = androidx.glance.text.TextAlign.Center))
}

@Composable
private fun Header(isSlow: Boolean, modifier: GlanceModifier = GlanceModifier, isLow: Boolean = false) = Row(modifier, verticalAlignment = Alignment.CenterVertically) {
  if (LocalIsMaterialWidget.current) {
    Image(ImageProvider(R.drawable.ic_arrows), null, GlanceModifier.size(20.dp))
    Spacer(GlanceModifier.width(6.dp))
    Words("Swirl", size = 14.sp, weight = FontWeight.Bold)
  } else Box(GlanceModifier.size(if (isLow) 26.dp else 34.dp).cornerRadius(if (isLow) 7.dp else 9.dp).background(Color(0xFF17181B)), Alignment.Center) { Image(ImageProvider(R.drawable.ic_arrows), "Swirl", GlanceModifier.size(if (isLow) 20.dp else 26.dp)) }
  if (isSlow) {
    Spacer(GlanceModifier.width(6.dp))
    Image(ImageProvider(R.drawable.ic_turtle_fill), word(R.string.alternative_on), GlanceModifier.size(16.dp), colorFilter = ColorFilter.tint(GlanceTheme.colors.primary))
  }
}

@Composable
private fun Speed(@DrawableRes icon: Int, label: String, rate: Double, size: TextUnit) = Row(
  GlanceModifier.semantics { contentDescription = "$label ${Format.rate(rate, Format.zeroRate)}" }, verticalAlignment = Alignment.CenterVertically,
) {
  Image(ImageProvider(icon), null, GlanceModifier.size(16.dp), colorFilter = ColorFilter.tint(if (icon == R.drawable.ic_arrow_down) GlanceTheme.colors.primary else GlanceTheme.colors.tertiary))
  Spacer(GlanceModifier.width(3.dp))
  Words(Format.rate(rate, Format.zeroRate), size = size, weight = FontWeight.Bold)
}

@Composable
private fun Line(progress: Double, isPaused: Boolean = false, isComplete: Boolean = false) = LinearProgressIndicator(
  progress.toFloat(), GlanceModifier.fillMaxWidth().height(5.dp).cornerRadius(3.dp), if (isPaused) GlanceTheme.colors.outline else if (isComplete) GlanceTheme.colors.tertiary else GlanceTheme.colors.primary, GlanceTheme.colors.surfaceVariant)

@Composable
private fun Small(state: WidgetState, hasCounts: Boolean) = Column(GlanceModifier.fillMaxSize()) {
  Header(state.isSlow, isLow = !hasCounts)
  Spacer(GlanceModifier.defaultWeight())
  Speed(R.drawable.ic_arrow_down, word(R.string.download_speed), state.download, 18.sp)
  Speed(R.drawable.ic_arrow_up, word(R.string.upload_speed), state.upload, 14.sp)
  Spacer(GlanceModifier.defaultWeight())
  state.progress?.let {
    Line(it)
    if (hasCounts) Spacer(GlanceModifier.height(4.dp))
  }
  if (hasCounts) Words(words(R.plurals.active_done, state.active, state.active, state.completed), size = 11.sp, color = GlanceTheme.colors.onSurfaceVariant)
}

/** @param isLow Without room for a button beside each transfer. There's one for all of them then. */
@Composable
private fun Wide(state: WidgetState, room: Int, isLow: Boolean) = Row(GlanceModifier.fillMaxSize(), verticalAlignment = Alignment.CenterVertically) {
  Column(GlanceModifier.width(112.dp).fillMaxHeight()) {
    Header(state.isSlow, isLow = isLow)
    Spacer(GlanceModifier.defaultWeight())
    Speed(R.drawable.ic_arrow_down, word(R.string.download_speed), state.download, 17.sp)
    Speed(R.drawable.ic_arrow_up, word(R.string.upload_speed), state.upload, 14.sp)
    Spacer(GlanceModifier.defaultWeight())
    // Where it's taller, the counts fill the room below the speeds.
    if (room > 2) listOf(R.string.downloading to state.downloading, R.string.seeding to state.seeding, R.string.paused to state.paused).forEach { (title, count) ->
      Row(GlanceModifier.fillMaxWidth().padding(top = 4.dp)) {
        Words(word(title), GlanceModifier.defaultWeight(), 12.sp, color = GlanceTheme.colors.onSurfaceVariant)
        Words(Format.number(count), size = 12.sp, weight = FontWeight.Bold)
      }
    } else if (!isLow) Words(words(R.plurals.count_active, state.active, state.active), size = 11.sp, color = GlanceTheme.colors.onSurfaceVariant)
  }
  Spacer(GlanceModifier.width(12.dp))
  Column(GlanceModifier.defaultWeight().fillMaxHeight(), Alignment.CenterVertically) {
    val rows = state.transfers.filter { !it.isComplete || room > 2 }.take(room)
    if (rows.isEmpty()) Words(word(R.string.nothing_downloading), size = 14.sp, color = GlanceTheme.colors.onSurfaceVariant)
    rows.forEach { TransferRow(it, hasButton = !isLow) }
  }
  if (isLow && state.transfers.any { !it.isComplete }) {
    val isRunning = state.transfers.any { !it.isComplete && !it.isPaused }
    Spacer(GlanceModifier.width(10.dp))
    CircleIconButton(
      ImageProvider(if (isRunning) R.drawable.ic_pause else R.drawable.ic_play), word(if (isRunning) R.string.pause_all else R.string.resume_all),
      actionSendBroadcast(CommandReceiver.plain(LocalContext.current, if (isRunning) Command.PauseAll else Command.ResumeAll)), GlanceModifier.size(48.dp),
      backgroundColor = GlanceTheme.colors.secondaryContainer, contentColor = GlanceTheme.colors.onSecondaryContainer)
  }
}

@Composable
private fun TransferRow(row: WidgetState.Row, hasButton: Boolean = true) {
  val context = LocalContext.current
  Row(
    GlanceModifier.fillMaxWidth().padding(vertical = 3.dp).clickable(actionStartActivity(Intent(context, MainActivity::class.java).setAction(if (row.isMedia) Actions.SHOW_MEDIA else Actions.SHOW_TRANSFER).putExtra(Actions.ID, row.id))),
    verticalAlignment = Alignment.CenterVertically,
  ) {
    Column(GlanceModifier.defaultWeight()) {
      Row(GlanceModifier.fillMaxWidth()) {
        Words(row.name, GlanceModifier.defaultWeight(), 13.sp, FontWeight.Medium)
        val detail = when {
          // The bar says as much, and the name needs what little room there is.
          !hasButton -> null
          row.isPaused -> word(R.string.paused)
          row.isConverting -> word(R.string.converting)
          row.isUnknown -> "—"
          row.isComplete -> if (row.upload >= 1) "↑ " + Format.rate(row.upload) else word(R.string.done)
          row.eta != null -> Format.percent(row.progress) + " · " + Format.eta(row.eta, 1)
          else -> Format.percent(row.progress)
        }
        if (detail != null) {
          Spacer(GlanceModifier.width(6.dp))
          Words(detail, size = 11.sp, color = GlanceTheme.colors.onSurfaceVariant)
        }
      }
      Spacer(GlanceModifier.height(5.dp))
      Line(row.progress, row.isPaused, row.isComplete)
    }
    if (hasButton && !row.isComplete) {
      Spacer(GlanceModifier.width(8.dp))
      CircleIconButton(
        ImageProvider(if (row.isPaused) R.drawable.ic_play else R.drawable.ic_pause), word(if (row.isPaused) R.string.resume_named else R.string.pause_named, row.name),
        actionSendBroadcast(CommandReceiver.plain(context, command(row), row.id)), GlanceModifier.size(40.dp),
        backgroundColor = GlanceTheme.colors.secondaryContainer, contentColor = GlanceTheme.colors.onSecondaryContainer)
    }
  }
}

private fun command(row: WidgetState.Row) = if (row.isMedia) { if (row.isPaused) Command.ResumeMedia else Command.PauseMedia } else if (row.isPaused) Command.Resume else Command.Pause

@Composable
private fun Large(state: WidgetState, room: Int) = Column(GlanceModifier.fillMaxSize()) {
  Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
    Header(state.isSlow, GlanceModifier.defaultWeight())
    Speed(R.drawable.ic_arrow_down, word(R.string.download_speed), state.download, 14.sp)
    Spacer(GlanceModifier.width(10.dp))
    Speed(R.drawable.ic_arrow_up, word(R.string.upload_speed), state.upload, 14.sp)
  }
  Spacer(GlanceModifier.height(10.dp))
  Row(GlanceModifier.fillMaxWidth()) {
    listOf(R.string.downloading to state.downloading, R.string.seeding to state.seeding, R.string.queued to state.queued, R.string.paused to state.paused).forEach { (title, count) ->
      Column(GlanceModifier.defaultWeight()) {
        Words(Format.number(count), size = 18.sp, weight = FontWeight.Bold)
        Words(word(title), size = 11.sp, color = GlanceTheme.colors.onSurfaceVariant)
      }
    }
  }
  Spacer(GlanceModifier.height(8.dp))
  Column(GlanceModifier.defaultWeight().fillMaxWidth()) {
    val rows = state.transfers.filter { !it.isComplete || it.upload >= 1 }.take(room)
    if (rows.isEmpty()) Words(word(R.string.no_active), size = 14.sp, color = GlanceTheme.colors.onSurfaceVariant)
    rows.forEachIndexed { index, row ->
      // What's left over is shared between them, rather than lying above or below them.
      if (index > 0) Spacer(GlanceModifier.defaultWeight())
      TransferRow(row)
    }
    // There's only room for what finished when little else is going on.
    if (rows.size < room - 1) state.finished.take(2).forEach { name ->
      Row(GlanceModifier.padding(top = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Image(ImageProvider(R.drawable.ic_check_circle), word(R.string.completed), GlanceModifier.size(16.dp), colorFilter = ColorFilter.tint(GlanceTheme.colors.tertiary))
        Spacer(GlanceModifier.width(6.dp))
        Words(name, size = 13.sp, color = GlanceTheme.colors.onSurfaceVariant)
      }
    }
  }
  Spacer(GlanceModifier.height(6.dp))
  Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
    Pill(R.drawable.ic_pause, word(R.string.pause_all), Command.PauseAll, GlanceModifier.defaultWeight())
    Spacer(GlanceModifier.width(8.dp))
    Pill(R.drawable.ic_play, word(R.string.resume_all), Command.ResumeAll, GlanceModifier.defaultWeight())
    Spacer(GlanceModifier.width(8.dp))
    SlowButton(state.isSlow)
  }
}

@Composable
private fun Pill(@DrawableRes icon: Int, title: String, command: Command, modifier: GlanceModifier) = Row(
  modifier.height(44.dp).cornerRadius(22.dp).background(GlanceTheme.colors.secondaryContainer).clickable(actionSendBroadcast(CommandReceiver.plain(LocalContext.current, command))).padding(horizontal = 10.dp),
  Alignment.CenterHorizontally, Alignment.CenterVertically,
) {
  Image(ImageProvider(icon), null, GlanceModifier.size(20.dp), colorFilter = ColorFilter.tint(GlanceTheme.colors.onSecondaryContainer))
  Spacer(GlanceModifier.width(6.dp))
  Words(title, size = 13.sp, weight = FontWeight.Medium, color = GlanceTheme.colors.onSecondaryContainer)
}

@Composable
private fun SlowButton(isOn: Boolean) = CircleIconButton(
  ImageProvider(if (isOn) R.drawable.ic_turtle_fill else R.drawable.ic_turtle), word(R.string.alternative_speeds), actionSendBroadcast(CommandReceiver.plain(LocalContext.current, Command.ToggleSlow)),
  GlanceModifier.size(44.dp), backgroundColor = if (isOn) GlanceTheme.colors.primary else GlanceTheme.colors.secondaryContainer,
  contentColor = if (isOn) GlanceTheme.colors.onPrimary else GlanceTheme.colors.onSecondaryContainer)

class TransfersWidgetReceiver : GlanceAppWidgetReceiver() {
  override val glanceAppWidget = TransfersWidget()
}

/** One button for the alternative speeds. */
class SlowWidget : GlanceAppWidget() {
  override val sizeMode = SizeMode.Single

  override suspend fun provideGlance(context: Context, id: GlanceId) {
    val isSlow = Widgets.read(context)?.isSlow == true
    provideContent { WidgetTheme(context) { Content(isSlow) } }
  }

  override suspend fun providePreview(context: Context, widgetCategory: Int) = provideContent { WidgetTheme(context) { Content(true) } }

  @Composable
  private fun Content(isSlow: Boolean) {
    val text = if (isSlow) GlanceTheme.colors.onPrimary else GlanceTheme.colors.onSurface
    Column(
      GlanceModifier.fillMaxSize().background(if (isSlow) GlanceTheme.colors.primary else widgetBack()).rounded()
        .clickable(actionSendBroadcast(CommandReceiver.plain(LocalContext.current, Command.ToggleSlow))).padding(6.dp),
      Alignment.CenterVertically, Alignment.CenterHorizontally,
    ) {
      Image(ImageProvider(if (isSlow) R.drawable.ic_turtle_fill else R.drawable.ic_turtle), word(R.string.alternative_speeds), GlanceModifier.size(30.dp), colorFilter = ColorFilter.tint(text))
      Words(word(if (isSlow) R.string.on else R.string.off), size = 12.sp, weight = FontWeight.Medium, color = text)
    }
  }
}

class SlowWidgetReceiver : GlanceAppWidgetReceiver() {
  override val glanceAppWidget = SlowWidget()
}
