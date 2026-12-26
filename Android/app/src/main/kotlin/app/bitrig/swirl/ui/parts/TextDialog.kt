package app.bitrig.swirl.ui.parts

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R

/** Asks for one line of text, with the name before its extension selected, as when renaming a file. */
@Composable
fun TextDialog(title: String, text: String, label: String, confirm: String, dismiss: () -> Unit, detail: String? = null, hint: String? = null, isValid: (String) -> Boolean = { it.isNotBlank() }, done: (String) -> Unit) {
  var value by remember { mutableStateOf(TextFieldValue(text, TextRange(0, text.lastIndexOf('.').takeIf { it > 0 && text.length - it <= 6 } ?: text.length))) }
  val focus = remember { FocusRequester() }
  LaunchedEffect(Unit) { focus.requestFocus() }
  AlertDialog(
    dismiss, { TextButton({ done(value.text.trim()) }, enabled = isValid(value.text)) { Text(confirm) } }, dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } },
    title = { Text(title) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (detail != null) Text(detail)
        OutlinedTextField(
          value, { value = it }, Modifier.focusRequester(focus), label = { Text(label) }, placeholder = hint?.let { { Text(it) } }, singleLine = true, shape = MaterialTheme.shapes.medium,
          keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { if (isValid(value.text)) done(value.text.trim()) }))
      }
    })
}
