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
    Section {
      if !reachability.lines.isEmpty {
        Label(reachability.summary, systemImage: reachability.verdict.symbol)
          .foregroundStyle(reachability.verdict.color)
          .accessibilityLabel(Text(verbatim: "\(reachability.verdict.name): \(reachability.summary)"))
        ForEach(reachability.lines) { ReachabilityRow(line: $0) }
      }
      if canCheck {
        Button {
          store.checkReachability()
        } label: {
          HStack {
            Text(check.isRunning ? "Checking…" : "Check from Outside")
            Spacer()
            if check.isRunning { ProgressView() }
          }
        }
        .disabled(!check.canRun)
      }
    } header: {
      Text("Can Others Reach Swirl?")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        if canCheck, !check.isRunning {
          if let why = check.unavailableReason {
            Text(why)
          } else if let problem = check.problem {
            Text(problem)
          } else if let date = check.finishedAt {
            Text("Checked \(date, format: .relative(presentation: .named))")
          }
        }
        Text("When others can connect to Swirl, transfers find more peers and get faster. Swirl downloads and uploads either way. Only what Swirl really saw counts as shown.")
        if canCheck {
          Text("The check from outside asks Swirl’s service to connect back to this device. It tests only the address that asks and keeps no records.")
        }
      }
    }
  }
}

/// One line: the topic with its verdict, what it is now, why, and what to do. Values stack below at large text sizes.
private struct ReachabilityRow: View {
  let line: Reachability.Line
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())
      layout {
        Label {
          Text(line.title)
        } icon: {
          Image(systemName: line.verdict.symbol)
            .foregroundStyle(line.verdict.color)
            .accessibilityLabel(line.verdict.name)
        }
        if !typeSize.isAccessibilitySize { Spacer() }
        if let value = line.value {
          Text(value)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
      }
      Text(line.reason)
        .font(.footnote)
        .foregroundStyle(.secondary)
      if let next = line.nextStep { Text(next).font(.footnote) }
    }
    .padding(.vertical, 2)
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
