import AppKit
import MetalKit
import ConductorCore

typealias Rect = CGRect
typealias V4 = SIMD4<Float>

private let shader = """
#include <metal_stdlib>
using namespace metal;
struct Quad { float4 box, color, shape, clip; };
struct Vertex { float4 pos [[position]]; float2 uv; float2 point; float4 color; float4 shape; float4 clip; };
vertex Vertex vertexMain(uint i [[vertex_id]], constant Quad &q [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    float2 uv = float2(i & 1, i >> 1);
    float2 p = q.box.xy + uv*q.box.zw;
    return {float4((p/size*2-1)*float2(1,-1),0,1), uv, p, q.color, q.shape, q.clip};
}
fragment float4 fragmentMain(Vertex v [[stage_in]], texture2d<float> image [[texture(0)]]) {
    if (any(v.point < v.clip.xy) || any(v.point >= v.clip.zw)) discard_fragment();
    if (v.shape.w > 0) {
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        return image.sample(s,v.uv)*v.color;
    }
    float radius = v.shape.z;
    float2 d = abs(v.uv-0.5)*v.shape.xy - v.shape.xy*0.5 + radius;
    float dist = length(max(d,0.0)) + min(max(d.x,d.y),0.0) - radius;
    float a = v.color.a * saturate(0.5 - dist / max(fwidth(dist),0.01));
    return float4(v.color.rgb*a, a);
}
"""

private struct Quad {
    var box, color, shape, clip: V4
}

private struct LabelKey: Hashable {
    var text: String
    var width, size: CGFloat
    var bold, wrap, icon: Bool
    var truncateHead = false
    var lineSpacing: CGFloat
    var style: MetalChatMarkdown.Style
    var scale: CGFloat
}

private struct TileKey: Hashable {
    let label: LabelKey
    let strip, column: Int
}

private final class Tile {
    let texture: MTLTexture
    let size: CGSize
    var used: Int
    var bytes: Int { max(texture.allocatedSize, texture.width * texture.height * 4) }
    init(_ texture: MTLTexture, scale: CGFloat, frame: Int) {
        self.texture = texture
        size = CGSize(width: CGFloat(texture.width)/scale, height: CGFloat(texture.height)/scale)
        used = frame
    }
}

/// Metal owns compositing and clipping. AppKit shapes each unique text run once,
/// including fallback fonts and emoji. No view hierarchy or full-window bitmap.
@MainActor final class Canvas {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let white: MTLTexture
    private var encoder: MTLRenderCommandEncoder!
    let selection = MetalRichSelection()
    private var richText = [LabelKey:MetalRichLayout]()
    private var metrics = [LabelKey: CGSize]()
    private var cache = [TileKey: Tile]()
    private(set) var cost = 0
    private(set) var frame = 0
    private(set) var misses = 0
    private(set) var size = CGSize.zero
    var scale: CGFloat = 1
    var clip = Rect.zero
    private var appearanceName: NSAppearance.Name?
    private var isDark = false
    private let limit = 64 * 1024 * 1024

