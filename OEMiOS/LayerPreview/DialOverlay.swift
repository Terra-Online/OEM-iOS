import UIKit

@MainActor final class DialOverlay: UIView {
    private struct Caption {
        let title: String
        var view: UIView?
        var label: LayerCaptionView?
        var arrow: LayerPortalArrow?
        var box = CGRect.zero
        var fits: Bool?
        var highlighted = false
    }

    private let artwork = LayerCaptionView.ArtworkCache()
    private var captions: [Caption] = []
    private var order: [Int] = []
    private var occupied: [CGRect] = []
    var didRender: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        artwork.didRender = { [weak self] in self?.didRender?() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(areas: [DialScenePack.Area], language: String) {
        for caption in captions { caption.view?.removeFromSuperview() }
        captions = areas.map { Caption(title: $0.names[language] ?? $0.names["en-US"] ?? $0.names["zh-CN"] ?? $0.subregion) }
        order = Array(areas.indices)
        occupied.reserveCapacity(areas.count)
        self.language = language
    }

    private var language = ""

    func place(_ frame: DialCamera.Frame, areas: [DialScenePack.Area], hovered: Int?, scale: CGFloat) -> Bool {
        var ready = true
        // The fixed pool uses a stable insertion order with three priority groups.
        var count = 0
        if let hovered {
            order[count] = hovered
            count += 1
        }
        for index in areas.indices where !areas[index].native && index != hovered {
            order[count] = index
            count += 1
        }
        for index in areas.indices where areas[index].native && index != hovered {
            order[count] = index
            count += 1
        }

        occupied.removeAll(keepingCapacity: true)
        let width = frame.viewport.width, height = frame.viewport.height
        for (rank, index) in order.enumerated() {
            if captions[index].view == nil {
                guard let image = artwork.image(title: captions[index].title, portal: true, language: language, scale: scale) else {
                    ready = false
                    continue
                }
                let label = LayerCaptionView(artwork: image, portal: true, dark: true, dial: true)
                let arrow = LayerPortalArrow(dark: true)
                let view = UIView()
                let size = CGSize(width: max(48, label.bounds.width), height: 28 + label.bounds.height)
                view.bounds.size = size
                view.alpha = 0
                arrow.center = CGPoint(x: size.width / 2, y: 12)
                label.center = CGPoint(x: size.width / 2, y: 28 + label.bounds.height / 2)
                view.addSubview(arrow)
                view.addSubview(label)
                addSubview(view)
                captions[index].view = view
                captions[index].label = label
                captions[index].arrow = arrow
            }
            guard let view = captions[index].view else { continue }
            let projected = frame.project(areas[index].anchor)
            let size = view.bounds.size
            let box = projected.map {
                CGRect(x: $0.point.x - size.width / 2, y: $0.point.y - size.height / 2,
                       width: size.width, height: size.height)
            } ?? .zero
            let onScreen = projected != nil && box.minX < width && box.maxX > 0 && box.minY < height && box.maxY > 0
            let previous = captions[index].fits
            let overlap: CGFloat = previous.map { $0 ? 2 : -6 } ?? 0
            let fits = onScreen && projected?.visible == true && box.minX >= 8 && box.maxX <= width - 8 &&
                !occupied.contains { other in
                    min(box.maxX, other.maxX) - max(box.minX, other.minX) > overlap &&
                    min(box.maxY, other.maxY) - max(box.minY, other.minY) > overlap
                }
            if fits { occupied.append(box) }
            if let projected { view.center = projected.point }
            let depth = fits ? CGFloat(order.count - rank) : 0
            if view.layer.zPosition != depth { view.layer.zPosition = depth }
            view.isHidden = !onScreen
            if previous != fits {
                captions[index].fits = fits
                view.accessibilityElementsHidden = !fits
                UIView.animate(withDuration: previous == nil || UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
                               delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    view.alpha = fits ? 1 : 0
                }
            }
            captions[index].box = box
            let active = index == hovered
            if captions[index].highlighted != active {
                captions[index].highlighted = active
                captions[index].label?.highlight(active)
                captions[index].arrow?.highlight(active)
            }
        }
        return ready
    }

    func pickLabel(at point: CGPoint) -> Int? {
        order.first { captions[$0].fits == true && captions[$0].box.contains(point) }
    }

    func labelCenter(_ index: Int) -> CGPoint? {
        guard captions.indices.contains(index), captions[index].fits == true else { return nil }
        let box = captions[index].box
        return CGPoint(x: box.midX, y: box.midY)
    }
}
