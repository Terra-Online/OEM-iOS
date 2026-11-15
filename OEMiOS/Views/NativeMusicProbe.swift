import SwiftUI
import UIKit

#if DEBUG
// A framework reference, kept separate from the map controls until the native
// bar's tinting, tracking, and rotated layout have been observed on device.
struct NativeMusicProbe: UIViewRepresentable {
    var vertical = false
    var count = 4

    func makeUIView(context: Context) -> Scene {
        Scene(vertical: vertical, count: count)
    }

    func updateUIView(_ uiView: Scene, context: Context) {}

    final class Scene: UIView {
        private let bar = UITabBar()
        private let vertical: Bool
        private let count: Int
        private var labels: [UILabel] = []
        private var bands: [UIView] = []

        init(vertical: Bool, count: Int) {
            self.vertical = vertical
            self.count = count
            super.init(frame: .zero)
            backgroundColor = .systemBackground

            let colors: [UIColor] = [.systemTeal, .systemOrange, .systemIndigo]
            for (index, text) in ["Music", "New Releases", "Library", "Recently Played", "Glass", "Now Playing"].enumerated() {
                let band = UIView()
                band.backgroundColor = colors[index % colors.count].withAlphaComponent(0.3)
                addSubview(band)
                bands.append(band)

                let label = UILabel()
                label.text = text
                label.font = .systemFont(ofSize: 28, weight: .bold)
                label.textColor = .label
                addSubview(label)
                labels.append(label)
            }

            // No custom background, selection-indicator image, extra glass view,
            // or selected image: UIKit owns the complete material and tinting.
            bar.tintColor = UIColor(OEMPalette.accent)
            bar.unselectedItemTintColor = UIColor(OEMPalette.charcoal)
            bar.itemPositioning = .fill
            let symbols = ["house.fill", "square.grid.2x2.fill", "dot.radiowaves.left.and.right", "music.note.list"]
            bar.items = (0..<count).map { index in
                let name = count > symbols.count ? "\(index + 1).circle.fill" : symbols[index]
                let item = UITabBarItem(title: nil, image: Self.mask(name, rotated: vertical), selectedImage: nil)
                item.tag = index
                item.accessibilityLabel = count > symbols.count ? "Item \(index + 1)" : symbols[index]
                return item
            }
            bar.selectedItem = bar.items?.first
            addSubview(bar)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            for index in labels.indices {
                let y = CGFloat(index) * max(44, bounds.height / CGFloat(labels.count))
                bands[index].frame = CGRect(x: 0, y: y, width: bounds.width, height: 38)
                labels[index].frame = CGRect(x: 8, y: y, width: bounds.width - 16, height: 38)
            }
            if vertical {
                bar.transform = CGAffineTransform(rotationAngle: .pi / 2)
                bar.bounds = CGRect(x: 0, y: 0, width: CGFloat(count) * 56, height: 68)
                bar.center = CGPoint(x: bounds.midX, y: bounds.midY)
            } else {
                bar.transform = .identity
                bar.bounds = CGRect(x: 0, y: 0, width: max(0, bounds.width - 32), height: 68)
                bar.center = CGPoint(x: bounds.midX, y: bounds.maxY - 54)
            }
        }

        fileprivate static func mask(_ name: String, rotated: Bool) -> UIImage? {
            guard let source = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 24)) else { return nil }
            // Rasterize the same source for both orientations so the comparison
            // also covers the custom bitmap masks used by the map's own icons.
            let size = rotated ? CGSize(width: source.size.height, height: source.size.width) : source.size
            return UIGraphicsImageRenderer(size: size).image { context in
                context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
                if rotated { context.cgContext.rotate(by: -.pi / 2) }
                source.draw(in: CGRect(x: -source.size.width / 2, y: -source.size.height / 2,
                                      width: source.size.width, height: source.size.height))
            }.withRenderingMode(.alwaysTemplate)
        }
    }
}

struct NativeMusicControllerProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UITabBarController {
        let controller = UITabBarController()
        let symbols = ["house.fill", "square.grid.2x2.fill", "music.note.list"]
        let titles = ["Music", "New Releases", "Library"]
        controller.viewControllers = symbols.enumerated().map { index, symbol in
            let content = Content(heading: titles[index])
            let item = UITabBarItem(title: nil,
                                    image: NativeMusicProbe.Scene.mask(symbol, rotated: false),
                                    selectedImage: nil)
            item.tag = index
            item.accessibilityLabel = titles[index]
            content.tabBarItem = item
            return content
        }

        // Start from the controller's own appearance so all material, background,
        // and selection-indicator configuration remains under UIKit's ownership.
        controller.tabBar.standardAppearance = appearance(copying: controller.tabBar.standardAppearance)
        if let edge = controller.tabBar.scrollEdgeAppearance {
            controller.tabBar.scrollEdgeAppearance = appearance(copying: edge)
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UITabBarController, context: Context) {}

    private func appearance(copying original: UITabBarAppearance) -> UITabBarAppearance {
        let copy = UITabBarAppearance(barAppearance: original)
        for layout in [copy.stackedLayoutAppearance, copy.inlineLayoutAppearance, copy.compactInlineLayoutAppearance] {
            layout.normal.iconColor = UIColor(OEMPalette.charcoal)
            layout.selected.iconColor = UIColor(OEMPalette.accent)
        }
        return copy
    }

    private final class Content: UIViewController {
        private let heading: String
        private let scroll = UIScrollView()
        private var labels: [UILabel] = []
        private var bands: [UIView] = []

        init(heading: String) {
            self.heading = heading
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            view.addSubview(scroll)
            let colors: [UIColor] = [.systemTeal, .systemOrange, .systemIndigo]
            for index in 0..<14 {
                let band = UIView()
                band.backgroundColor = colors[index % colors.count].withAlphaComponent(0.3)
                scroll.addSubview(band)
                bands.append(band)

                let label = UILabel()
                label.text = index.isMultiple(of: 2) ? heading : "Recently Played"
                label.font = .systemFont(ofSize: 28, weight: .bold)
                label.textColor = .label
                scroll.addSubview(label)
                labels.append(label)
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            scroll.frame = view.bounds
            scroll.contentSize = CGSize(width: scroll.bounds.width, height: CGFloat(labels.count) * 72)
            for index in labels.indices {
                let y = CGFloat(index) * 72
                bands[index].frame = CGRect(x: 0, y: y, width: scroll.bounds.width, height: 56)
                labels[index].frame = CGRect(x: 8, y: y, width: scroll.bounds.width - 16, height: 56)
            }
        }
    }
}

#endif
