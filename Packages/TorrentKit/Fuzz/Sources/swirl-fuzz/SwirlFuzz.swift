import FuzzKit
import FuzzTargets

#if SWIRL_LIBFUZZER && SWIRL_SANCOV
#error("libFuzzer keeps its own coverage counters: build it without SWIRL_SANCOV")
#endif

#if !SWIRL_LIBFUZZER
/// The built-in driver. With libFuzzer, its own `main` runs instead and calls the entry points in LibFuzzer.swift.
@main
enum SwirlFuzz {
  static func main() { FuzzDriver.main(Registry.all) }
}
#endif
