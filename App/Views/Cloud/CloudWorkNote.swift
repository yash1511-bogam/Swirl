import SwiftUI

/// What a transfer to the cloud really costs, said where the services are chosen: this Mac does all the work, so the
/// upload sets the pace, and what it shares with others is what waits here on its way, and with seeding from the cloud
/// what's there.
struct CloudWorkNote: View {
  var body: some View {
    Label(
      "This Mac does the downloading and the uploading, so a slow upload slows down the download too. While a torrent goes to the cloud, it shares the pieces that wait on this Mac, and with seeding from the cloud it goes on sharing from there once they’ve arrived.",
      systemImage: "arrow.up.arrow.down.circle"
    )
    .font(.callout)
    .foregroundStyle(.secondary)
    .padding(.horizontal, 10)
  }
}
