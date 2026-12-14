import Foundation
import CoreImage
import CoreVideo
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import Metal

/// Metal-backed frame compositor for scaling (Fit/Fill/Stretch), webcam PiP overlay,
/// and text/image overlays. Uses zero-copy 1:1 passthrough when output matches source with no overlays.
final class FrameCompositor {
    private let ciContext: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var textCache: [String: (signature: String, image: CIImage)] = [:]
    private var imageCache: [String: CIImage] = [:]

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            ])
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    /// Computes normalized top-left origin rect for an overlay inside `(outputW, outputH)`.
    static func overlayRect(
        item: OverlayItem,
        contentAspect: CGFloat,
        outputSize: CGSize
    ) -> CGRect {
        let w = max(16, outputSize.width * CGFloat(item.width))
        let h = max(16, w * max(0.05, contentAspect))
        let m = min(outputSize.width, outputSize.height) * CGFloat(item.margin)

        let x: CGFloat
        let y: CGFloat
        switch item.anchor {
        case .custom:
            x = CGFloat(item.x) * outputSize.width
            y = CGFloat(item.y) * outputSize.height
        case .topLeft:
            x = m; y = m
        case .topCenter:
            x = (outputSize.width - w) / 2; y = m
        case .topRight:
            x = outputSize.width - w - m; y = m
        case .middleLeft:
            x = m; y = (outputSize.height - h) / 2
        case .center:
            x = (outputSize.width - w) / 2; y = (outputSize.height - h) / 2
        case .middleRight:
            x = outputSize.width - w - m; y = (outputSize.height - h) / 2
        case .bottomLeft:
            x = m; y = outputSize.height - h - m
        case .bottomCenter:
            x = (outputSize.width - w) / 2; y = outputSize.height - h - m
        case .bottomRight:
            x = outputSize.width - w - m; y = outputSize.height - h - m
        }
        return CGRect(
            x: max(0, min(outputSize.width - w, x)),
            y: max(0, min(outputSize.height - h, y)),
            width: min(outputSize.width, w),
            height: min(outputSize.height, h)
        )
    }

    /// Produces a composited `CVPixelBuffer` at exact `(outputWidth, outputHeight)` BGRA,
    /// or returns `source` zero-copy untouched when 1:1 exact with no overlays.
    func compose(
        source: CVPixelBuffer,
        outputWidth: Int,
        outputHeight: Int,
        scaleMode: ScaleMode,
        backgroundHex: String,
        mirrorSource: Bool,
        webcamFrame: CVPixelBuffer?,
        mirrorWebcam: Bool,
        overlays: [OverlayItem],
        pool: CVPixelBufferPool?
    ) -> CVPixelBuffer? {
        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        let activeOverlays = overlays.filter { $0.visible }

        // Zero-copy 1:1 passthrough (exact pixels, zero scaling distortion!).
        if srcW == outputWidth,
           srcH == outputHeight,
           !mirrorSource,
           activeOverlays.isEmpty,
           CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA {
            return source
        }

        guard let outBuf = allocatePixelBuffer(width: outputWidth, height: outputHeight, pool: pool) else {
            return nil
        }

        let targetRect = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        let bg = Formatters.parseHexColor(backgroundHex)
        var canvas = CIImage(color: CIColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0))
            .cropped(to: targetRect)

        // Prepare source image
        var srcImg = CIImage(cvPixelBuffer: source)
        if mirrorSource {
            srcImg = srcImg.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                .translatedBy(x: -srcImg.extent.width, y: 0))
        }
        let placedSource = fitImage(srcImg, into: targetRect.size, mode: scaleMode)
        canvas = placedSource.composited(over: canvas).cropped(to: targetRect)

        // Composite overlays in Z-order (CIImage coordinate origin is bottom-left!)
        for item in activeOverlays {
            guard let layer = buildOverlayImage(
                item: item,
                outputSize: targetRect.size,
                webcamFrame: webcamFrame,
                mirrorWebcam: mirrorWebcam
            ) else { continue }
            canvas = layer.composited(over: canvas).cropped(to: targetRect)
        }

        ciContext.render(canvas, to: outBuf, bounds: targetRect, colorSpace: colorSpace)
        return outBuf
    }

    func makePreviewCGImage(from pixelBuffer: CVPixelBuffer, maxWidth: CGFloat = 1280) -> CGImage? {
        let img = CIImage(cvPixelBuffer: pixelBuffer)
        let w = img.extent.width
        guard w > 0 else { return nil }
        let scaled: CIImage
        if w > maxWidth {
            let s = maxWidth / w
            scaled = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        } else {
            scaled = img
        }
        return ciContext.createCGImage(scaled, from: scaled.extent, format: .BGRA8, colorSpace: colorSpace)
    }

    func savePNG(pixelBuffer: CVPixelBuffer, to url: URL) throws {
        let img = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cg = ciContext.createCGImage(img, from: img.extent, format: .BGRA8, colorSpace: colorSpace) else {
            throw NSError(domain: "Framelock", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to render screenshot"])
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Framelock", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG writer"])
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "Framelock", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
        }
    }

    private func fitImage(_ image: CIImage, into target: CGSize, mode: ScaleMode) -> CIImage {
        let src = image.extent.size
        guard src.width > 0, src.height > 0 else { return image }
        let normalized = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))

        switch mode {
        case .stretch:
            let sx = target.width / src.width
            let sy = target.height / src.height
            return normalized.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        case .fit:
            let s = min(target.width / src.width, target.height / src.height)
            let dx = (target.width - src.width * s) / 2.0
            let dy = (target.height - src.height * s) / 2.0
            return normalized.transformed(by: CGAffineTransform(scaleX: s, y: s))
                .transformed(by: CGAffineTransform(translationX: dx, y: dy))
        case .fill:
            let s = max(target.width / src.width, target.height / src.height)
            let dx = (target.width - src.width * s) / 2.0
            let dy = (target.height - src.height * s) / 2.0
            return normalized.transformed(by: CGAffineTransform(scaleX: s, y: s))
                .transformed(by: CGAffineTransform(translationX: dx, y: dy))
        }
    }

    private func buildOverlayImage(
        item: OverlayItem,
        outputSize: CGSize,
        webcamFrame: CVPixelBuffer?,
        mirrorWebcam: Bool
    ) -> CIImage? {
        var raw: CIImage?
        switch item.kind {
        case .webcam:
            guard let cam = webcamFrame else { return nil }
            var ci = CIImage(cvPixelBuffer: cam)
            if mirrorWebcam {
                ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -ci.extent.width, y: 0))
            }
            raw = ci
        case .text:
            raw = cachedTextImage(for: item, outputWidth: outputSize.width)
        case .image:
            guard let path = item.imagePath else { return nil }
            raw = cachedFileImage(path: path)
        }

        guard var img = raw, img.extent.width > 0, img.extent.height > 0 else { return nil }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))

        let aspect = img.extent.height / img.extent.width
        let topLeftRect = Self.overlayRect(item: item, contentAspect: aspect, outputSize: outputSize)

        let sx = topLeftRect.width / img.extent.width
        let sy = topLeftRect.height / img.extent.height
        img = img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        // Optional clean rounded corners for webcam PiP
        if item.kind == .webcam && item.roundedCorners {
            let radius = min(topLeftRect.width, topLeftRect.height) * 0.08
            if let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
                "inputExtent": CIVector(x: 0, y: 0, z: topLeftRect.width, w: topLeftRect.height),
                "inputRadius": radius,
                "inputColor": CIColor.white
            ])?.outputImage {
                let clear = CIImage(color: .clear).cropped(to: CGRect(origin: .zero, size: topLeftRect.size))
                if let blended = CIFilter(name: "CIBlendWithMask", parameters: [
                    kCIInputImageKey: img,
                    kCIInputBackgroundImageKey: clear,
                    kCIInputMaskImageKey: mask
                ])?.outputImage {
                    img = blended.cropped(to: CGRect(origin: .zero, size: topLeftRect.size))
                }
            }
        }

        if item.opacity < 0.999 {
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, min(1, item.opacity))))
            ])
        }

        // Convert top-left layout rect to CoreImage's bottom-left origin.
        let ciY = outputSize.height - topLeftRect.maxY
        return img.transformed(by: CGAffineTransform(translationX: topLeftRect.minX, y: ciY))
    }

    private func cachedFileImage(path: String) -> CIImage? {
        if let cached = imageCache[path] { return cached }
        guard let loaded = CIImage(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        imageCache[path] = loaded
        return loaded
    }

    private func cachedTextImage(for item: OverlayItem, outputWidth: CGFloat) -> CIImage? {
        let sig = "\(item.text)|\(item.textColorHex)|\(item.outlineColorHex)|\(item.shadow)|\(Int(outputWidth))"
        if let entry = textCache[item.id], entry.signature == sig {
            return entry.image
        }
        guard !item.text.isEmpty else { return nil }

        // Pure CoreText + CoreGraphics rendering (zero AppKit initialization, safe in headless CLI & background threads).
        let fontSize = max(24, outputWidth * CGFloat(item.width) * 0.22)
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let tc = Formatters.parseHexColor(item.textColorHex)
        let oc = Formatters.parseHexColor(item.outlineColorHex)
        let textColor = CGColor(srgbRed: tc.r, green: tc.g, blue: tc.b, alpha: tc.a)
        let outlineColor = CGColor(srgbRed: oc.r, green: oc.g, blue: oc.b, alpha: oc.a)

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor,
            kCTStrokeColorAttributeName: outlineColor,
            kCTStrokeWidthAttributeName: -4.0
        ]
        let cfStr = CFAttributedStringCreate(kCFAllocatorDefault, item.text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(cfStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let pad: CGFloat = 18
        let w = max(2, Int(ceil(lineWidth + pad * 2)))
        let h = max(2, Int(ceil(ascent + descent + pad * 2)))

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        if item.shadow {
            ctx.setShadow(
                offset: CGSize(width: 0, height: -2),
                blur: 6,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.72)
            )
        }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: pad, y: pad + descent)
        CTLineDraw(line, ctx)

        guard let cg = ctx.makeImage() else { return nil }
        let ci = CIImage(cgImage: cg)
        textCache[item.id] = (sig, ci)
        return ci
    }

    private func allocatePixelBuffer(width: Int, height: Int, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        if let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess {
            return pixelBuffer
        }
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        return pixelBuffer
    }
}
