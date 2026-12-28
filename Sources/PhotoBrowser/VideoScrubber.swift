import AppKit
import AVFoundation

/// One drag of a video timeline. The thumb always belongs to the user's
/// latest target. The decoder gets at most one seek at a time, never
/// a queue of all the positions the thumb passed (Apple QA1820).
@MainActor
final class VideoScrubber {
    enum Availability { case ready, preparing, outsideRange }
    typealias Seek = (CMTime, @escaping (Bool) -> Void) -> Void

    let origin: Double
    var resumeRate: Float
    private(set) var target: Double
    private(set) var ending = false
    private(set) var isWaiting = false
    var onWait: ((Bool) -> Void)?
    var onFinish: ((Bool) -> Void)?

    private let interval: TimeInterval
    private let availability: (CMTime) -> Availability
    private let seek: Seek
    private let previewSeek: Seek?
    private let interrupt: () -> Void
    private var lastFrame: (time: CMTime, exact: Bool)?
    private var request: (id: UUID, time: CMTime, exact: Bool)?
    private var settleAt: CFTimeInterval = 0
    private var retryAt: CFTimeInterval?
    private var retried = false
    private var submitted: CFTimeInterval = -.infinity
    private var pendingSince: CFTimeInterval?
    private var timer: Timer?
    private var stopped = false
    private var waitForLift = false

    init(origin: Double, rate: Float, network: Bool, availability: @escaping (CMTime) -> Availability,
         seek: @escaping Seek, previewSeek: Seek? = nil, interrupt: @escaping () -> Void) {
        self.origin = origin
        target = origin
        resumeRate = rate
        interval = network ? 1.0 / 15 : 1.0 / 30
        self.availability = availability
        self.seek = seek
        self.previewSeek = previewSeek
        self.interrupt = interrupt
    }

    /// Mounted SMB files often report the entire duration as loaded.
    /// Check seekability and actual completion instead of inferring either
    /// download progress or responsiveness from loadedTimeRanges.
    static func availability(of item: AVPlayerItem, at time: CMTime) -> Availability {
        guard item.status == .readyToPlay else { return .preparing }
        return item.seekableTimeRanges.contains {
            let range = $0.timeRangeValue
            return range.containsTime(time) || time == range.end
        } ? .ready : .outsideRange
    }

    func move(to seconds: Double) {
        guard !ending, !stopped, seconds.isFinite, target != seconds else { return }
        target = seconds
        settleAt = CACurrentMediaTime() + 0.16
        if request == nil && !waitForLift { advance() }
    }

    func finish(at seconds: Double, cancelling: Bool = false) {
        guard !ending, !stopped else { return }
        ending = true
        target = cancelling || !seconds.isFinite ? origin : seconds
        if cancelling { interruptRequest() }
        pendingSince = CACurrentMediaTime()
        advance()
    }

    /// A file change is different from cancelling a drag: never seek back
    /// into a player that has already been detached.
    func invalidate() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate()
        timer = nil
        interruptRequest()
        setWaiting(false)
    }

    private func interruptRequest() {
        guard request != nil else { return }
        request = nil
        interrupt()
    }

    private func setWaiting(_ value: Bool) {
        guard isWaiting != value else { return }
        isWaiting = value
        onWait?(value)
    }

    private func finishRequest(_ success: Bool) {
        invalidate()
        onFinish?(success)
    }

    private func backOff() {
        setWaiting(true)
        guard !retried else { waitForLift = true; return }
        retried = true
        let next = CACurrentMediaTime() + 0.45
        retryAt = next
        wake(at: next)
    }

    private func advance() {
        guard !stopped else { return }
        let time = CMTime(seconds: target, preferredTimescale: 600)
        let now = CACurrentMediaTime()
        // A held thumb and a released thumb both deserve the exact target,
        // even when the most recent tolerant seek asked for the same time.
        let exact = ending || previewSeek == nil || now >= settleAt
        if request == nil, let lastFrame, lastFrame.time == time, lastFrame.exact || !exact {
            pendingSince = nil
            setWaiting(false)
            timer?.invalidate()
            timer = nil
            if !lastFrame.exact { wake(at: settleAt) }
            if ending { finishRequest(true) }
            return
        }

        let since = pendingSince ?? now
        pendingSince = since
        if now - since >= 0.25 { setWaiting(true) }
        if let request {
            // After lift a stalled intermediate frame must not block the
            // final target. A seek *already* going to it gets to finish.
            let superseded = ending && (!request.exact || request.time != time)
            let limit: TimeInterval = superseded ? 0.25 : (ending ? 8 : 2)
            guard now - submitted < limit else {
                interruptRequest()
                if superseded { advance() }
                else if ending { finishRequest(false) }
                else { backOff() }
                return
            }
            wake(at: isWaiting ? submitted + limit : min(since + 0.25, submitted + limit))
            return
        }
        if !ending {
            guard !waitForLift else { return }
            if let retryAt, now < retryAt { wake(at: retryAt); return }
            retryAt = nil
            if now < submitted + interval {
                wake(at: submitted + interval)
                return
            }
        }
        let access = availability(time)
        if access == .preparing || (access == .outsideRange && !ending) {
            // No speculative read outside the file's seekable ranges. Keep
            // the time preview responsive and recheck availability in place.
            if ending && now - since > 8 {
                finishRequest(false)
            } else {
                wake(at: now + (isWaiting ? 0.25 : 0.08))
            }
            return
        }

        let id = UUID()
        request = (id, time, exact)
        lastFrame = nil
        submitted = now
        wake(at: isWaiting ? submitted + (ending ? 8 : 2) : since + 0.25)
        let send = exact ? seek : (previewSeek ?? seek)
        send(time) { [weak self] finished in
            guard let self, self.request?.id == id, !self.stopped else { return }
            self.request = nil
            if finished {
                self.lastFrame = (time, exact)
                self.pendingSince = nil
                self.setWaiting(false)
            } else if self.ending && exact && time == CMTime(seconds: self.target, preferredTimescale: 600) {
                self.finishRequest(false)
                return
            } else if !self.ending {
                self.backOff()
                return
            }
            self.advance()
        }
    }

    private func wake(at deadline: CFTimeInterval) {
        let wait = max(0.001, deadline - CACurrentMediaTime())
        if let timer, timer.isValid, timer.fireDate.timeIntervalSinceNow <= wait { return }
        timer?.invalidate()
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timer = nil
                self?.advance()
            }
        }
        self.timer = timer
        // The native NSSlider also tracks in AppKit's event-tracking mode.
        RunLoop.main.add(timer, forMode: .common)
    }
}
