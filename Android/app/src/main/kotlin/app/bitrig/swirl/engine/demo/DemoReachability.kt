package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.ConnectionCheckResult
import app.bitrig.swirl.engine.ConnectionCheckState
import app.bitrig.swirl.engine.ReachabilityLine
import app.bitrig.swirl.engine.ReachabilityState

/**
 * What the sample network says about being reached: the FRITZ!Box of `demoPortMapping` forwards the port, strangers came in over
 * IPv4 and IPv6, and "Check from Outside" takes about three seconds once it's pressed. In English, as samples are.
 */
internal fun demoReachability(checkStartedAt: Double?, now: Double = System.currentTimeMillis() / 1000.0): ReachabilityState {
  val isRunning = checkStartedAt != null && now - checkStartedAt < 3
  val finished = checkStartedAt?.takeIf { !isRunning }?.plus(3)
  val results = if (finished == null) emptyList() else listOf(
    ConnectionCheckResult("ipv4", "203.0.113.7", "reached", "reached", "reached", date = finished),
    ConnectionCheckResult("ipv6", "2001:db8:7a3::42", "reached", "reached", "reached", date = finished),
  )
  fun good(topic: String, title: String, value: String?, reason: String) = ReachabilityLine(topic, title, "good", "Good", value, reason)
  return ReachabilityState(
    "good", "Good", "Others can reach Swirl over IPv4 and IPv6.", "203.0.113.7", "2001:db8:7a3::42",
    listOf(
      good("port", "Port", "51413", "Swirl listens on port 51413 for TCP and UDP."),
      good("router", "Router", "203.0.113.7:51413", "Open on the router by UPnP IGD 2"),
      good(
        "ipv4", "IPv4", "203.0.113.7",
        if (finished != null) "The connection check reached Swirl at 203.0.113.7:51413 from outside." else "Others reached Swirl over IPv4 in the last half hour."),
      good("ipv6", "IPv6", "2001:db8:7a3::42", "Others reached Swirl over IPv6 in the last half hour."),
      good("dht", "DHT", "Nodes: 312", "Other nodes reached Swirl by themselves, so UDP gets in."),
      good("utp", "uTP", "Connections: 18", "Others connected to Swirl over uTP in the last half hour."),
      good("route", "Proxy or VPN", null, "Nothing in between: no proxy and no VPN."),
    ),
    ConnectionCheckState(
      isAvailable = true, isRunning = isRunning, canRun = !isRunning && (finished == null || now - finished >= 30), finishedAt = finished,
      nextAllowed = finished?.plus(30), results = results,
      unavailableReason = "Wait a moment before checking again.".takeIf { finished != null && now - finished < 30 }),
  )
}
