package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.PortMappingState

/** What the sample router says: UPnP IGD 2 on a FRITZ!Box, open for TCP and UDP, asked again in about an hour. In English, as samples are. */
internal fun demoPortMapping(now: Double = System.currentTimeMillis() / 1000.0) = PortMappingState(
  phase = "open", method = "UPnP IGD 2", protocol = "upnp", upnpVersion = 2, foundBy = "search", routerName = "FRITZ!Box 7590",
  routerAddress = "192.168.178.1", outsideAddress = "203.0.113.7", outsidePort = 51413, outsideUDPPort = 51413, localPort = 51413,
  hasTCP = true, hasUDP = true, ipv6 = "open", renewsAt = now + 3540, summary = "Open on the router by UPnP IGD 2",
  endpoint = "203.0.113.7:51413", transports = "TCP and UDP", ipv6Summary = "Open in the router’s firewall",
)
