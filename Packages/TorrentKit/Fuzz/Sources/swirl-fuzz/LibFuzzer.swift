#if SWIRL_LIBFUZZER
import FuzzKit
import FuzzTargets

// libFuzzer's entry points. `run.sh libfuzzer` builds them with `--sanitize=fuzzer --sanitize=address -Xswiftc -DSWIRL_LIBFUZZER`,
// which needs a toolchain that has libFuzzer: the ones from swift.org, on Linux and on macOS, but not Xcode's. The target
// comes from `--target=<name>`, which libFuzzer ignores like every flag that starts with "--", or from SWIRL_FUZZ_TARGET.

@_cdecl("LLVMFuzzerInitialize")
public func swirlFuzzInitialize(
  _ argc: UnsafeMutablePointer<CInt>?, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>?
) -> CInt {
  FuzzDriver.prepareForLibFuzzer(Registry.all)
  return 0
}

@_cdecl("LLVMFuzzerTestOneInput")
public func swirlFuzzTestOneInput(_ bytes: UnsafePointer<UInt8>?, _ count: Int) -> CInt {
  FuzzDriver.runForLibFuzzer(bytes, count)
}
#endif
