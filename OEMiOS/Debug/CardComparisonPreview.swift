import SwiftUI

#if DEBUG
/// Launch-only visual fixture; uses the production card without network or account writes.
struct CardComparisonPreview: View {
    private let avatars: [Int?] = [nil, 2, 33, 40]
    private var dark: Bool { LaunchOptions.darkCards }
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
