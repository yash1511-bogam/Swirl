package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** Whether uTP can be used now, as `statistics.utp` of every update. The engine writes its words in the person's language. */
@Serializable
data class UTPState(
  /** New connections may use uTP now. */
  val isOn: Boolean = false,
  /** Why uTP can't be used while the settings want it, or null. */
  val problem: String? = null,
  /** It waits, such as for the proxy or the VPN, and goes on by itself. Otherwise it's off. */
  val isWaiting: Boolean = false,
  /** uTP connections now, both ways. */
  val connections: Int = 0,
  /** TCP's uploads are held back, because the line is full and uTP gives way. */
  val holdsBackTCP: Boolean = false,
)

/** The engine's `PeerTransportSettings.Mode` values that the app offers, in order: `peerTransport` in the settings. */
val peerTransports = listOf("tcpAndUTP", "preferUTP", "onlyTCP")
