import SwiftUI

private final class OrientationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        #if DEBUG
        if DialDebug.region != nil { return .allButUpsideDown }
        #endif
        guard #available(iOS 27.1, *), let window, window.traitCollection.userInterfaceIdiom == .phone else { return .portrait }
        let traits = window.traitCollection
        // The closed display uses a vertical bar. The open display also supports
        // rotation in poses where system bars are horizontal.
        let openDisplay = (traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular)
            || !window.reservedRegions(kind: .division, options: .includeInactive).isEmpty
        return traits.verticalBarEdge != .unspecified || openDisplay ? .allButUpsideDown : .portrait
    }
}

@main
struct OEMiOSApp: App {
    @UIApplicationDelegateAdaptor(OrientationDelegate.self) private var orientationDelegate
    init() { OEMType.register() }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if LaunchOptions.value("--gesture-region=") != nil {
                if ProcessInfo.processInfo.arguments.contains("--gesture-full") { ContentView() }
                else { MapGestureFixture() }
            } else if LaunchOptions.cards {
                CardComparisonPreview()
            } else {
                ContentView()
            }
            #else
            ContentView()
            #endif
        }
    }
}
