import Foundation

public enum MemoryPressureLevel: Sendable {
    case normal, warning, critical

    /// Stop speculative reads at warning. At critical pressure even visible
    /// decoding is serialized within each active pipeline.
    public var allowsPrefetch: Bool { self == .normal }

    public func concurrentJobs(_ regular: Int) -> Int {
        switch self {
        case .normal: return max(1, regular)
        case .warning: return min(2, max(1, regular))
        case .critical: return 1
        }
    }
}

/// One system observer for all the window's pipelines. Trim immediately, but
/// require a stable recovery before scanning ahead again. No polling or writes
/// to the user's saved cache selection.
public final class MemoryPressureMonitor {
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                 queue: .main)
    private let recoveryDelay: TimeInterval
    private var recovery: DispatchWorkItem?
    private let changed: (MemoryPressureLevel) -> Void
    private(set) var level: MemoryPressureLevel = .normal

    public init(recoveryDelay: TimeInterval = 5, changed: @escaping (MemoryPressureLevel) -> Void) {
        self.recoveryDelay = recoveryDelay
        self.changed = changed
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = self.source.data
            if flags.contains(.critical) { self.receive(.critical) }
            else if flags.contains(.warning) { self.receive(.warning) }
            else if flags.contains(.normal) { self.receive(.normal) }
        }
        source.resume()
    }

    deinit {
        source.cancel()
        recovery?.cancel()
    }

    func receive(_ next: MemoryPressureLevel) {
        precondition(Thread.isMainThread)
        recovery?.cancel()
        recovery = nil
        guard level != next else { return }
        if next == .normal || (next == .warning && level == .critical) {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.recovery = nil
                self.level = next
                self.changed(next)
            }
            recovery = work
            DispatchQueue.main.asyncAfter(deadline: .now() + recoveryDelay, execute: work)
        } else {
            level = next
            changed(next)
        }
    }
}
