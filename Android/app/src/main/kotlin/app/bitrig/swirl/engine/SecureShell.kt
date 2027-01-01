package app.bitrig.swirl.engine

import android.util.Base64
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.DeviceKeys
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable

/** A prompt of what an SSH server asks while signing in. `isShown` is false for codes and passwords. */
@Serializable
data class ShellPrompt(val text: String = "", val isShown: Boolean = false)

/** What a server asks, as the engine cleaned it: `ssh.questions`. */
@Serializable
data class ShellQuestion(val id: String, val server: String = "", val title: String = "", val instruction: String = "", val prompts: List<ShellPrompt> = emptyList())

@Serializable
private data class ShellQuestionList(val questions: List<ShellQuestion> = emptyList())

/** What's to be signed with a key in the Keystore: `ssh.sign`. */
@Serializable
private data class ShellSigning(val id: String, val alias: String, val data: String, val server: String = "", val asks: Boolean = false)

/** An SFTP connection's SSH options as the engine says them, without anything that signs in. */
@Serializable
data class SshInfo(val deviceKey: SshDeviceKey? = null, val certificate: SshCertificate? = null, val authorities: List<SshAuthority> = emptyList(), val jump: SshJump? = null)

@Serializable
data class SshDeviceKey(
  /** For the server's authorized_keys. */
  val line: String,
  val fingerprint: String,
  val protection: String = "none",
  val isStrongBox: Boolean = false,
  /** False for a key in another device's hardware, such as a Mac's, which can't sign here. */
  val isThisDevice: Boolean = true,
  val created: Double = 0.0,
  /** The Keystore's name for it, to remove it once it's replaced. */
  val alias: String? = null,
)

@Serializable
data class SshCertificate(
  val identity: String = "",
  val principals: List<String> = emptyList(),
  val validFrom: Double? = null,
  val validUntil: Double? = null,
  val isValid: Boolean = false,
  val authority: String = "",
  val options: List<String> = emptyList(),
  /** Whether it's for the key it was asked about. */
  val matches: Boolean? = null,
)

/** The names it vouches for, or null for this connection's own server. */
@Serializable
data class SshAuthority(val line: String = "", val fingerprint: String = "", val names: String? = null)

@Serializable
data class SshJump(val host: String = "", val port: String? = null, val hasUsername: Boolean = false, val hasPassword: Boolean = false, val hasKey: Boolean = false, val isTrusted: Boolean = false)

@Serializable
data class SshPublicKey(val line: String, val fingerprint: String)

/**
 * The engine's questions and signing requests for SSH. Questions wait in [questions] for the dialog, and requests to
 * sign are answered with the Keystore, which asks the person first where the key wants that. Docs/MOBILE.md lists the messages.
 */
object SecureShellEvents {
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
  private val waiting = MutableStateFlow<List<ShellQuestion>>(emptyList())
  val questions: StateFlow<List<ShellQuestion>> = waiting.asStateFlow()

  /** Called on the engine's thread, for `ssh.questions` and `ssh.sign`. */
  fun receive(swirl: Swirl, name: String, text: String) {
    when (name) {
      "ssh.questions" -> runCatching { EngineClient.json.decodeFromString(ShellQuestionList.serializer(), text) }.getOrNull()?.let { waiting.value = it.questions }
      "ssh.sign" -> {
        val request = runCatching { EngineClient.json.decodeFromString(ShellSigning.serializer(), text) }.getOrNull() ?: return
        scope.launch {
          val data = runCatching { Base64.decode(request.data, Base64.NO_WRAP) }.getOrNull()
          val signature = data?.let { runCatching { DeviceKeys.sign(request.alias, it, request.server, request.asks) }.getOrNull() }
          attempt { swirl.call("ssh.signed", "id" to request.id, "signature" to signature?.let { Base64.encodeToString(it, Base64.NO_WRAP) }) }
        }
      }
    }
  }

  fun answer(swirl: Swirl, id: String, answers: List<String>) {
    waiting.value = waiting.value.filter { it.id != id }
    scope.launch { attempt { swirl.call("ssh.answer", "id" to id, "answers" to answers) } }
  }

  fun decline(swirl: Swirl, id: String) {
    waiting.value = waiting.value.filter { it.id != id }
    scope.launch { attempt { swirl.call("ssh.decline", "id" to id) } }
  }
}
