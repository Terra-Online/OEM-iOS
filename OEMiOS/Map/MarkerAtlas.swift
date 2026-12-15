import CoreText
import Metal
import SwiftUI
import UIKit

struct MarkerArtwork: Equatable, Sendable {
    let image: String
    let subIcon: String?
    let count: Int
    let tier: Int
    let noFrame: Bool
    let offLayer: Bool
    let completed: Bool
    let highlighted: Bool

    func styled(activeTier: Int?) -> Self {
        guard let activeTier else { return self }
        let dimmed = count == 1 && tier != activeTier
        if dimmed == offLayer { return self }
        return Self(image: image, subIcon: subIcon, count: count, tier: tier, noFrame: noFrame,
                    offLayer: dimmed, completed: completed, highlighted: highlighted)
    }
}

struct MapLabelArtwork: Hashable, Sendable {
    struct Style: Equatable {
        let language: String
        let rightToLeft: Bool
        let dark: Bool
    }

    let title: String
    let language: String
    let rightToLeft: Bool
    let dark: Bool
    let isSub: Bool
    var style: Style { Style(language: language, rightToLeft: rightToLeft, dark: dark) }

    var textWidth: CGFloat { isSub ? 153.6 : 140.8 }
    static let padding: CGFloat = 12

    @MainActor private static let bitmaps: NSCache<NSArray, CGImage> = {
        let cache = NSCache<NSArray, CGImage>()
        cache.countLimit = 160
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    @MainActor static func discardBitmaps() { bitmaps.removeAllObjects() }

    private var cacheKey: NSArray { [title, language, rightToLeft, dark, isSub] as NSArray }
    @MainActor var cachedBitmap: CGImage? { Self.bitmaps.object(forKey: cacheKey) }

    @MainActor func bitmap() -> CGImage? {
        let key = cacheKey
        if let cached = Self.bitmaps.object(forKey: key) { return cached }
        let renderer = ImageRenderer(content: MapPlaceLabel(artwork: self)
            .padding(Self.padding)
            .environment(\.locale, Locale(identifier: language))
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight))
        renderer.scale = MarkerAtlas.scale
        guard let bitmap = renderer.cgImage else { return nil }
        Self.bitmaps.setObject(bitmap, forKey: key, cost: bitmap.bytesPerRow * bitmap.height)
        return bitmap
    }
}

struct MarkerBadge {
    static func bounds(width: Float, height: Float, count: Bool, noFrame: Bool) -> CGRect {
        let body = width - 10
        let x = count ? (noFrame ? 23 : 24) - body * 0.5 : noFrame ? 0 : 23.2 - body * 0.5
        let y: Float = count ? (noFrame ? -14 : -15) : noFrame ? -17 : -15.2
        return CGRect(x: CGFloat(x - width * 0.5), y: CGFloat(y - height * 0.5),
                      width: CGFloat(width), height: CGFloat(height))
    }

    static func colors(_ tier: Int) -> (background: UInt32, text: UInt32) {
        let background: UInt32
        switch tier {
        case 1: background = 0xfdff95
        case 2: background = 0xffe524
        case 3: background = 0xff8b38
        case 4: background = 0xec7740
        case 5: background = 0xd96248
        case 6: background = 0xbd1d20
        case -1: background = 0x3262c9
        case -2: background = 0x1d48bd
        case -3: background = 0x3427bc
        case -4: background = 0x431dbe
        default: background = 0
        }
        return (background, tier < 0 || tier == 6 ? 0xf8f8f8 : 0x000000)
    }
}

