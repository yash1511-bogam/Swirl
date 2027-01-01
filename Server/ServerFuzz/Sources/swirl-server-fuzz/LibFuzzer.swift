#if SWIRL_LIBFUZZER
import FuzzKit
import ServerFuzzTargets

// libFuzzer's entry points, as in Packages/TorrentKit/Fuzz: `run.sh libfuzzer` builds them with `--sanitize=fuzzer` and
// `-Xswiftc -DSWIRL_LIBFUZZER`. The target comes from `--target=<name>`, which libFuzzer ignores, or from SWIRL_FUZZ_TARGET.

@_cdecl("LLVMFuzzerInitialize")
public func swirlServerFuzzInitialize(
  _ argc: UnsafeMutablePointer<CInt>?, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>?
) -> CInt {
  FuzzDriver.prepareForLibFuzzer(ServerRegistry.all)
  return 0
}

@_cdecl("LLVMFuzzerTestOneInput")
public func swirlServerFuzzTestOneInput(_ bytes: UnsafePointer<UInt8>?, _ count: Int) -> CInt {
  FuzzDriver.runForLibFuzzer(bytes, count)
}
#endif
