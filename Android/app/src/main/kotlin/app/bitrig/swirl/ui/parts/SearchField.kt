package app.bitrig.swirl.ui.parts

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import app.bitrig.swirl.R

/** Takes the keyboard as soon as it appears. */
@Composable
fun SearchField(text: String, change: (String) -> Unit, hint: String, modifier: Modifier = Modifier, close: () -> Unit) {
  val focus = remember { FocusRequester() }
  val manager = LocalFocusManager.current
  LaunchedEffect(Unit) { focus.requestFocus() }
  TextField(
    text, change, modifier.fillMaxWidth().focusRequester(focus), placeholder = { Text(hint) }, singleLine = true, shape = CircleShape,
    leadingIcon = { Icon(painterResource(R.drawable.ic_search), null) },
    trailingIcon = { IconButton(close) { Icon(painterResource(R.drawable.ic_close), stringResource(R.string.close)) } },
    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { manager.clearFocus() }),
    colors = TextFieldDefaults.colors(
      focusedContainerColor = card, unfocusedContainerColor = card, focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent))
}
