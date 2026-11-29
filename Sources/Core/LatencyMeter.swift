import Foundation
import os

/// Lock-protected per-second accumulators for the latency HUD.
/// Every timestamp in the pipeline uses CACurrentMediaTime() (host time in seconds), the same clock as
/// CAMetalDrawable.presentedTime, so stage durations can be subtracted directly.
final class LatencyMeter: @unchecked Sendable {
	enum Metric: Int, CaseIterable {
		case decode, gpu, display, clientPipeline, input
	}

	struct Summary: Equatable {
		var averageMs = 0.0
		var maxMs = 0.0
		var samples = 0

		var label: String {
			samples == 0 ? "–" : String(format: "%.1f (%.1f)", averageMs, maxMs)
		}
	}

	private struct Window {
		var sum = 0.0
		var max = 0.0
		var count = 0
	}

	private struct Counters {
		var windows = [Window](repeating: Window(), count: Metric.allCases.count)
		var received = 0
		var presented = 0
		var replaced = 0
		var lost = 0
	}

	private let state = OSAllocatedUnfairLock(initialState: Counters())

	func record(_ metric: Metric, ms: Double) {
		guard ms.isFinite, ms >= 0 else { return }
		state.withLock { c in
			c.windows[metric.rawValue].sum += ms
			c.windows[metric.rawValue].max = max(c.windows[metric.rawValue].max, ms)
			c.windows[metric.rawValue].count += 1
		}
	}

	func countReceived(lost: Int) { state.withLock { $0.received += 1; $0.lost += lost } }
	func countPresented() { state.withLock { $0.presented += 1 } }
	func countReplaced() { state.withLock { $0.replaced += 1 } }

	/// Returns the last window's numbers and starts a new window.
	func drain() -> (summaries: [Metric: Summary], received: Int, presented: Int, replaced: Int, lost: Int) {
		state.withLock { c in
			var out: [Metric: Summary] = [:]
			for metric in Metric.allCases {
				let w = c.windows[metric.rawValue]
				out[metric] = Summary(averageMs: w.count > 0 ? w.sum / Double(w.count) : 0, maxMs: w.max, samples: w.count)
			}
			let result = (out, c.received, c.presented, c.replaced, c.lost)
			c = Counters()
			return result
		}
	}
}
