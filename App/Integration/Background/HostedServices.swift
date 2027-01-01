extension HostedService {
  /// Most services don't need to hear what the stores' hooks said.
  func observe(_ event: HostEvent) {}
}

extension SwirlHost {
  /// Passes on what a store's hook told the host. `HostEvent` is the bridge's (Engine+Hosted.swift), whose events it becomes.
  func tell(_ event: HostEvent) {
    for service in services { service.observe(event) }
  }
}
