import SwiftUI

@main
struct OEMiOSApp: App {
    init() { OEMType.register() }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--native-music-controller") {
                NativeMusicControllerProbe()
            } else if ProcessInfo.processInfo.arguments.contains("--native-music-vertical") {
                NativeMusicProbe(vertical: true, count: 11)
            } else if ProcessInfo.processInfo.arguments.contains("--native-music-probe") {
                NativeMusicProbe()
            } else if ProcessInfo.processInfo.arguments.contains("--parity-cards") {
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

#if DEBUG
/// Launch-only visual fixture; uses the production card without network or account writes.
private struct CardComparisonPreview: View {
    private let avatars: [Int?] = [nil, 2, 33, 40]
    private var dark: Bool { ProcessInfo.processInfo.arguments.contains("--parity-dark") }
    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                ForEach(avatars.indices, id: \.self) { index in
                    IdentityCard(name: "Anominstrator", identifier: "GID: HEFRJS1AL5",
                                 group: "用户组：游客用户", caption: "点击头像以注册",
                                 title: "G", avatar: avatars[index], locale: "zh-CN",
                                 avatarHint: "头像") {}
                }
            }.padding(.vertical, 24).frame(maxWidth: .infinity)
        }
        .background(dark ? Color(white: 0.15) : Color(white: 0.97))
        .preferredColorScheme(dark ? .dark : .light)
    }
}
#endif
