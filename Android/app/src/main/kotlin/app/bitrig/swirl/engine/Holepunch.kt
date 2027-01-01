package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** Whether peers behind closed routers can be met with another peer's help, as `statistics.holepunch` of every update. The engine writes its words in the person's language. */
@Serializable
data class HolepunchState(
  /** This device asks, introduces and answers now. */
  val isOn: Boolean = false,
  /** Why it can't while uTP is on, such as through a proxy, or null. */
  val problem: String? = null,
  /** Connections that were made this way since Swirl started. */
  val connected: Int = 0,
  /** Peers this device introduced to each other since Swirl started. */
  val introduced: Int = 0,
)
