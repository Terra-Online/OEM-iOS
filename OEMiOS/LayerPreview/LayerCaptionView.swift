import UIKit
import CoreText

private func ink(_ rgb: Int, alpha: CGFloat = 1) -> UIColor {
    UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

/// The arrow and its plate have independent screen positions on compact maps.
final class LayerPortalArrow: UIView {
    private let triangles = [UIView(), UIView(), UIView()]
    private let idle = [0x8c9196, 0xb6b9bc, 0xf6f4f4]
    private let accent: [Int]

    init(dark: Bool) {
        accent = dark ? [0xffc428, 0xffe524, 0xfffc51] : [0x3427bc, 0x1d48bd, 0x3262c9]
        super.init(frame: CGRect(x: 0, y: 0, width: 48, height: 24))
        isUserInteractionEnabled = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 1.5
        layer.shadowOffset = CGSize(width: 0, height: 1)
        let path = UIBezierPath()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 13.5, y: 7.8))
        path.addLine(to: CGPoint(x: 0, y: 15.6))
        path.close()
        for (i, triangle) in triangles.enumerated() {
            triangle.frame = CGRect(x: 3 + CGFloat(i) * 13.5, y: 4.2, width: 13.5, height: 15.6)
            let mask = CAShapeLayer()
            mask.path = path.cgPath
            triangle.layer.mask = mask
            triangle.backgroundColor = ink(idle[i])
            addSubview(triangle)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func highlight(_ active: Bool) {
        let reduced = UIAccessibility.isReduceMotionEnabled
        for (i, triangle) in triangles.enumerated() {
            UIView.animate(withDuration: reduced ? 0 : 0.3, delay: reduced ? 0 : Double(2-i) * 0.08,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                triangle.transform = CGAffineTransform(translationX: active && !reduced ? 8 : 0, y: 0)
                triangle.backgroundColor = ink(active ? self.accent[i] : self.idle[i])
            }
        }
    }
}

final class LayerCaptionView: UIView {
    private let glyphs = UIImageView()
    private var shadows: UIView?
    let bitmapBytes: Int
    private var highlighted = false
    private var moving = false
    private let idleColor: UIColor
    private let accentColor: UIColor

    final class Artwork: @unchecked Sendable {
        let box: CGSize
        let image: UIImage
        let spokenTitle: String

        init(box: CGSize, image: UIImage, spokenTitle: String) {
            self.box = box
            self.image = image.withRenderingMode(.alwaysTemplate)
            self.spokenTitle = spokenTitle
        }
    }

    @MainActor final class ArtworkCache {
        private let images = NSCache<NSString, Artwork>()
        private var fonts = [String: UIFont]()
        private let renderQueue = OperationQueue()
        private var pending = Set<String>()
        private var generation = 0
        var didRender: (() -> Void)?
        init() {
            renderQueue.maxConcurrentOperationCount = 1
            renderQueue.qualityOfService = .userInitiated
            images.countLimit = 96
            images.totalCostLimit = 3 * 1024 * 1024
        }
        func clear() {
            generation &+= 1
            renderQueue.cancelAllOperations()
            pending.removeAll()
            fonts.removeAll()
            images.removeAllObjects()
        }

        func image(title: String, portal: Bool, language: String, scale: CGFloat) -> Artwork? {
            let key = "\(scale)/\(portal)/\(language)/\(title)"
            if let entry = images.object(forKey: key as NSString) { return entry }
            guard pending.insert(key).inserted else { return nil }
            let fontKey = "\(portal)/\(language)"
            let font: UIFont
            if let cached = fonts[fontKey] {
                font = cached
            } else {
                font = LayerCaptionView.font(portal: portal, language: language)
                fonts[fontKey] = font
            }
            let revision = generation
            renderQueue.addOperation { [weak self] in
                let format = UIGraphicsImageRendererFormat.default()
                format.scale = scale
                let entry = LayerCaptionView.render(title: title, portal: portal, language: language, font: font, format: format)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == revision else { return }
                    self.pending.remove(key)
                    let bytes = entry.image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
                    self.images.setObject(entry, forKey: key as NSString, cost: bytes)
                    self.didRender?()
                }
            }
            return nil
        }
    }

    init(artwork: Artwork, portal: Bool, dark: Bool, dial: Bool) {
        bitmapBytes = artwork.image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        idleColor = portal ? ink(dark ? 0xeeeeee : 0x232a2c) : ink(dark ? 0xf5f0eb : 0xf2f2eb)
        accentColor = ink(portal && !dark ? 0x1d48bd : 0xffc428)
        super.init(frame: CGRect(origin: .zero, size: artwork.box))
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = artwork.spokenTitle

        if portal {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
            blur.frame = bounds
            addSubview(blur)
            blur.contentView.backgroundColor = dial ? ink(0x202020, alpha: 0.82)
                : (dark ? UIColor.black.withAlphaComponent(0.60) : UIColor.white.withAlphaComponent(0.50))
            layer.shadowPath = UIBezierPath(rect: bounds).cgPath
            layer.shadowColor = ink(0x0c141b).cgColor
            layer.shadowOpacity = 0.24
            layer.shadowOffset = CGSize(width: 0, height: 2)
            layer.shadowRadius = 3
            for x in [-2, bounds.maxX] {
                for y in [-2, bounds.maxY] {
                    let dot = CALayer()
                    dot.frame = CGRect(x: x, y: y, width: 2, height: 2)
                    dot.backgroundColor = ink(dark ? 0xeeeeee : 0x252f34).cgColor
                    layer.addSublayer(dot)
                }
            }
        }

        glyphs.frame = bounds
        glyphs.image = artwork.image
        glyphs.tintColor = idleColor
        if !portal {
            let shadows = UIView(frame: bounds)
            shadows.isUserInteractionEnabled = false
            shadows.layer.rasterizationScale = artwork.image.scale
            self.shadows = shadows
            addSubview(shadows)
            // Composite the three text shadows from Label.module.scss, behind the foreground glyphs.
            for (offset, radius, color) in [
                (CGSize(width: -0.5, height: -0.5), CGFloat(1), ink(0x333333)),
                (.zero, 0.5, ink(0x333333)),
                (CGSize(width: 1, height: 1), 0.5, UIColor.black.withAlphaComponent(dark ? 1 : 0.8))
            ] {
                let shadow = UIImageView(image: artwork.image)
                shadow.frame = bounds
                shadow.tintColor = color
                shadow.layer.shadowColor = color.cgColor
                shadow.layer.shadowOpacity = 1
                shadow.layer.shadowOffset = offset
                shadow.layer.shadowRadius = radius
                shadows.addSubview(shadow)
            }
        }
        addSubview(glyphs)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setMoving(_ value: Bool) {
        moving = value
        shadows?.layer.shouldRasterize = moving && !highlighted
    }

    func highlight(_ active: Bool) {
        highlighted = active
        shadows?.layer.shouldRasterize = moving && !highlighted
        UIView.transition(with: glyphs, duration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
                          options: [.transitionCrossDissolve, .beginFromCurrentState, .allowUserInteraction]) {
            self.glyphs.tintColor = active ? self.accentColor : self.idleColor
        }
    }

    static func portalSize(title: String, language: String) -> CGSize {
        let font = font(portal: true, language: language)
        let line = CTLineCreateWithAttributedString(caption(title, font: font, portal: true, language: language))
        var ascent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, nil, nil)
        let hasReading = (CTLineGetGlyphRuns(line) as! [CTRun]).contains {
            (CTRunGetAttributes($0) as NSDictionary)[kCTRubyAnnotationAttributeName] != nil
        }
        return CGSize(width: width + 32, height: 20.3 + (hasReading ? max(0, ascent - font.ascender) : 0))
    }

    private static func font(portal: Bool, language: String) -> UIFont {
        let size: CGFloat = portal ? 13 : 15
        if portal, language == "ja-JP", let japanese = UIFont(name: "ShinGoPr6N-Medium", size: size) { return japanese }
        return OEMType.harmonyFont(size: size, weight: portal ? 500 : 560, locale: language)
    }

    nonisolated private static func render(title: String, portal: Bool, language: String, font: UIFont,
                               format: UIGraphicsImageRendererFormat) -> Artwork {
        let text = Self.caption(title, font: font, portal: portal, language: language)
        let lineHeight = portal ? 14.3 : 15.3
        let insets = CGSize(width: portal ? 16 : 3.2, height: portal ? 3 : 1.6)
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let natural = CTLineCreateWithAttributedString(text)
        let textWidth = CGFloat(CTLineGetTypographicBounds(natural, nil, nil, nil))
        let width = portal ? textWidth : min(140.8 - insets.width * 2, textWidth)
        var lines: [(CTLine, CGFloat, CGFloat)] = []
        var offset = 0
        while offset < text.length {
            var count = portal ? text.length : CTTypesetterSuggestLineBreak(typesetter, offset, Double(width + 0.01))
            if count < 1 { count = max(1, CTTypesetterSuggestClusterBreak(typesetter, offset, Double(width))) }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: count))
            var ascent: CGFloat = 0
            let advance = CTLineGetTypographicBounds(line, &ascent, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            let runs = CTLineGetGlyphRuns(line) as! [CTRun]
            let hasReading = runs.contains { (CTRunGetAttributes($0) as NSDictionary)[kCTRubyAnnotationAttributeName] != nil }
            lines.append((line, CGFloat(advance), hasReading ? max(0, ascent - font.ascender) : 0))
            offset += count
        }
        let height = lines.reduce(CGFloat.zero) { $0 + lineHeight + $1.2 }
        let box = CGSize(width: width + 2*insets.width, height: height + 2*insets.height)
        // Render once at device scale. Camera movement only updates the screen position.
        let image = UIGraphicsImageRenderer(size: box, format: format).image { renderer in
            let context = renderer.cgContext
            context.translateBy(x: 0, y: box.height)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.setFillColor(UIColor.white.cgColor)
            var top = insets.height
            for (line, advance, extra) in lines {
                let baseline = top + (lineHeight + font.ascender + font.descender) / 2 + extra
                context.textPosition = CGPoint(x: (box.width - advance) / 2, y: box.height - baseline)
                CTLineDraw(line, context)
                top += lineHeight + extra
            }
        }
        return Artwork(box: box, image: image, spokenTitle: text.string)
    }

    nonisolated private static func caption(_ title: String, font: UIFont, portal: Bool, language: String) -> NSAttributedString {
        let source = title as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .kern: portal ? 0 : -0.5,
            .init(kCTForegroundColorFromContextAttributeName as String): true]
        let locale = Locale(identifier: language)
        if !title.contains("<") {
            return NSAttributedString(string: portal ? title : title.uppercased(with: locale), attributes: attrs)
        }
        let text = NSMutableAttributedString(string: "")
        func append(_ range: NSRange) {
            let part = source.substring(with: range)
            text.append(NSAttributedString(string: portal ? part : part.uppercased(with: locale),
                                           attributes: attrs))
        }
        var cursor = 0
        for match in ruby.matches(in: title, range: NSRange(location: 0, length: source.length)) {
            append(NSRange(location: cursor, length: match.range.location - cursor))
            let start = text.length
            append(match.range(at: 1))
            let reading = source.substring(with: match.range(at: 2))
            let annotation = CTRubyAnnotationCreateWithAttributes(.auto, .auto, .before, reading as CFString,
                [kCTRubyAnnotationSizeFactorAttributeName: 0.5,
                 kCTRubyAnnotationScaleToFitAttributeName: false] as CFDictionary)
            text.addAttribute(.init(kCTRubyAnnotationAttributeName as String), value: annotation,
                              range: NSRange(location: start, length: text.length - start))
            cursor = NSMaxRange(match.range)
        }
        append(NSRange(location: cursor, length: source.length-cursor))
        return text
    }

    nonisolated private static let ruby = try! NSRegularExpression(pattern: "<ruby>([^<>]+)<rt>([^<>]+)</rt></ruby>", options: .caseInsensitive)
}
