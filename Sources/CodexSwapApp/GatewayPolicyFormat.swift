import Foundation
import SwapKit

/// Result of validating one free-form settings entry before it reaches the draft.
enum GatewayInputValidation<Value: Equatable>: Equatable {
    case valid(Value)
    case invalid(String)

    var value: Value? {
        if case let .valid(value) = self { return value }
        return nil
    }

    var message: String? {
        if case let .invalid(message) = self { return message }
        return nil
    }
}

/// One fixed choice in a preset picker that also offers a validated custom value.
struct GatewayPreset: Equatable, Hashable {
    let value: Int
    let title: String
}

/// Shared formatting for the gateway policy editors (seconds, bytes, stepping).
enum GatewayPolicyFormat {
    static let secondsStep = 5

    /// "Disabled" (or the given zero title) for 0, otherwise a compact duration.
    static func secondsLabel(_ seconds: Int, zero: String = "Disabled") -> String {
        seconds == 0 ? zero : duration(seconds)
    }

    static func duration(_ seconds: Int) -> String {
        guard seconds >= 60 else { return "\(seconds)s" }
        let minutes = seconds / 60
        let remainder = seconds % 60
        return remainder == 0 ? "\(minutes) min" : "\(minutes) min \(remainder)s"
    }

    static func bytesLabel(_ bytes: Int) -> String {
        let kilobyte = 1024
        let megabyte = kilobyte * kilobyte
        if bytes >= megabyte, bytes % megabyte == 0 { return "\(bytes / megabyte) MB" }
        if bytes >= kilobyte, bytes % kilobyte == 0 { return "\(bytes / kilobyte) KB" }
        return "\(bytes) B"
    }

    /// Snaps a stepper value down to `step` and clamps it into `range`.
    static func stepped(_ value: Int, step: Int, in range: ClosedRange<Int>) -> Int {
        let snapped = step > 1 ? (value / step) * step : value
        return min(max(range.lowerBound, snapped), range.upperBound)
    }

    /// Parses a whole number typed into a custom-value field.
    static func parseInteger(_ text: String, in range: ClosedRange<Int>, message: String) -> GatewayInputValidation<Int> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), range.contains(value) else { return .invalid(message) }
        return .valid(value)
    }

    static func pollLabel(_ seconds: Int) -> String {
        "Every \(duration(seconds))"
    }

    static let pollStep = 15

    static func steppedPoll(_ value: Int) -> Int {
        stepped(value, step: pollStep, in: GatewayConfiguration.pollRange)
    }
}
