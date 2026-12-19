import Foundation
import Measurement
import Siliconed

struct HeadlessFailure: Error, CustomStringConvertible {
    let code: String
    let description: String
    init(_ code: String, _ message: String) { self.code = code; self.description = message }
}

/// Deliberately narrow first milestone: only Z-Image Turbo, explicit pixel sizes, one native batch at a time.
/// Parse with the same tokenizer as the GUI. Reject options we do not implement rather than silently ignoring them.
struct HeadlessOrder {
    let order: AddOrder
    let width: Int
    let height: Int
    let steps: Int
    let seeds: [UInt64]

    static func parse(_ args: [String]) throws -> HeadlessOrder {
        let allowed: Set<String> = ["--model", "--steps", "--batch", "--image", "--strength", "--out"]
        guard case .success = Flags.scan(args, valued: allowed, switches: ["--wait", "--no-preview"]) else {
            throw HeadlessFailure("usage", "Unsupported or incomplete flag in headless v0.1.")
        }
        let d = try AddOrder.parse(args, model: "z-image").get()
        guard d.model == "z-image" else { throw HeadlessFailure("unsupported_model", "This milestone supports z-image only.") }
        guard let prompt = d.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= 16384, !prompt.contains("{"), !prompt.contains("}") else {
            throw HeadlessFailure("usage", "Enter one nonempty prompt, without series syntax (braces).")
        }
        guard d.area == nil else { throw HeadlessFailure("format", "Use explicit WxH dimensions.") }
        let size = d.format ?? (width: 1024, height: 1024)
        guard (512...1024).contains(size.width), (512...1024).contains(size.height),
              size.width % 16 == 0, size.height % 16 == 0 else {
            throw HeadlessFailure("format", "Initial server supports sides 512–1024, divisible by 16.")
        }
        let steps = d.steps ?? 8
        guard (4...12).contains(steps) else { throw HeadlessFailure("usage", "Initial server supports 4–12 steps.") }
        if let strength = d.strength, d.image == nil || Strength.startStep(steps: steps, strength: strength) >= steps {
            throw HeadlessFailure("usage", "--strength requires --image and at least one denoising evaluation.")
        }
        guard d.folder == nil || d.wait else { throw HeadlessFailure("usage", "--out on add requires --wait; otherwise use wait tN --out DIR.") }
        let seed = d.seed ?? Request.drawnSeed()
        guard seed <= UInt64.max - UInt64(d.batch - 1) else {
            throw HeadlessFailure("usage", "Batch seed would overflow.")
        }
        return HeadlessOrder(order: d, width: size.width, height: size.height, steps: steps,
                             seeds: (0..<d.batch).map { seed + UInt64($0) })
    }
}
