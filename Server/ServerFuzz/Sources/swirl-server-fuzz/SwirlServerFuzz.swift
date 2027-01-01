import FuzzKit
import ServerFuzzTargets

#if SWIRL_LIBFUZZER && SWIRL_SANCOV
#error("libFuzzer keeps its own coverage counters: build it without SWIRL_SANCOV")
#endif

#if !SWIRL_LIBFUZZER
/// The engine's built-in driver, for the server's entrances. With libFuzzer, its own `main` runs instead and calls the entry
/// points in LibFuzzer.swift.
@main
enum SwirlServerFuzz {
  static func main() { FuzzDriver.main(ServerRegistry.all) }
}
#endif
