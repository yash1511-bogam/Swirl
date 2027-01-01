import Foundation
import Testing
@testable import CloudStorage

/// When an upload is tried again by itself after the network or the service was away, and which problems pass by themselves.
@Suite("Trying again")
struct CloudRetryTests {
  @Test func retriesAfterGrowingBreaksForTwoDays() {
    #expect(CloudRetry.delay(after: 1) == 15 && CloudRetry.delay(after: 2) == 30 && CloudRetry.delay(after: 5) == 240)
    #expect(CloudRetry.delay(after: 8) == 1_800 && CloudRetry.delay(after: 400) == 1_800 && CloudRetry.delay(after: 0) == 15)
    let start = Date(timeIntervalSince1970: 1_000_000)
    #expect(CloudRetry.isWorthWaiting(since: start, now: start + 47 * 3600, attempt: 20))
    #expect(!CloudRetry.isWorthWaiting(since: start, now: start + 48 * 3600 - 60, attempt: 20))
    #expect(CloudProblem(CloudError.offline) == .waiting && CloudProblem(CloudError.busy).passesByItself)
    #expect(CloudProblem(CloudError.invalidCredentials) == .signIn && CloudProblem(CloudError.storageFull) == .storageFull)
    #expect(CloudProblem(CloudError.accessDenied) == .permission && CloudProblem(CloudError.readOnly).needsConnectionChange)
    #expect(CloudProblem(CloudError.damaged("x")) == .other && CloudProblem(CocoaError(.fileReadUnknown)) == .other)
  }
}
