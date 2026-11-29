import SwiftUI

public extension View {
    /// Success/warning haptic driven by a Bool verdict (exam result,
    /// submit outcome).
    func verdictFeedback(_ passed: Bool) -> some View {
        sensoryFeedback(trigger: passed) { _, newValue in
            newValue ? .success : .warning
        }
    }

    /// Error haptic whenever an equatable failure value changes
    /// (nil -> failure included).
    func failureFeedback<T: Equatable>(on trigger: T) -> some View {
        sensoryFeedback(.error, trigger: trigger)
    }
}
