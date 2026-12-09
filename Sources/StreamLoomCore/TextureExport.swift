import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

public struct HighlightStatistics: Codable, Sendable {
    public var maxComponent: Float
    public var meanLuminance: Float
    public var fractionAboveSDR: Float
    public var fractionNegative: Float
}

public enum TextureExport {
    public static func readHalfFloatPixels(_ texture: MTLTexture, context: MetalContext) throws -> [Float16] {
        let shared = try context.makeSharedTexture(width: texture.width, height: texture.height, format: .rgba16Float)
        guard let commandBuffer = context.queue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw StreamLoomError.unsupported("blit encoder")
        }
        blit.copy(from: texture, to: shared)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        var pixels = [Float16](repeating: 0, count: texture.width * texture.height * 4)
        pixels.withUnsafeMutableBytes { bytes in
            shared.getBytes(bytes.baseAddress!, bytesPerRow: texture.width * 8, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return pixels
    }

    public static func highlightStatistics(_ texture: MTLTexture, context: MetalContext) throws -> HighlightStatistics {
        let pixels = try readHalfFloatPixels(texture, context: context)
        let weights = ColorMatrices.p3Luminance
        var maxComponent: Float = 0
        var luminanceSum: Double = 0
        var above = 0
        var negative = 0
        let count = texture.width * texture.height
        for i in 0..<count {
            let r = Float(pixels[i * 4])
            let g = Float(pixels[i * 4 + 1])
            let b = Float(pixels[i * 4 + 2])
            let peak = max(r, max(g, b))
            maxComponent = max(maxComponent, peak)
            if peak > 1.0001 { above += 1 }
            if min(r, min(g, b)) < -0.0001 { negative += 1 }
            luminanceSum += Double(r * weights.x + g * weights.y + b * weights.z)
        }
        return HighlightStatistics(maxComponent: maxComponent, meanLuminance: Float(luminanceSum / Double(count)), fractionAboveSDR: Float(above) / Float(count), fractionNegative: Float(negative) / Float(count))
    }

    public static func makeDisplayImage(_ texture: MTLTexture, context: MetalContext) throws -> CGImage {
        let encoded = try context.makeSharedTexture(width: texture.width, height: texture.height, format: .rgba8Unorm)
        guard let commandBuffer = context.queue.makeCommandBuffer(), let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw StreamLoomError.unsupported("encoder")
        }
        encoder.setTexture(texture, index: 0)
        encoder.setTexture(encoded, index: 1)
        context.dispatch(encoder, pipeline: try context.pipeline("encode_display"), width: texture.width, height: texture.height)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let bytesPerRow = texture.width * 4
        var data = Data(count: bytesPerRow * texture.height)
        data.withUnsafeMutableBytes { bytes in
            encoded.getBytes(bytes.baseAddress!, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.displayP3),
              let image = CGImage(width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw StreamLoomError.textureCreation("CGImage")
        }
        return image
    }

    public static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StreamLoomError.textureCreation("PNG destination \(url.path)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw StreamLoomError.textureCreation("PNG finalize \(url.path)") }
    }
}
