package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.EngineClient
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/** `diagnostics.report` of the sample engine: the parts of the real one's, with made-up numbers and no names either. */
internal object DemoDiagnostics {
  fun report(args: JsonObject, transfers: Int): JsonElement {
    fun given(key: String) = (args[key] as? JsonPrimitive)?.contentOrNull
    val text = """
      |Swirl diagnostics report
      |  Made on this device because you asked for it. It has no names, addresses or links, and Swirl doesn't send it anywhere.
      |  App: ${given("app") ?: "Swirl"}
      |  System: ${given("system") ?: "Android"}
      |  Device: ${given("device") ?: "phone"}
      |
      |Memory
      |  Budget: 18.0 MB of 256.0 MB, at most 256.0 MB (phone), peak 42.5 MB
      |  Promised 16.0 MB, waiting 0, pressure normal
      |  By use: pieces 12.0 MB, cache 6.0 MB
      |  Accounts: $transfers transfers, 2 others
      |  Process: resident 182.4 MB, threads 61, open files 143
      |
      |Transfers
      |  In all: $transfers
      |  By state: downloading 2, paused 1, seeding ${maxOf(transfers - 3, 0)}
      |  With a problem 0, stalled 0, checking 0, to the cloud 1, private 0, in order 0
      |
      |Network
      |  Network available: true, route ready: true
      |  Listening: true, port 51413, connected peers 23
      |  DHT nodes: 312 (IPv4 268, IPv6 44), only asks: false
      |  Alternative speeds: false, time plan: false
      |
      |Settings
      |  listenPort: 51413
      |  dhtEnabled: yes
      |  encryption: prefer
      |
      |Recent problems
      |  None in the last 24 hours
      |""".trimMargin()
    return EngineClient.json("text" to text)
  }
}
