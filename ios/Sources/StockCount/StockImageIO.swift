import AVFoundation
import CoreVideo
import UIKit

/// Converts camera images and LiDAR depth into the counter's float planes, and back into
/// pictures for the review screen.
enum StockImageIO {
    struct Planes {
        var luma: FloatImage
        var cb: FloatImage
        var cr: FloatImage
        /// Pixel offset of the planes inside the full image (they may be a crop).
        var originX: Int
        var originY: Int
    }

    /// Luma and colour-difference planes (BT.601, 0..1 and about -0.5..0.5) of a region of a
    /// CGImage. `crop` is in the image's own pixels; nil takes the whole image.
    static func planes(from image: CGImage, crop: CGRect? = nil) -> Planes? {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let r = (crop ?? full).integral.intersection(full)
        guard r.width >= 8, r.height >= 8, let cropped = image.cropping(to: r) else { return nil }
        let w = cropped.width, h = cropped.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var y = [Float](repeating: 0, count: w * h)
        var cb = [Float](repeating: 0, count: w * h)
        var cr = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let R = Float(rgba[4 * i]) / 255, G = Float(rgba[4 * i + 1]) / 255, B = Float(rgba[4 * i + 2]) / 255
            let Y = 0.299 * R + 0.587 * G + 0.114 * B
            y[i] = Y
            cb[i] = 0.564 * (B - Y)
            cr[i] = 0.713 * (R - Y)
        }
        return Planes(luma: FloatImage(width: w, height: h, pixels: y), cb: FloatImage(width: w, height: h, pixels: cb),
                      cr: FloatImage(width: w, height: h, pixels: cr), originX: Int(r.minX), originY: Int(r.minY))
    }

    /// The same planes from a full-range 4:2:0 camera buffer (ARKit's captured image).
    static func planes(from buffer: CVPixelBuffer, crop: CGRect? = nil) -> Planes? {
        guard CVPixelBufferGetPlaneCount(buffer) >= 2 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let W = CVPixelBufferGetWidthOfPlane(buffer, 0), H = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let full = CGRect(x: 0, y: 0, width: W, height: H)
        let r = (crop ?? full).integral.intersection(full)
        guard r.width >= 8, r.height >= 8,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let yp = yBase.assumingMemoryBound(to: UInt8.self), cp = cBase.assumingMemoryBound(to: UInt8.self)
        let x0 = Int(r.minX), y0 = Int(r.minY), w = Int(r.width), h = Int(r.height)
        var y = [Float](repeating: 0, count: w * h)
        var cb = [Float](repeating: 0, count: w * h)
        var cr = [Float](repeating: 0, count: w * h)
        for j in 0..<h {
            let sy = y0 + j
            for i in 0..<w {
                let sx = x0 + i
                y[j * w + i] = Float(yp[sy * yRow + sx]) / 255
                let ci = (sy / 2) * cRow + (sx / 2) * 2
                cb[j * w + i] = (Float(cp[ci]) - 128) / 255
                cr[j * w + i] = (Float(cp[ci + 1]) - 128) / 255
            }
        }
        return Planes(luma: FloatImage(width: w, height: h, pixels: y), cb: FloatImage(width: w, height: h, pixels: cb),
                      cr: FloatImage(width: w, height: h, pixels: cr), originX: x0, originY: y0)
    }

    /// LiDAR depth of a photo as metres per pixel.
    static func depthImage(from data: AVDepthData) -> DepthImage? {
        let converted = data.depthDataType == kCVPixelFormatType_DepthFloat32 ? data : data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        return depthImage(from: converted.depthDataMap, confidence: nil)
    }

    /// Depth from a Float32 buffer (ARKit scene depth or a converted photo depth map), with an
    /// optional confidence buffer (ARKit: 0 low, 1 medium, 2 high).
    static func depthImage(from buffer: CVPixelBuffer, confidence: CVPixelBuffer?) -> DepthImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(buffer)
        var depth = [Float](repeating: 0, count: w * h)
        for j in 0..<h {
            let p = (base + j * row).assumingMemoryBound(to: Float32.self)
            for i in 0..<w { depth[j * w + i] = p[i] }
        }
        var conf: [UInt8]?
        if let c = confidence {
            CVPixelBufferLockBaseAddress(c, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(c, .readOnly) }
            if CVPixelBufferGetWidth(c) == w, CVPixelBufferGetHeight(c) == h, let cb = CVPixelBufferGetBaseAddress(c) {
                let crow = CVPixelBufferGetBytesPerRow(c)
                var out = [UInt8](repeating: 0, count: w * h)
                for j in 0..<h {
                    let p = (cb + j * crow).assumingMemoryBound(to: UInt8.self)
                    for i in 0..<w { out[j * w + i] = p[i] }
                }
                conf = out
            }
        }
        return DepthImage(width: w, height: h, depth: depth, confidence: conf)
    }

    /// Intrinsics of the LiDAR photo, scaled to an image of the given size.
    static func intrinsics(of data: AVDepthData, forWidth width: Int, height: Int) -> CameraIntrinsics? {
        guard let cal = data.cameraCalibrationData else { return nil }
        let k = cal.intrinsicMatrix
        let ref = cal.intrinsicMatrixReferenceDimensions
        guard ref.width > 0, ref.height > 0 else { return nil }
        let base = CameraIntrinsics(fx: Double(k.columns.0.x), fy: Double(k.columns.1.y),
                                    cx: Double(k.columns.2.x), cy: Double(k.columns.2.y))
        return base.scaled(x: Double(width) / Double(ref.width), y: Double(height) / Double(ref.height))
    }

    // MARK: - Pictures

    /// Colour picture of planes for display (NaN pixels are black). Optional `maxSide` shrinks
    /// large faces by whole-pixel steps.
    static func uiImage(luma: FloatImage, cb: FloatImage?, cr: FloatImage?, maxSide: Int = 4096) -> UIImage? {
        let step = max(1, Int((Double(max(luma.width, luma.height)) / Double(maxSide)).rounded(.up)))
        let w = max(1, luma.width / step), h = max(1, luma.height / step)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let colour = cb != nil && cr != nil && cb?.width == luma.width && cr?.height == luma.height
        for j in 0..<h {
            for i in 0..<w {
                let x = i * step, y = j * step
                let Y = luma[x, y]
                var r: Float = 0, g: Float = 0, b: Float = 0
                if Y.isFinite {
                    if colour, let cb, let cr {
                        let u = cb[x, y].isFinite ? cb[x, y] : 0, v = cr[x, y].isFinite ? cr[x, y] : 0
                        r = Y + v / 0.713
                        b = Y + u / 0.564
                        g = (Y - 0.299 * r - 0.114 * b) / 0.587
                    } else {
                        r = Y; g = Y; b = Y
                    }
                }
                let o = 4 * (j * w + i)
                rgba[o] = UInt8(max(0, min(255, r * 255)))
                rgba[o + 1] = UInt8(max(0, min(255, g * 255)))
                rgba[o + 2] = UInt8(max(0, min(255, b * 255)))
            }
        }
        let space = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
