package app.bitrig.swirl.system

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat

/** Servers and devices nearby. From Android 17 on, apps only reach them when they're allowed to, and otherwise wait in vain. */
object LocalNetwork {
  fun isAllowed(context: Context) =
    Build.VERSION.SDK_INT < 37 || ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED

  /** Whether a server, as it's typed, is on the local network, such as "192.168.1.5", "nas" or "sftp://nas.local:22". */
  internal fun has(server: String): Boolean {
    val rest = server.trim().lowercase().substringAfter("://").substringBefore('/').substringAfterLast('@')
    val isBare = rest.count { it == ':' } > 1 && !rest.startsWith("[")
    val host = (if (isBare) rest else if (rest.startsWith("[")) rest.drop(1).substringBefore(']') else rest.substringBefore(':')).substringBefore('%').trimEnd('.')
    if (host.isEmpty() || host == "localhost") return false
    if (':' in host) return host.startsWith("fe8") || host.startsWith("fe9") || host.startsWith("fea") || host.startsWith("feb") || host.startsWith("fc") || host.startsWith("fd")
    val numbers = host.split('.').map { it.toIntOrNull() ?: -1 }
    if (numbers.size == 4 && numbers.all { it in 0..255 }) return when (numbers[0]) {
      10 -> true
      100 -> numbers[1] in 64..127
      169 -> numbers[1] == 254
      172 -> numbers[1] in 16..31
      192 -> numbers[1] == 168
      else -> false
    }
    return '.' !in host || endings.any(host::endsWith)
  }

  private val endings = listOf(".local", ".lan", ".home", ".internal", ".home.arpa")
}
