// The Android app has its own appearance and clipboard. These only let App/Model compile unchanged.

public enum UIUserInterfaceStyle: Sendable { case unspecified, light, dark }

@MainActor public final class UIWindow { public var overrideUserInterfaceStyle = UIUserInterfaceStyle.unspecified }
@MainActor public class UIScene {}
@MainActor public final class UIWindowScene: UIScene { public var windows: [UIWindow] { [] } }

@MainActor public final class UIApplication {
  public static let shared = UIApplication()
  public var connectedScenes: [UIScene] { [] }
}

@MainActor public final class UIPasteboard {
  public static let general = UIPasteboard()
  public var string: String?
}
