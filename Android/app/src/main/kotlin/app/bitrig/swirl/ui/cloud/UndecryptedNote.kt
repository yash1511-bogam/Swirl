package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.ui.theme.isMaterial

/**
 * Below an encrypted connection's folder: how many items there don't open with its passwords and settings, which the
 * browser leaves out. Without it, files that another password made would just seem to be missing.
 */
@Composable
fun UndecryptedNote(count: Int, modifier: Modifier = Modifier) {
  val isMaterial = isMaterial
  val style = if (isMaterial) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.bodySmall
  Row(modifier.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(if (isMaterial) 12.dp else 8.dp)) {
    Icon(painterResource(R.drawable.ic_info), null, Modifier.size(if (isMaterial) 20.dp else 18.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
      Text(stringResource(R.string.undecrypted_items, count), color = MaterialTheme.colorScheme.onSurfaceVariant, style = style, fontWeight = FontWeight.Medium)
      Text(stringResource(R.string.undecrypted_items_detail), color = MaterialTheme.colorScheme.onSurfaceVariant, style = style)
    }
  }
}
