package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** Whether others can reach this device, as `statistics.reachability` of every update. The engine writes its words in the person's language. */
@Serializable
data class ReachabilityState(
  /** "good", "limited" or "notWorking", and that in words. */
  val verdict: String = "limited",
  val verdictName: String = "",
  /** The answer in one sentence. */
  val summary: String = "",
  /** Where others see this device, where independent sources agree on it. */
  val outsideIPv4: String? = null,
  val outsideIPv6: String? = null,
  /** One for each topic, in their order: port, router, IPv4, IPv6, DHT, uTP and proxy or VPN. Empty until the engine first looked. */
  val lines: List<ReachabilityLine> = emptyList(),
  val check: ConnectionCheckState = ConnectionCheckState(),
)

@Serializable
data class ReachabilityLine(
  /** "port", "router", "ipv4", "ipv6", "dht", "utp" or "route". */
  val topic: String = "",
  val title: String = "",
  val verdict: String = "limited",
  val verdictName: String = "",
  /** What it is now, short, such as the port or the outside address. */
  val value: String? = null,
  val reason: String = "",
  /** What to do about it, if there's something. */
  val nextStep: String? = null,
)

/** The check from outside, which asks a service of the build configuration to connect back. Without one, it isn't shown. */
@Serializable
data class ConnectionCheckState(
  val isAvailable: Boolean = false,
  val isRunning: Boolean = false,
  val canRun: Boolean = false,
  /** Why it can't run now, such as through a proxy. */
  val unavailableReason: String? = null,
  /** Why the last check got no answer for some kind of address. */
  val problem: String? = null,
  /** In seconds since 1970. */
  val finishedAt: Double? = null,
  val nextAllowed: Double? = null,
  val results: List<ConnectionCheckResult> = emptyList(),
)

@Serializable
data class ConnectionCheckResult(
  /** "ipv4" or "ipv6". */
  val family: String = "",
  /** The address the service saw. */
  val address: String? = null,
  /** "reached", "notReached", "answeredElsewhere" or "notTested". */
  val tcp: String = "notTested",
  val utp: String = "notTested",
  val dht: String = "notTested",
  val problem: String? = null,
  val date: Double = 0.0,
)
