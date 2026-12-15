import Foundation

struct MarkerPose: Equatable {
    var opacity: Float
    var imageAlpha: Float
    var subAlpha: Float
    var background: Float
    var border: Float
    var ringAlpha: Float
    var ringRadius: Float
    var arrow: Float
    var invert: Float
    var grayscale: Float
    var decoration: Float
    var decorationScale: Float
    var shift: Float
    var subScale: Float
    var hoverDecoration: Float
    var hoverScale: Float

    init(_ art: MarkerArtwork, hovered: Bool = false) {
        opacity = art.completed && !art.noFrame ? 0.3 : 1
        imageAlpha = art.completed && art.noFrame ? 0.5 : 1
        subAlpha = art.completed ? 0.5 : 1
        background = art.completed && !art.noFrame ? 1 : 0
        border = art.highlighted && !art.noFrame ? 1 : 0
        ringAlpha = art.noFrame ? 0 : art.highlighted ? 1 : hovered ? art.count > 1 ? 0.6 : 0.4 : 0
        ringRadius = art.noFrame ? 27 : art.highlighted ? 21 : hovered ? art.count > 1 ? 25 : 23 : 27
        arrow = art.highlighted && !art.noFrame ? 1 : 0
        invert = art.noFrame && art.highlighted ? 1 : 0
        grayscale = art.offLayer && !(art.noFrame && art.highlighted) ? 1 : 0
        decoration = art.highlighted && art.subIcon != nil ? 1 : 0
        decorationScale = decoration == 1 ? 1.05 : 1.2
        shift = art.noFrame && hovered ? art.count > 1 ? -2.5 : -5 : 0
        subScale = art.subIcon != nil && hovered ? 1.05 : 1
        hoverDecoration = art.subIcon != nil && hovered && !art.highlighted ? 1 : 0
        hoverScale = art.subIcon != nil && (hovered || art.highlighted) ? 1 : 1.2
    }
}

struct MarkerMotion {
    enum Curve {
        case presto, adagio, moderato, standard, easeIn

        func value(_ time: Double) -> Float {
            guard time > 0, time < 1 else { return time <= 0 ? 0 : 1 }
            let control: (Double, Double, Double, Double)
            switch self {
            case .presto: control = (0.6, 0, 0, 1)
            case .adagio: control = (0.6, 0, 0.6, 1)
            case .moderato: control = (0.8, 0.2, 0.35, 0.7)
            case .standard: control = (0.4, 0, 0.2, 1)
            case .easeIn: control = (0.42, 0, 1, 1)
            }
            func sample(_ t: Double, _ a: Double, _ b: Double) -> Double {
                let u = 1 - t
                return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
            }
            var low = 0.0, high = 1.0
            for _ in 0..<12 {
                let middle = (low + high) * 0.5
                if sample(middle, control.0, control.2) < time { low = middle } else { high = middle }
            }
            return Float(sample((low + high) * 0.5, control.1, control.3))
        }
    }

    let from: MarkerPose
    let start: CFTimeInterval
    let end: CFTimeInterval

    init?(from: MarkerPose, to: MarkerPose, start: CFTimeInterval, noFrame: Bool) {
        var duration = 0.0
        if from.opacity != to.opacity || from.background != to.background || from.border != to.border || from.subAlpha != to.subAlpha {
            duration = 0.15
        }
        if from.ringAlpha != to.ringAlpha || from.ringRadius != to.ringRadius {
            duration = max(duration, to.ringAlpha == 1 ? 0.125 : to.ringAlpha > 0 ? 0.25 : 0.35)
        }
        if from.imageAlpha != to.imageAlpha || from.arrow != to.arrow || from.invert != to.invert
            || (noFrame && from.grayscale != to.grayscale) {
            duration = max(duration, 0.3)
        }
        if from.shift != to.shift { duration = max(duration, to.shift < 0 ? 0.35 : 0.3) }
        if from.decoration != to.decoration || from.decorationScale != to.decorationScale || from.subScale != to.subScale {
            duration = max(duration, 0.35)
        }
        if from.hoverDecoration != to.hoverDecoration || from.hoverScale != to.hoverScale {
            duration = max(duration, to.hoverScale == 1 ? 0.35 : 0.5)
        }
        guard duration > 0 else { return nil }
        self.from = from
        self.start = start
        end = start + duration
    }

    func sample(_ target: MarkerPose, now: CFTimeInterval, noFrame: Bool) -> MarkerPose {
        let elapsed = now - start
        guard now < end else { return target }
        var pose = target
        func mix(_ a: Float, _ b: Float, _ progress: Float) -> Float { a + (b - a) * progress }
        let alpha = Curve.easeIn.value(elapsed / 0.15)
        let fill = Curve.moderato.value(elapsed / 0.15)
        let arrow = Curve.presto.value(elapsed / 0.3)
        let decoration = Curve.presto.value(elapsed / 0.35)
        let ring = target.ringAlpha == 1 ? Curve.adagio.value(elapsed / 0.125)
            : target.ringAlpha > 0 ? Curve.easeIn.value(elapsed / 0.25) : decoration
        pose.opacity = mix(from.opacity, target.opacity, alpha)
        pose.subAlpha = mix(from.subAlpha, target.subAlpha, alpha)
        pose.imageAlpha = mix(from.imageAlpha, target.imageAlpha, Curve.moderato.value(elapsed / 0.3))
        pose.background = mix(from.background, target.background, fill)
        pose.border = mix(from.border, target.border, fill)
        pose.arrow = mix(from.arrow, target.arrow, arrow)
        pose.ringAlpha = mix(from.ringAlpha, target.ringAlpha, ring)
        pose.ringRadius = mix(from.ringRadius, target.ringRadius, ring)
        pose.invert = mix(from.invert, target.invert, Curve.standard.value(elapsed / 0.3))
        if noFrame {
            let gray: Curve = target.invert > 0 ? .standard : .moderato
            pose.grayscale = mix(from.grayscale, target.grayscale, gray.value(elapsed / 0.3))
        }
        pose.decoration = mix(from.decoration, target.decoration, decoration)
        pose.decorationScale = mix(from.decorationScale, target.decorationScale, decoration)
        pose.shift = mix(from.shift, target.shift, Curve.moderato.value(elapsed / (target.shift < 0 ? 0.35 : 0.3)))
        pose.subScale = mix(from.subScale, target.subScale, decoration)
        let hover = Curve.presto.value(elapsed / (target.hoverScale == 1 ? 0.35 : 0.5))
        pose.hoverDecoration = mix(from.hoverDecoration, target.hoverDecoration, hover)
        pose.hoverScale = mix(from.hoverScale, target.hoverScale, hover)
        return pose
    }
}
