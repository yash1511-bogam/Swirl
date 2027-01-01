package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** What port forwarding does now, as `statistics.portMapping` of every update. The engine writes its words in the person's language. */
@Serializable
data class PortMappingState(
  /** "off", "idle", "blocked", "working", "open" or "failed". */
  val phase: String = "off",
  /** The protocol, with UPnP's version, such as "UPnP IGD 2". */
  val method: String? = null,
  /** "pcp", "natPMP" or "upnp". */
  val protocol: String? = null,
  val upnpVersion: Int? = null,
  /** How UPnP found the router: "search" or "direct". */
  val foundBy: String? = null,
  val routerName: String? = null,
  val routerAddress: String? = null,
  val outsideAddress: String? = null,
  val outsidePort: Int? = null,
  val outsideUDPPort: Int? = null,
  val localPort: Int = 0,
  val hasTCP: Boolean = false,
  val hasUDP: Boolean = false,
  /** "open", "unfiltered" or "closed", where there's IPv6. */
  val ipv6: String? = null,
  /** When the router is asked again, in seconds since 1970. */
  val renewsAt: Double? = null,
  /** The router keeps it for good, so Swirl removes it when it quits. */
  val isPermanent: Boolean = false,
  val isInsideVPN: Boolean = false,
  /** One line for the status row. */
  val summary: String = "",
  /** What to do when it isn't open, or why an open port may still not be enough. */
  val details: String? = null,
  /** The outside address with its port. */
  val endpoint: String? = null,
  /** Which transports are open, such as "TCP and UDP". */
  val transports: String? = null,
  val ipv6Summary: String? = null,
  /** Whether asking the VPN for a port matters now. */
  val showsVPNChoice: Boolean = false,
  /** When it's tried again after a failure, in seconds since 1970. */
  val nextTry: Double? = null,
) {
  val isOpen get() = phase == "open"
}
