package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField as MaterialOutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.SecureShellEvents
import app.bitrig.swirl.engine.ShellQuestion
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.OutlinedSecureTextField
import app.bitrig.swirl.ui.parts.TextButton

/**
 * What an SSH server asks while signing in, such as a one-time code, over whatever is on the screen: the server's name in
 * Swirl's words, then the server's own, which Swirl only passes on, and a field for each prompt. Answers the server doesn't
 * want shown are hidden. Closing it declines, and signing in ends.
 */
@Composable
fun ShellQuestionDialog(swirl: Swirl) {
  val questions by SecureShellEvents.questions.collectAsStateWithLifecycle()
  val question = questions.firstOrNull() ?: return
  key(question.id) { QuestionDialog(swirl, question) }
}

@Composable
private fun QuestionDialog(swirl: Swirl, question: ShellQuestion) {
  val answers = remember(question.id) { mutableStateListOf(*Array(question.prompts.size) { "" }) }
  val answer = { SecureShellEvents.answer(swirl, question.id, answers.toList()) }
  AlertDialog(
    { SecureShellEvents.decline(swirl, question.id) },
    confirmButton = { TextButton(answer) { Text(stringResource(if (question.prompts.isEmpty()) R.string.continue_button else R.string.ssh_answer)) } },
    dismissButton = { TextButton({ SecureShellEvents.decline(swirl, question.id) }) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(R.string.ssh_server_asks, question.server), Modifier.semantics { heading() }) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (question.title.isNotEmpty()) Text(question.title, style = MaterialTheme.typography.titleSmall)
        if (question.instruction.isNotEmpty()) Text(question.instruction)
        question.prompts.forEachIndexed { index, prompt ->
          val isLast = index == question.prompts.lastIndex
          val next = if (isLast) ImeAction.Done else ImeAction.Next
          if (prompt.isShown) {
            MaterialOutlinedTextField(
              answers[index], { answers[index] = it }, Modifier.fillMaxWidth(), label = { Text(prompt.text) }, singleLine = true,
              keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Text, imeAction = next), keyboardActions = KeyboardActions(onDone = { answer() }))
          } else {
            OutlinedSecureTextField(
              rememberSecret(answers[index]) { answers[index] = it }, Modifier.fillMaxWidth(), label = { Text(prompt.text) }, textObfuscationMode = TextObfuscationMode.Hidden,
              keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password, imeAction = next),
              onKeyboardAction = { perform -> if (isLast) answer() else perform() })
          }
        }
        Text(stringResource(R.string.ssh_server_words), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
      }
    },
    properties = DialogProperties(dismissOnClickOutside = false),
  )
}
