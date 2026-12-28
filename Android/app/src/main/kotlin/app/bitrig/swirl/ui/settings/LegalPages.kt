package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withLink
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.system.Legal
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.Handle
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.sheetPlace
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

@Composable
private fun rememberLegal(): Legal {
  val context = LocalContext.current
  val language = stringResource(R.string.language_code)
  return remember(language) { Legal.read(context) }
}

/** What Swirl may be used for, and who is responsible for what. */
@Composable
fun TermsPage(back: (() -> Unit)?) = LegalPage(rememberLegal().let { it to it.terms }, back)

/** What stays on the device, and what leaves it. */
@Composable
fun PolicyPage(back: (() -> Unit)?) = LegalPage(rememberLegal().let { it to it.privacy }, back)

@Composable
private fun LegalPage(shown: Pair<Legal, Legal.Document>, back: (() -> Unit)?) {
  val updated = updated(shown.first)
  ListPage(shown.second.title, back) { legal(shown.second, updated) }
}

@Composable
private fun updated(legal: Legal): String {
  val locale = LocalConfiguration.current.locales[0]
  return stringResource(R.string.last_updated, LocalDate.parse(legal.updated).format(DateTimeFormatter.ofLocalizedDate(FormatStyle.LONG).withLocale(locale)))
}

private fun LazyListScope.legal(document: Legal.Document, updated: String) {
  item {
    Column(Modifier.readable().padding(horizontal = 20.dp), Arrangement.spacedBy(8.dp)) {
      Text(updated, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
      Text(document.intro, style = MaterialTheme.typography.bodyLarge)
    }
  }
  itemsIndexed(document.sections) { index, section ->
    Group(Modifier.readable()) {
      row {
        Column(Modifier.fillMaxWidth().padding(20.dp), Arrangement.spacedBy(10.dp)) {
          Text("${index + 1}. ${section.title}", Modifier.semantics { heading() }, style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold))
          section.body.forEach { Paragraph(it) }
        }
      }
    }
  }
}

@Composable
private fun Paragraph(text: String) {
  val color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.78f)
  val style = MaterialTheme.typography.bodyMedium
  if (!text.startsWith("- ")) return Text(text, color = color, style = style)
  Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
    Text("•", Modifier.alignByBaseline(), color, style = style)
    Text(text.drop(2), Modifier.weight(1f).alignByBaseline(), color, style = style)
  }
}

/** Says what using the app means, with both texts to read right there. */
@Composable
fun Acceptance(modifier: Modifier = Modifier, style: TextStyle = MaterialTheme.typography.labelMedium) {
  val legal = rememberLegal()
  var shown by remember { mutableStateOf<Legal.Document?>(null) }
  val sentence = stringResource(R.string.accept_terms, "\u0001", "\u0002")
  val links = TextLinkStyles(SpanStyle(MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold))
  Text(
    AnnotatedString.Builder().apply {
      sentence.forEach { letter ->
        val document = when (letter) { '\u0001' -> legal.terms; '\u0002' -> legal.privacy; else -> null }
        if (document == null) append(letter) else withLink(LinkAnnotation.Clickable(document.title, links) { shown = document }) { append(document.title) }
      }
    }.toAnnotatedString(), modifier, MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = style)
  shown?.let { document ->
    val updated = updated(legal)
    ModalBottomSheet({ shown = null }, Modifier.sheetPlace(), sheetState = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded)), containerColor = canvas, dragHandle = { Handle() }) {
      Text(document.title, Modifier.padding(horizontal = 24.dp, vertical = 8.dp).semantics { heading() }, style = MaterialTheme.typography.headlineSmallEmphasized)
      LazyColumn(
        Modifier.weight(1f).fillMaxWidth(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 32.dp), verticalArrangement = Arrangement.spacedBy(16.dp),
        horizontalAlignment = Alignment.CenterHorizontally) { legal(document, updated) }
    }
  }
}