    init(_ device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue(),
              let fallback = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm,
                    width: 1, height: 1, mipmapped: false)) else { throw ConductorError("Metal resources unavailable.") }
        self.queue = queue
        white = fallback
        let lib = try device.makeLibrary(source: shader, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vertexMain")
        desc.fragmentFunction = lib.makeFunction(name: "fragmentMain")
        let color = desc.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try device.makeRenderPipelineState(descriptor: desc)
    }

    @discardableResult
    func render(_ target: MTLTexture, scale: CGFloat, drawable: CAMetalDrawable? = nil,
                appearance: NSAppearance? = nil, scene: () -> Void) -> MTLCommandBuffer? {
        let appearance = appearance ?? NSApp.effectiveAppearance
        if appearanceName != appearance.name {
            appearanceName = appearance.name
            isDark = appearance.isDark
            richText.removeAll()
            metrics.removeAll()
            cache.removeAll()
            cost = 0
        }
        self.scale = scale
        size = .init(width: CGFloat(target.width)/scale, height: CGFloat(target.height)/scale)
        clip = Rect(origin: .zero, size: size)
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = target
        color.loadAction = .clear
        color.clearColor = MetalColor.background.clearColor(dark: isDark)
        color.storeAction = .store
        guard let command = queue.makeCommandBuffer(),
              let enc = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        frame += 1
        selection.regions.removeAll(keepingCapacity:true)
        encoder = enc
        enc.setRenderPipelineState(pipeline)
        var dimensions = SIMD2<Float>(Float(size.width),Float(size.height))
        enc.setVertexBytes(&dimensions, length: 8, index: 1)
        appearance.performAsCurrentDrawingAppearance(scene)
        enc.endEncoding()
        encoder = nil
        if let drawable { command.present(drawable) }
        command.commit()
        if cost > limit || cache.count > 2400 {
            for (key,tile) in cache.sorted(by: { $0.value.used < $1.value.used }) {
                if cost < limit*3/4 && cache.count <= 1800 { break }
                cache[key] = nil
                cost -= tile.bytes
            }
        }
        return command
    }

    func box(_ r: Rect, _ color: MetalColor, _ radius: CGFloat = 0, image: MTLTexture? = nil) {
        guard !r.isEmpty, clip.intersects(r) else { return }
        let rgb = color.rgb(dark: isDark)
        let tint = V4(Float(rgb >> 16 & 255)/255, Float(rgb >> 8 & 255)/255, Float(rgb & 255)/255, 1)
        var q = Quad(box: V4(Float(r.minX),Float(r.minY),Float(r.width),Float(r.height)), color: tint,
                     shape: V4(Float(r.width), Float(r.height), Float(radius), image == nil ? 0 : 1),
                     clip: V4(Float(clip.minX),Float(clip.minY),Float(clip.maxX),Float(clip.maxY)))
        encoder.setVertexBytes(&q, length: MemoryLayout<Quad>.stride, index: 0)
        encoder.setFragmentTexture(image ?? white, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    @discardableResult
    func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ pt: CGFloat = 14,
               _ color: MetalColor = ink, bold: Bool = false, wrap: Bool = false,
               icon: Bool = false, truncateHead: Bool = false, measure: Bool = false, style: MetalChatMarkdown.Style = .plain,
               lineSpacing: CGFloat = 3, rasterWidth:CGFloat? = nil) -> CGSize {
        guard width > 0, !text.isEmpty else { return .zero }
        let key = LabelKey(text: text, width: floor(width), size: pt, bold: bold, wrap: wrap, icon: icon, truncateHead: truncateHead, lineSpacing: lineSpacing, style: style, scale: scale)
        let size: CGSize
        if let cached = metrics[key] {
            size = cached
        } else {
            size = measureLabel(key)
            if metrics.count >= 2400 { metrics.removeAll(keepingCapacity: true) }
            metrics[key] = size
        }
        guard !measure else { return size }
        let origin = CGPoint(x: (x*scale).rounded()/scale, y: (y*scale).rounded()/scale)
        let raster = CGSize(width:rasterWidth ?? size.width,height:size.height)
        let visible = Rect(origin: origin, size: raster).intersection(clip)
        guard !visible.isEmpty else { return size }

        // Shape at full height, but only rasterize strips intersecting the viewport.
        // A very narrow panel can wrap even a short fragment onto hundreds of lines.
        let stripHeight = 1024
        let first = max(0, Int(floor((visible.minY - origin.y)*scale)) / stripHeight)
        let last = max(first, (Int(ceil((visible.maxY - origin.y)*scale))-1) / stripHeight)
        let columnWidth = rasterWidth == nil ? max(1,Int(ceil(raster.width*scale))) : 2048
        let left = max(0,Int(floor((visible.minX-origin.x)*scale))/columnWidth)
        let right = max(left,(Int(ceil((visible.maxX-origin.x)*scale))-1)/columnWidth)
        for column in left...right {
          for strip in first...last {
            let tileKey = TileKey(label: key, strip: strip, column: column)
            let pixelX = column * columnWidth
            let pixelY = strip * stripHeight
            let tile: Tile
            if let existing = cache[tileKey] { tile = existing }
            else {
                guard let next = makeTile(key,size:raster,pixelX:pixelX,pixelY:pixelY,width:columnWidth,limit:stripHeight) else { continue }
                cache[tileKey] = next
                cost += next.bytes
                misses += 1
                tile = next
            }
            tile.used = frame
            let point = CGPoint(x: origin.x + CGFloat(pixelX)/scale, y: origin.y + CGFloat(pixelY)/scale)
            box(Rect(origin: point, size: tile.size), style == .plain ? color : .white, image: tile.texture)
          }
        }
        return size
    }

    private func attributedString(_ key: LabelKey) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = key.wrap ? .byWordWrapping : key.truncateHead ? .byTruncatingHead : .byTruncatingTail
        paragraph.lineSpacing = key.wrap ? key.lineSpacing : 0
        let font = NSFont.systemFont(ofSize: key.size, weight: key.bold ? .semibold : .regular)
        return NSAttributedString(string: key.text, attributes: [.font: font, .foregroundColor: NSColor.white,
                                                                        .paragraphStyle: paragraph])
    }

    private func drawingOptions(_ key: LabelKey) -> NSString.DrawingOptions {
        key.wrap ? [.usesLineFragmentOrigin, .usesFontLeading] :
                   [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
    }

    private func layout(_ key:LabelKey) -> MetalRichLayout {
        if let cached = richText[key] { return cached }
        let layout = MetalRichLayout(text:key.text,style:key.style,width:key.width,pt:key.size,dark:isDark)
        if richText.count >= 96 { richText.removeAll(keepingCapacity:true) }
        richText[key] = layout
        return layout
    }

    func richLayout(_ text:String, width:CGFloat, pt:CGFloat, style:MetalChatMarkdown.Style) -> MetalRichLayout {
        layout(LabelKey(text:text,width:floor(width),size:pt,bold:false,wrap:true,icon:false,
                        lineSpacing:3,style:style,scale:scale))
    }

    private func measureLabel(_ key: LabelKey) -> CGSize {
        if key.style != .plain { return layout(key).size }
        if key.icon { return CGSize(width: key.size, height: key.size) }
        let limit = CGSize(width: max(1,key.width), height: key.wrap ? CGFloat.greatestFiniteMagnitude : ceil(key.size*1.45))
        let bounds = attributedString(key).boundingRect(with: limit, options: drawingOptions(key))
        let width = min(limit.width, ceil(bounds.width)+2)
        let height = min(limit.height, ceil(bounds.height)+2)
        return CGSize(width: ceil(width*scale)/scale, height: ceil(height*scale)/scale)
    }

    private func makeTile(_ key: LabelKey, size: CGSize, pixelX:Int, pixelY: Int, width:Int, limit: Int) -> Tile? {
        let w = min(width,Int(ceil(size.width*scale))-pixelX)
        let h = min(limit, Int((size.height*scale).rounded()) - pixelY)
        guard w > 0, h > 0, let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                  bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
              let data = context.data else { return nil }
        context.translateBy(x: -CGFloat(pixelX), y: CGFloat(h + pixelY))
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        let rect = Rect(origin: .zero, size: size)
        if key.icon, key.text == "conductor.mark" {
            // Same 40-point coordinate space as ConductorKit's ConductorMark.
            let unit = rect.width / 40
            for (i, top) in [CGFloat(16), 5.7, 9.8].enumerated() {
                let bottom = [CGFloat(30.2), 34.3, 24][i]
                let x = CGFloat(i) * 10.6 + 4.8
                let stroke = NSBezierPath()
                stroke.lineWidth = 6.4 * unit
                stroke.lineCapStyle = .round
                stroke.move(to: CGPoint(x: x * unit, y: bottom * unit))
                stroke.line(to: CGPoint(x: (x + (bottom - top) * 0.30) * unit, y: top * unit))
                (i == 2 ? ink : accent).native.setStroke()
                stroke.stroke()
            }
        } else if key.icon, let icon = NSImage(systemSymbolName: key.text, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white])) {
            let ratio = min(rect.width/icon.size.width, rect.height/icon.size.height)
            let iw = icon.size.width*ratio, ih = icon.size.height*ratio
            icon.draw(in: Rect(x:(rect.width-iw)/2,y:(rect.height-ih)/2,width:iw,height:ih),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            if key.style != .plain {
                let region = Rect(x:CGFloat(pixelX)/scale,y:CGFloat(pixelY)/scale,width:CGFloat(w)/scale,height:CGFloat(h)/scale)
                layout(key).draw(in:region)
            } else {
                attributedString(key).draw(with: rect, options: drawingOptions(key))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        texture.replace(region: MTLRegionMake2D(0,0,w,h), mipmapLevel: 0, withBytes: data, bytesPerRow: w*4)
        return Tile(texture, scale: scale, frame: frame)
    }
}
