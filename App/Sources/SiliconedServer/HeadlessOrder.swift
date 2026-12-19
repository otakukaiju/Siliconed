import Foundation
import Measurement
import Siliconed

struct HeadlessFailure: Error, CustomStringConvertible {
    let code: String
    let description: String
    init(_ code: String, _ message: String) { self.code = code; self.description = message }
}

/// Deliberately narrow first milestone: Z-Image and Qwen-Image-2.1 Turbo, explicit pixel sizes, one native batch at a time.
/// Parse with the same tokenizer as the GUI. Reject options we do not implement rather than silently ignoring them.
struct HeadlessOrder {
    let order: AddOrder
    let width: Int
    let height: Int
    let steps: Int
    let seeds: [UInt64]

    static func parse(_ args: [String]) throws -> HeadlessOrder {
        let allowed: Set<String> = ["--model", "--steps", "--batch", "--image", "--strength", "--ref", "--out"]
        guard case .success = Flags.scan(args, valued: allowed, switches: ["--wait", "--no-preview"]) else {
            throw HeadlessFailure("usage", "Unsupported or incomplete flag in headless v0.2.")
        }
        let d = try AddOrder.parse(args, model: "z-image").get()
        guard ["z-image", "qwen-image-2.1"].contains(d.model), let card = ModelCard.withID(d.model) else {
            throw HeadlessFailure("unsupported_model", "Supported built-in models: z-image, qwen-image-2.1.")
        }
        if d.model == "qwen-image-2.1" {
            guard d.image == nil, d.strength == nil else {
                throw HeadlessFailure("usage", "Qwen uses --ref for instruction editing, not --image or --strength.")
            }
            guard d.references.count <= QwenImage21References.maximum else {
                throw HeadlessFailure("usage", "Qwen supports at most three --ref images.")
            }
        } else if !d.references.isEmpty {
            throw HeadlessFailure("usage", "Z-Image uses --image with optional --strength; it does not read --ref.")
        }
        guard let prompt = d.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= 16384, !prompt.contains("{"), !prompt.contains("}") else {
            throw HeadlessFailure("usage", "Enter one nonempty prompt, without series syntax (braces).")
        }
        guard d.area == nil else { throw HeadlessFailure("format", "Use explicit WxH dimensions.") }
        let size = d.format ?? (width: 1024, height: 1024)
        let multiple = Format.multiple(for: card.family)
        guard (512...1024).contains(size.width), (512...1024).contains(size.height),
              size.width % multiple == 0, size.height % multiple == 0 else {
            throw HeadlessFailure("format", "Headless sides must be 512–1024, divisible by \(multiple) for \(d.model).")
        }
        let steps = d.steps ?? card.defaultSteps
        if d.model == "qwen-image-2.1" {
            guard steps == card.defaultSteps else {
                throw HeadlessFailure("usage", "Qwen Turbo requires \(card.defaultSteps) steps, its published schedule.")
            }
        } else {
            guard (4...12).contains(steps) else { throw HeadlessFailure("usage", "Z-Image supports 4–12 steps.") }
        }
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
