import SwiftUI

/// What a transfer to the cloud really costs, said where the services are chosen: this device does all the work, so the
/// upload sets the pace, what it shares with others is what waits here on its way and, with seeding from the cloud, what's
/// there, and iOS decides how long it may go on in the background. When iOS ends that time, the parts that are ready
/// still go, and Swirl Server is for the rest.
struct CloudWorkNote: View {
  var body: some View {
    Label(
      "This device does the downloading and the uploading, so a slow upload slows down the download too. While a torrent goes to the cloud, it shares the pieces that wait on this device, and with seeding from the cloud it goes on sharing from there once they’ve arrived. iOS may stop work in the background at any time: what’s ready to upload still reaches the cloud, and the rest goes on when you open Swirl again. For transfers that go on without this device, use Swirl Server.",
      systemImage: "arrow.up.arrow.down.circle"
    )
    .font(.footnote)
    .foregroundStyle(.secondary)
    .besideCards()
    .keepsToTheFirstSide()
  }
}
