import SwiftUI
import TorrentEngine

/// "Can Others Reach Swirl?" on the Connection page: the answer, one line each for the port, the router, IPv4, IPv6, the
/// DHT, uTP and a proxy or VPN with why and what to do, and the check from outside where this build has a service for it.
struct ReachabilitySection: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    let reachability = store.reachability
    let check = reachability.check
    // The check from outside asks about the device that's shown: a server runs its own, with the right to manage it there.
    let canCheck = check.isAvailable && store.allowsShown("reachability.check")
    CardSection {
      if !reachability.lines.isEmpty {
        Label(reachability.summary, systemImage: reachability.verdict.symbol)
          .foregroundStyle(reachability.verdict.color)
          .accessibilityLabel(Text(verbatim: "\(reachability.verdict.name): \(reachability.summary)"))
        ForEach(reachability.lines) { ReachabilityRow(line: $0) }
      }
      if canCheck {
        LabeledContent {
          Button(check.isRunning ? "Checking…" : "Check from Outside") { store.checkReachability() }
            .disabled(!check.canRun)
        } label: {
          if check.isRunning {
            ProgressView().controlSize(.small)
          } else if let why = check.unavailableReason {
            Text(why)
          } else if let problem = check.problem {
            Text(problem)
          } else if let date = check.finishedAt {
            Text("Checked \(date, format: .relative(presentation: .named))")
          }
        }
      }
    } header: {
      Text("Can Others Reach Swirl?")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text("When others can connect to Swirl, transfers find more peers and get faster. Swirl downloads and uploads either way. Only what Swirl really saw counts as shown.")
        if canCheck {
          Text("The check from outside asks Swirl’s service to connect back to this device. It tests only the address that asks and keeps no records.")
        }
      }
      .foregroundStyle(.secondary)
    }
  }
}

/// One line: the topic with its verdict, what it is now, why, and what to do.
private struct ReachabilityRow: View {
  let line: Reachability.Line

  var body: some View {
    LabeledContent {
      if let value = line.value { Text(value).textSelection(.enabled) }
    } label: {
      VStack(alignment: .leading, spacing: 3) {
        Label {
          Text(line.title)
        } icon: {
          Image(systemName: line.verdict.symbol)
            .foregroundStyle(line.verdict.color)
            .accessibilityLabel(line.verdict.name)
        }
        Text(line.reason)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if let next = line.nextStep {
          Text(next)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .accessibilityElement(children: .combine)
  }
}

extension Reachability.Verdict {
  var color: Color {
    switch self {
    case .good: .green
    case .limited: .orange
    case .notWorking: .red
    }
  }
}
