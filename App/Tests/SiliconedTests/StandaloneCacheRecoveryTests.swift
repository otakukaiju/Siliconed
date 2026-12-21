import Foundation
import XCTest
@testable import Siliconed
import Measurement

final class StandaloneCacheRecoveryTests: XCTestCase {
    func testOnlyTheObservedFailureCanRetryOnceBeforeAnyImage() {
        let error = EngineError.internalFailure(component: "_GenericObjCError", detail: "nilError")
        XCTAssertTrue(EngineWorker.shouldRecoverStandaloneCache(after: error, attempts: 0, producedImage: false, cancelled: false))
        XCTAssertFalse(EngineWorker.shouldRecoverStandaloneCache(after: error, attempts: 1, producedImage: false, cancelled: false))
        XCTAssertFalse(EngineWorker.shouldRecoverStandaloneCache(after: error, attempts: 0, producedImage: true, cancelled: false))
        XCTAssertFalse(EngineWorker.shouldRecoverStandaloneCache(after: error, attempts: 0, producedImage: false, cancelled: true))
        for other in [EngineError.cancelled, .insufficientMemory(needed: 4, budget: 2),
                      .engineStopped(budget: nil, detail: "nilError"),
                      .internalFailure(component: "worker", detail: "nilError"),
                      .internalFailure(component: "_GenericObjCError", detail: "differentError")] {
            XCTAssertFalse(EngineWorker.shouldRecoverStandaloneCache(after: other, attempts: 0, producedImage: false, cancelled: false))
        }
    }

    func testMarkerInvalidationIsScopedAndIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let standalone = root.appendingPathComponent("Siliconed-server")
        let gui = root.appendingPathComponent("Siliconed")
        let fm = FileManager.default
        try fm.createDirectory(at: standalone, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: gui, withIntermediateDirectories: true)
        let marker = standalone.appendingPathComponent("compiled-for")
        let other = gui.appendingPathComponent("compiled-for")
        let asset = standalone.appendingPathComponent("functions.aimodel")
        for url in [marker, other, asset] { try Data("marker".utf8).write(to: url) }

        try StandaloneCache.invalidate(in: standalone)
        try StandaloneCache.invalidate(in: standalone)
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertTrue(fm.fileExists(atPath: asset.path))

        // Refuse a directory symlink rather than accidentally invalidating Option A.
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: gui)
        XCTAssertThrowsError(try StandaloneCache.invalidate(in: link))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
    }
}