private func markerColor(_ rgb: UInt32, alpha: CGFloat = 1) -> UIColor {
    UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

@MainActor final class MarkerAtlas {
    enum Key: Hashable, Sendable {
        case frame, border, pointer, player, selection, hover
        case image(String, sub: Bool, contain: Bool)
        case tier(Int), count(Int, noFrame: Bool)
        case label(MapLabelArtwork)
        case staticMarker(image: String)
        case completedMarker(image: String, offLayer: Bool)

        var isComposite: Bool {
            switch self {
            case .staticMarker, .completedMarker: true
            default: false
            }
        }
    }

    struct Slot {
        var uv: SIMD4<Float> = .zero
        // Width and height in points, texture slice and readiness.
        var info: SIMD4<Float> = .zero
    }

    nonisolated static let scale: CGFloat = 2
    nonisolated static let pinBounds = CGRect(x: -23, y: -39, width: 46, height: 52)
    nonisolated static var compositeCapacity: Int { Worker.pinCapacity }
    nonisolated static var maximumLabelHeight: CGFloat { CGFloat(Worker.side - 2) / scale }
    private static let limit = 4096
    private static let rasterQueue = DispatchQueue(label: "map.marker-atlas", qos: .userInitiated)
    private let worker: Worker
    private let device: MTLDevice?
    private var keys: [Key: UInt32] = [:]
    private var requests: [(UInt32, Key)] = []
    private var slots: [Slot] = [Slot()]
    private var compositeSlots = 0
    private var images: [UInt32: CGImage] = [:]
    private var labelLink: CADisplayLink?
    private var deferredLabels: [UInt32: MapLabelArtwork] = [:]
    private var pendingLabels: [(UInt32, MapLabelArtwork)] = []
    private var cachedUploads: [(UInt32, CGImage)] = []
    private var disposed = false
    private(set) var needsReclamation = false
    private let changed: () -> Void
    private(set) var table: MTLBuffer?
    private(set) var texture: MTLTexture?
    private let layerSprites: Bool
    var supportsComposites: Bool { texture != nil || (layerSprites && device != nil) }

    init(device: MTLDevice?, queue: MTLCommandQueue?, layerSprites: Bool = false, changed: @escaping () -> Void) {
        self.device = device
        self.changed = changed
        self.layerSprites = layerSprites
        worker = Worker(device: device, queue: queue,
                        font: OEMType.countFont(10.5), countFont: OEMType.countFont(11.5),
                        accent: UIColor(OEMPalette.accent), layerSprites: layerSprites)
        texture = worker.texture
    }

    func register(_ key: Key) -> UInt32 {
        if let existing = keys[key] { return existing }
        if key.isComposite {
            guard supportsComposites, compositeSlots < (layerSprites ? Self.limit : Worker.pinCapacity) else { return 0 }
            compositeSlots += 1
        } else {
            guard slots.count - compositeSlots < Self.limit else {
                if !layerSprites { needsReclamation = true }
                return 0
            }
        }
        let index = UInt32(slots.count)
        keys[key] = index
        slots.append(Slot())
        if case .label(let label) = key { deferredLabels[index] = label }
        else { requests.append((index, key)) }
        return index
    }

    func slot(_ index: UInt32) -> Slot { slots[Int(index)] }
    func image(_ index: UInt32) -> CGImage? { images[index] }

    func beginLabelRequests() {
        for (slot, label) in pendingLabels { deferredLabels[slot] = label }
        pendingLabels.removeAll(keepingCapacity: true)
    }

    func requestLabel(_ slot: UInt32) {
        guard let label = deferredLabels.removeValue(forKey: slot) else { return }
        if let image = label.cachedBitmap {
            cachedUploads.append((slot, image))
        } else {
            pendingLabels.append((slot, label))
        }
    }

    func flush() {
        if !requests.isEmpty {
            let requests = self.requests
            self.requests.removeAll(keepingCapacity: true)
            if layerSprites {
                let slotCount = slots.count - 1
                enqueue { $0.reserveLayerSprites(slotCount) }
            }
            let originals = requests.filter { !$0.1.isComposite }
            if !originals.isEmpty {
                enqueue { $0.rasterize(originals, composite: false) }
            }
            let composites = requests.filter { $0.1.isComposite }
            if !composites.isEmpty {
                enqueue { $0.rasterize(composites, composite: true) }
            }
        }
        if !cachedUploads.isEmpty {
            let uploads = cachedUploads
            cachedUploads.removeAll(keepingCapacity: true)
            enqueue { $0.upload(uploads) }
        }
        guard labelLink == nil, !pendingLabels.isEmpty else { return }
        let link = CADisplayLink(target: self, selector: #selector(rasterizeLabels))
        link.add(to: .main, forMode: .common)
        labelLink = link
    }

    @objc private func rasterizeLabels() {
        let deadline = CACurrentMediaTime() + 0.001
        var jobs: [(UInt32, CGImage)] = []
        for _ in 0..<min(8, pendingLabels.count) {
            let (index, label) = pendingLabels.removeFirst()
            if let image = label.bitmap() { jobs.append((index, image)) }
            if CACurrentMediaTime() >= deadline { break }
        }
        let uploads = jobs
        if !uploads.isEmpty { enqueue { $0.upload(uploads) } }
        if pendingLabels.isEmpty {
            labelLink?.invalidate()
            labelLink = nil
        }
    }

    private func enqueue(_ work: @escaping @Sendable (Worker) -> Void) {
        let worker = self.worker
        Self.rasterQueue.async { [weak self, weak worker] in
            guard let worker, !worker.isCancelled else { return }
            worker.publish = { [weak self] updates, texture in
                DispatchQueue.main.async { [weak self] in self?.accept(updates, texture: texture) }
            }
            worker.reclaim = { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.needsReclamation = true }
            }
            work(worker)
        }
    }

    private func accept(_ updates: [(UInt32, Slot, CGImage?)], texture: MTLTexture?) {
        guard !disposed else { return }
        self.texture = texture
        for (index, slot, bitmap) in updates {
            slots[Int(index)] = slot
            if let bitmap { images[index] = bitmap }
        }
        if let device {
            table = slots.withUnsafeBufferPointer { pointer in
                device.makeBuffer(bytes: pointer.baseAddress!, length: pointer.count * MemoryLayout<Slot>.stride,
                                  options: .storageModeShared)
            }
        }
        changed()
    }

    func dispose() {
        disposed = true
        worker.cancel()
        labelLink?.invalidate()
        labelLink = nil
        deferredLabels.removeAll()
        pendingLabels.removeAll()
        cachedUploads.removeAll()
        requests.removeAll()
        keys.removeAll()
        images.removeAll()
        table = nil
        texture = nil
    }

    // Rasterization and packing are serialized here. GPU copies share the
    // renderer's queue, so a frame cannot sample a partially uploaded slot.
    private final class Worker: @unchecked Sendable {
        static let side = 2048
        private static let pages = 2
        // Workers serialize uploads and texture growth on the same Metal queue.
        private(set) var texture: MTLTexture?
        private let layerSprites: Bool
        private static let cellSize = max(Int(MarkerAtlas.pinBounds.height * MarkerAtlas.scale), Int(50 * MarkerAtlas.scale)) + 2
        private static let cellsPerRow = 4
        private let device: MTLDevice?
        private let queue: MTLCommandQueue?
        private let font: UIFont
        private let countFont: UIFont
        private let accent: UIColor
        private let lock = NSLock()
        private var cancelled = false
        var publish: (([(UInt32, Slot, CGImage?)], MTLTexture?) -> Void)?
        var reclaim: (() -> Void)?
        private struct Shelf {
            var x: Int
            let y: Int
            let height: Int
            let page: Int
        }

        private var shelves: [Shelf] = []
        private var usedHeight = [Int](repeating: 0, count: pages)
        private var compositeCount = [Int](repeating: 0, count: pages)
        private var pinLayers: (frame: [UInt8], border: [UInt8], pointer: [UInt8])?

        init(device: MTLDevice?, queue: MTLCommandQueue?, font: UIFont, countFont: UIFont, accent: UIColor, layerSprites: Bool) {
            self.device = device
            self.queue = queue
            self.font = font
            self.countFont = countFont
            self.accent = accent
            self.layerSprites = layerSprites
            if layerSprites { return }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                width: Self.side, height: Self.side, mipmapped: false)
            descriptor.textureType = .type2DArray
            descriptor.arrayLength = Self.pages
            descriptor.storageMode = .private
            descriptor.usage = .shaderRead
            texture = device?.makeTexture(descriptor: descriptor)
        }

        func reserveLayerSprites(_ count: Int) {
            let cells = Self.cellsPerRow * Self.cellsPerRow
            let pages = (count + cells - 1) / cells
            guard pages > (texture?.arrayLength ?? 0), let device else { return }
            let side = Self.cellSize * Self.cellsPerRow
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: false)
            descriptor.textureType = .type2DArray
            descriptor.arrayLength = pages
            descriptor.storageMode = .private
            descriptor.usage = .shaderRead
            guard let larger = device.makeTexture(descriptor: descriptor) else { return }
            if let old = texture {
                guard let command = queue?.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { return }
                blit.copy(from: old, sourceSlice: 0, sourceLevel: 0, to: larger, destinationSlice: 0,
                          destinationLevel: 0, sliceCount: old.arrayLength, levelCount: 1)
                blit.endEncoding()
                command.commit()
            }
            texture = larger
        }

        private func spriteLocation(_ slot: UInt32, texture: MTLTexture, width: Int, height: Int) -> (x: Int, y: Int, page: Int)? {
            let index = Int(slot) - 1, row = index / Self.cellsPerRow
            let page = row / Self.cellsPerRow
            guard page < texture.arrayLength, width <= Self.cellSize, height <= Self.cellSize else { return nil }
            return (index % Self.cellsPerRow * Self.cellSize, row % Self.cellsPerRow * Self.cellSize, page)
        }

        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }

        private func place(width: Int, height: Int) -> (x: Int, y: Int, page: Int)? {
            guard width <= Self.side, height <= Self.side else { return nil }
            var best: Int?
            for i in shelves.indices where shelves[i].x + width <= Self.side && shelves[i].height >= height {
                if best.map({ shelves[i].height < shelves[$0].height }) ?? true { best = i }
            }
            if let best {
                let shelf = shelves[best]
                shelves[best].x += width
                return (shelf.x, shelf.y, shelf.page)
            }
            for withinReserve in [true, false] {
                for page in usedHeight.indices {
                    let top = usedHeight[page]
                    let open = Self.side - compositeHeight(on: page)
                    let bottom = withinReserve ? min(open, Self.reservedRows[page]) : open
                    guard top + height <= bottom else { continue }
                    shelves.append(Shelf(x: width, y: top, height: height, page: page))
                    usedHeight[page] += height
                    return (0, top, page)
                }
            }
            return nil
        }

        private static let pinWidth = Int(MarkerAtlas.pinBounds.width * MarkerAtlas.scale) + 2
        private static let pinHeight = Int(MarkerAtlas.pinBounds.height * MarkerAtlas.scale) + 2
        private static let pinsPerRow = side / pinWidth
        private static let reservedRows = [1024, 384]
        static let pinCapacity = reservedRows.reduce(0) { $0 + (side - $1) / pinHeight * pinsPerRow }

        private func compositeHeight(on page: Int) -> Int {
            (compositeCount[page] + Self.pinsPerRow - 1) / Self.pinsPerRow * Self.pinHeight
        }

        private func placeComposite() -> (x: Int, y: Int, page: Int)? {
            // Optional sprites grow up from the bottom. Reserve space for original
            // artwork and badges so a rejected composite can still use the rich path.
            for page in usedHeight.indices.reversed() {
                let index = compositeCount[page]
                let y = Self.side - (index / Self.pinsPerRow + 1) * Self.pinHeight
                guard y >= max(usedHeight[page], Self.reservedRows[page]) else { continue }
                compositeCount[page] += 1
                return (index % Self.pinsPerRow * Self.pinWidth, y, page)
            }
            return nil
        }

        func rasterize(_ requests: [(UInt32, Key)], composite: Bool) {
            var batch: [(UInt32, CGImage)] = []
            batch.reserveCapacity(24)
            for (index, key) in requests {
                guard !isCancelled else { return }
                autoreleasepool {
                    if let bitmap = rasterize(key) { batch.append((index, bitmap)) }
                }
                if batch.count == 24 {
                    if !upload(batch, composite: composite) { return }
                    batch.removeAll(keepingCapacity: true)
                }
            }
            upload(batch, composite: composite)
        }

        @discardableResult
        func upload(_ bitmaps: [(UInt32, CGImage)], composite: Bool = false) -> Bool {
            guard !bitmaps.isEmpty, !isCancelled else { return !isCancelled }
            guard let device else {
                publish?(bitmaps.compactMap { index, bitmap in
                    guard place(width: bitmap.width + 2, height: bitmap.height + 2) != nil else { return nil }
                    return (index, Slot(info: info(bitmap, page: 0)), bitmap)
                }, nil)
                return true
            }
            guard let texture, let command = queue?.makeCommandBuffer(),
                  let encoder = command.makeBlitCommandEncoder() else { return false }
            var updates: [(UInt32, Slot, CGImage?)] = []
            let side = Float(texture.width)
            for (index, bitmap) in bitmaps {
                // Transparent one-pixel gutters protect linear filter samples.
                let width = bitmap.width + 2, height = bitmap.height + 2
                let stride = (width * 4 + 255) & ~255
                let location = layerSprites ? spriteLocation(index, texture: texture, width: width, height: height)
                    : composite ? placeComposite() : place(width: width, height: height)
                guard let location else {
                    if composite { break }
                    if !layerSprites, width <= Self.side, height <= Self.side { reclaim?() }
                    continue
                }
                guard let buffer = device.makeBuffer(length: stride * height, options: .storageModeShared),
                      let context = CGContext(data: buffer.contents(), width: width, height: height,
                          bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                context.clear(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(bitmap, in: CGRect(x: 1, y: 1, width: bitmap.width, height: bitmap.height))
                encoder.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: stride,
                    sourceBytesPerImage: stride * height, sourceSize: MTLSize(width: width, height: height, depth: 1),
                    to: texture, destinationSlice: location.page, destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: location.x, y: location.y, z: 0))
                let uv = SIMD4(Float(location.x + 1), Float(location.y + 1), Float(bitmap.width), Float(bitmap.height)) / side
                updates.append((index, Slot(uv: uv, info: info(bitmap, page: location.page)), nil))
            }
            encoder.endEncoding()
            command.commit()
            if !updates.isEmpty { publish?(updates, texture) }
            return !composite || updates.count == bitmaps.count
        }

        private func info(_ bitmap: CGImage, page: Int) -> SIMD4<Float> {
            SIMD4(Float(CGFloat(bitmap.width) / MarkerAtlas.scale),
                  Float(CGFloat(bitmap.height) / MarkerAtlas.scale), Float(page), 1)
        }

        func rasterize(_ key: Key) -> CGImage? {
            switch key {
            case .frame:
                return bitmap(64, 64) { ctx in
                    let disc = CGRect(x: 18, y: 18, width: 28, height: 28)
                    ctx.setShadow(offset: .zero, blur: 7.5, color: UIColor.black.cgColor)
                    ctx.setFillColor(UIColor.white.cgColor)
                    ctx.fillEllipse(in: disc)
                    ctx.fillEllipse(in: disc)
                }
            case .border:
                return bitmap(38, 38) { ctx in
                    ctx.setStrokeColor(UIColor.white.cgColor); ctx.setLineWidth(2)
                    ctx.strokeEllipse(in: CGRect(x: 2, y: 2, width: 34, height: 34))
                }
            case .pointer:
                return bitmap(22, 19) { ctx in
                    ctx.setShadow(offset: .zero, blur: 3, color: UIColor.black.withAlphaComponent(0.75).cgColor)
                    ctx.setFillColor(UIColor.white.cgColor)
                    ctx.move(to: CGPoint(x: 6, y: 6)); ctx.addLine(to: CGPoint(x: 16, y: 6))
                    ctx.addLine(to: CGPoint(x: 11, y: 13)); ctx.closePath(); ctx.fillPath()
                }
            case .player:
                return bitmap(40, 40) { ctx in
                    let disc = CGRect(x: 12, y: 12, width: 16, height: 16)
                    ctx.setShadow(offset: .zero, blur: 3, color: UIColor.black.withAlphaComponent(0.35).cgColor)
                    ctx.setFillColor(accent.cgColor); ctx.fillEllipse(in: disc)
                    ctx.setShadow(offset: .zero, blur: 0)
                    ctx.setStrokeColor(UIColor.white.cgColor); ctx.setLineWidth(3); ctx.strokeEllipse(in: disc)
                }
            case .selection:
                return artwork(OEMResources.image("Source/images/UI/marker-select.webp"), size: 30, contain: true)
            case .hover:
                return artwork(OEMResources.image("Source/images/UI/marker-hover.webp"), size: 36, contain: true)
            case .image(let key, let sub, let contain):
                let folder = sub ? "marker/sub" : key.hasSuffix("_spot") ? "marker" : "item"
                return artwork(OEMResources.image("Source/images/\(folder)/\(key).webp"),
                               size: sub ? 40 : contain ? 50 : 32, contain: contain)
            case .tier(let tier):
                let colors = MarkerBadge.colors(tier)
                return badge("\(tier < 0 ? "B" : "L")\(tier.magnitude)", height: 16, inset: 3,
                             fill: markerColor(colors.background, alpha: colors.background == 0 ? 0 : 1),
                             color: markerColor(colors.text), count: false)
            case .count(let count, let noFrame):
                return badge(String(count), height: 18, inset: 4,
                             fill: accent.withAlphaComponent(noFrame ? 0.9 : 1), color: markerColor(0x333333), count: true)
            case .staticMarker(let image): return pin(image, completed: false, offLayer: false)
            case .completedMarker(let image, let offLayer): return pin(image, completed: true, offLayer: offLayer)
            case .label: return nil
            }
        }

        private func pixels(_ image: CGImage, width: Int, height: Int, rect: CGRect) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: rect)
                return true
            }
            return drawn ? bytes : nil
        }

        private func pin(_ image: String, completed: Bool, offLayer: Bool) -> CGImage? {
            let bounds = MarkerAtlas.pinBounds
            let scale = MarkerAtlas.scale
            let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
            func layer(_ key: Key, centerY: CGFloat) -> [UInt8]? {
                guard let bitmap = rasterize(key) else { return nil }
                let w = CGFloat(bitmap.width), h = CGFloat(bitmap.height)
                let rect = CGRect(x: -bounds.minX * scale - w / 2,
                                  y: (bounds.maxY - centerY) * scale - h / 2, width: w, height: h)
                return pixels(bitmap, width: width, height: height, rect: rect)
            }
            if pinLayers == nil {
                // CGContext counts y from the bottom. The shader's icon center
                // is -16 pt from the anchor and its pointer center is +5.5 pt.
                guard let frame = layer(.frame, centerY: -16), let border = layer(.border, centerY: -16),
                      let pointer = layer(.pointer, centerY: 5.5) else { return nil }
                pinLayers = (frame, border, pointer)
            }
            guard let layers = pinLayers,
                  var icon = layer(.image(image, sub: false, contain: false), centerY: -16) else { return nil }
            let frameTint = completed ? [255, 196, 40] : [248, 248, 248]
            func over(_ source: Int, _ base: Int, _ alpha: Int) -> Int {
                source + (base * (255 - alpha) + 127) / 255
            }
            // Blend sRGB-encoded premultiplied bytes, like the unorm Metal atlas.
            for i in stride(from: 0, to: icon.count, by: 4) {
                let frameAlpha = Int(layers.frame[i + 3]), borderAlpha = Int(layers.border[i + 3])
                let iconAlpha = Int(icon[i + 3]), pointerAlpha = Int(layers.pointer[i + 3])
                let gray = offLayer ? Int((0.2126 * Double(icon[i]) + 0.7152 * Double(icon[i + 1])
                                           + 0.0722 * Double(icon[i + 2])).rounded()) : 0
                for channel in 0..<3 {
                    let index = i + channel
                    let frame = (Int(layers.frame[index]) * frameTint[channel] + 127) / 255
                    let border = (Int(layers.border[index]) * 248 + 127) / 255
                    let pointer = (Int(layers.pointer[index]) * 248 + 127) / 255
                    let pixel = offLayer ? gray : Int(icon[index])
                    icon[index] = UInt8(over(pointer, over(pixel, over(border, frame, borderAlpha), iconAlpha), pointerAlpha))
                }
                icon[i + 3] = UInt8(over(pointerAlpha, over(iconAlpha, over(borderAlpha, frameAlpha, borderAlpha),
                                                                          iconAlpha), pointerAlpha))
            }
            guard let provider = CGDataProvider(data: Data(icon) as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }

        private func artwork(_ image: UIImage?, size: CGFloat, contain: Bool) -> CGImage? {
            guard let image, image.size.width > 0, image.size.height > 0 else { return nil }
            let x = size / image.size.width, y = size / image.size.height
            let ratio = contain ? min(x, y) : max(x, y)
            let width = image.size.width * ratio, height = image.size.height * ratio
            return bitmap(size, size) { _ in
                image.draw(in: CGRect(x: (size - width) / 2, y: (size - height) / 2, width: width, height: height))
            }
        }

        private func badge(_ text: String, height: CGFloat, inset: CGFloat, fill: UIColor,
                           color: UIColor, count: Bool) -> CGImage? {
            let attributed = NSAttributedString(string: text, attributes: [
                .font: count ? countFont : font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
                NSAttributedString.Key(kCTStrokeColorAttributeName as String): color.cgColor,
                NSAttributedString.Key(kCTStrokeWidthAttributeName as String): -4.07
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let advance = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let width = ceil(max(height, advance + inset * 2) * MarkerAtlas.scale) / MarkerAtlas.scale
            let padding: CGFloat = 5
            return bitmap(width + 2 * padding, height + 2 * padding) { ctx in
                let rect = CGRect(x: padding, y: padding, width: width, height: height)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: count ? -1 : 0, height: 1), blur: count ? 1 : 2,
                              color: UIColor.black.withAlphaComponent(count ? 0.8 : 0.6).cgColor)
                ctx.setFillColor(fill.cgColor)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
                ctx.fillPath()
                ctx.restoreGState()
                ctx.translateBy(x: (width - advance) / 2 + padding, y: padding + (height + ascent - descent) / 2)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textMatrix = .identity
                CTLineDraw(line, ctx)
            }
        }

        private func bitmap(_ width: CGFloat, _ height: CGFloat, draw: (CGContext) -> Void) -> CGImage? {
            let format = UIGraphicsImageRendererFormat()
            format.scale = MarkerAtlas.scale
            format.opaque = false
            format.preferredRange = .standard
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
                .image { draw($0.cgContext) }.cgImage
        }
    }
}
