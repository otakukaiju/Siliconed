import XCTest
@testable import Siliconed

final class NativeInpaintMaskTests: XCTestCase {
    func testLatentProjectionAndComposite() throws {
        let plane: [Float] = [-1, 1, -1, 1]
        let image = ImageRGB(pixels: plane + plane + plane, height: 2, width: 2)
        let mask = try NativeInpaintMask(image, width: 2, height: 2)
        XCTAssertEqual(try mask.latentWeights(width: 1, height: 1), [0.5])
        var latent: [Float] = [10, 20, 30, 40]
        try NativeInpaintMask.restore(&latent, origin: [2, 2, 2, 2], noise: [6, 6, 6, 6],
                                      weights: [0, 1], sigma: 0.25)
        XCTAssertEqual(latent, [3, 20, 3, 40])
        var output = [Float](repeating: 0.75, count: 12)
        try mask.composite(&output, original: [Float](repeating: -0.25, count: 12))
        XCTAssertEqual(output, [-0.25, 0.75, -0.25, 0.75, -0.25, 0.75, -0.25, 0.75, -0.25, 0.75, -0.25, 0.75])
    }

    func testWhiteLeavesLatentsUnchangedAndBlackRestoresAtZero() throws {
        var latent: [Float] = [7, 8]
        try NativeInpaintMask.restore(&latent, origin: [1, 2], noise: [3, 4], weights: [1, 1], sigma: 0)
        XCTAssertEqual(latent, [7, 8])
        try NativeInpaintMask.restore(&latent, origin: [1, 2], noise: [3, 4], weights: [0, 0], sigma: 0)
        XCTAssertEqual(latent, [1, 2])
    }

    func testRejectsWrongSizeAndColour() throws {
        let image = ImageRGB(pixels: [-1, 1, -1], height: 1, width: 1)
        XCTAssertThrowsError(try NativeInpaintMask(image, width: 1, height: 1))
        XCTAssertThrowsError(try NativeInpaintMask(image, width: 2, height: 1))
    }

    func testCLIFlag() throws {
        let order = try AddOrder.parse(["--model", "z-image", "--image", "source.png", "--mask", "mask.png", "dragon", "512", "42"]).get()
        XCTAssertEqual(order.mask, "mask.png")
        XCTAssertEqual(order.seed, 42)
    }
}
