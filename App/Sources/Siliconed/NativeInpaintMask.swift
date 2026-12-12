import Foundation

/// CPU-side mask math for Z-Image's flow-matching Euler loop. The DiT and its weights remain unchanged.
/// v0.1 requires an opaque source and a same-sized opaque grayscale mask in the render's sRGB pixel space.
package struct NativeInpaintMask: Sendable {
    package let width: Int, height: Int
    package let weights: [Float]

    private static func fail(_ detail: String) -> EngineError {
        .internalFailure(component: "inpaint", detail: detail)
    }

    private static func opaque(_ image: ImageRGB) -> Bool {
        guard let rgba = image.rgba else { return true }
        return rgba.count == image.width * image.height * 4 &&
            stride(from: 3, to: rgba.count, by: 4).allSatisfy { rgba[$0] == 255 }
    }

    package init(_ image: ImageRGB, original: ImageRGB? = nil, width: Int, height: Int) throws {
        guard (1...2048).contains(width), (1...2048).contains(height),
              image.width == width, image.height == height, Self.opaque(image) else {
            throw Self.fail("mask must be opaque and match the output size (max 2048 per side)")
        }
        let n = width * height
        guard image.pixels.count == 3 * n else { throw Self.fail("invalid mask pixel count") }
        if let original {
            guard original.width == width, original.height == height, original.pixels.count == 3 * n,
                  Self.opaque(original) else { throw Self.fail("source must be opaque and exactly match the output size") }
        }
        var values = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let r = image.pixels[i], g = image.pixels[n + i], b = image.pixels[2 * n + i]
            guard r.isFinite, g.isFinite, b.isFinite, abs(r - g) <= 0.008, abs(r - b) <= 0.008 else {
                throw Self.fail("mask must contain grayscale pixels, not colour")
            }
            values[i] = min(1, max(0, (r + 1) / 2))
        }
        (self.width, self.height, self.weights) = (width, height, values)
    }

    /// Area-average pixel weights into the exact latent grid. Channel layout is planar.
    package func latentWeights(width w: Int, height h: Int) throws -> [Float] {
        guard w > 0, h > 0, width % w == 0, height % h == 0 else {
            throw Self.fail("mask does not align to the latent grid")
        }
        let sx = width / w, sy = height / h
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for j in 0..<sy {
                    for i in 0..<sx { sum += weights[(y * sy + j) * width + x * sx + i] }
                }
                out[y * w + x] = sum / Float(sx * sy)
            }
        }
        return out
    }

    /// Project the protected region onto the original image's same-noise flow trajectory after a solver step.
    package static func restore(_ latent: inout [Float], origin: [Float], noise: [Float],
                                weights: [Float], sigma: Float) throws {
        let n = weights.count
        guard n > 0, latent.count == origin.count, latent.count == noise.count, latent.count % n == 0,
              sigma.isFinite else { throw fail("invalid latent mask shape or sigma") }
        for i in latent.indices {
            let m = weights[i % n]
            if m == 1 { continue }
            let preserved = (1 - sigma) * origin[i] + sigma * noise[i]
            latent[i] = m == 0 ? preserved : m * latent[i] + (1 - m) * preserved
        }
    }

    /// Restore original normalized sRGB values where the mask is black, even if VAE decoding changed them.
    package func composite(_ pixels: inout [Float], original: [Float]) throws {
        let n = weights.count
        guard pixels.count == 3 * n, original.count == pixels.count else {
            throw Self.fail("decoded image does not match mask")
        }
        for i in pixels.indices {
            let m = weights[i % n]
            if m == 1 { continue }
            pixels[i] = m == 0 ? original[i] : m * pixels[i] + (1 - m) * original[i]
        }
    }
}
