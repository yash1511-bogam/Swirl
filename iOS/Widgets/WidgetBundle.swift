import SwiftUI
import WidgetKit

@main
struct SwirlWidgets: WidgetBundle {
  var body: some Widget {
    TransfersWidget()
    SpeedWidget()
    AlternativeSpeedsControl()
    PauseAllControl()
    ResumeAllControl()
    AddFromClipboardControl()
    TransferActivityWidget()
  }
}
