//
//  EatingDetector.swift
//  WatchApp
//
//  Prompts for a carb entry when the wrist is making hand-to-mouth gestures and no meal was logged.
//  It only ever posts a reminder; it never enters carbs or doses insulin.
//

import Foundation
import CoreMotion
import WatchKit
import UserNotifications
import LoopKit
import LoopCore
import os.log


// MARK: - Wrist motion analysis

/// Finds hand-to-mouth gestures in raw accelerometer samples.
///
/// While the arm is fairly still the accelerometer reads gravity, so the component along the forearm
/// gives how far the hand is raised. A bite is the hand rising from table height to the mouth, pausing
/// there briefly, and coming back down, while the wearer isn't walking.
struct BiteGestureDetector {
    /// +1 when the watch's x axis points from the elbow toward the hand, -1 when it points to the elbow.
    let handSign: Double

    /// Samples are averaged over this long, which smooths out everything but posture changes.
    static let bucketDuration: TimeInterval = 0.2
    /// The forearm must be raised at least this far above horizontal, in degrees.
    static let raisedAngle = 35.0
    /// The forearm must have come up at least this many degrees within `riseWindow`.
    static let minimumRise = 25.0
    static let riseWindow: TimeInterval = 3
    /// Dropping below this ends the gesture, as does dropping `minimumRise` below its peak.
    static let loweredAngle = 25.0
    /// How long the hand stays up for a bite or a sip. Longer is a phone call, a chin rest, a steering wheel.
    static let dwellRange: ClosedRange<TimeInterval> = 0.6...8
    /// Above this much shake (g, smoothed over ~10 s) the wearer is walking or working with their hands.
    static let maximumActivity = 0.15

    private enum State {
        case idle
        case raised(start: TimeInterval, peak: Double)
        /// Up for too long to be a bite; wait for the arm to come down.
        case held
    }

    private var state = State.idle
    private var history: [(time: TimeInterval, angle: Double)] = []
    private var activity = 0.0
    private var lastBucketTime: TimeInterval?

    private var bucketStart: TimeInterval?
    private var count = 0.0
    private var sumX = 0.0, sumY = 0.0, sumZ = 0.0
    private var sumMagnitude = 0.0, sumMagnitudeSquared = 0.0

    init(handSign: Double) {
        self.handSign = handSign
    }

    /// Feeds one sample (acceleration in g). Returns the time a bite began when this sample completes one.
    mutating func add(time: TimeInterval, x: Double, y: Double, z: Double) -> TimeInterval? {
        var bite: TimeInterval?
        if let start = bucketStart, time - start >= Self.bucketDuration || time < start {
            bite = finishBucket(at: start)
        }
        if bucketStart == nil {
            bucketStart = time
        }
        let magnitude = (x * x + y * y + z * z).squareRoot()
        count += 1
        sumX += x; sumY += y; sumZ += z
        sumMagnitude += magnitude
        sumMagnitudeSquared += magnitude * magnitude
        return bite
    }

    private mutating func finishBucket(at time: TimeInterval) -> TimeInterval? {
        defer {
            bucketStart = nil
            count = 0
            sumX = 0; sumY = 0; sumZ = 0
            sumMagnitude = 0; sumMagnitudeSquared = 0
        }
        guard count >= 3 else { return nil }

        let meanX = sumX / count, meanY = sumY / count, meanZ = sumZ / count
        let length = (meanX * meanX + meanY * meanY + meanZ * meanZ).squareRoot()
        guard length > 0.3 else { return nil }

        // At rest the reading points down, so a raised hand makes the hand-ward component negative.
        let sine = max(-1, min(1, -handSign * meanX / length))
        let angle = asin(sine) * 180 / .pi

        let meanMagnitude = sumMagnitude / count
        let shake = max(0, sumMagnitudeSquared / count - meanMagnitude * meanMagnitude).squareRoot()

        // A gap in the recording says nothing about what the arm did meanwhile.
        if let last = lastBucketTime, time - last > 1 {
            state = .idle
            history.removeAll()
            activity = shake
        } else {
            activity += (shake - activity) * 0.02    // ~10 s time constant at 5 buckets/s
        }
        lastBucketTime = time

        history.append((time, angle))
        history.removeAll { time - $0.time > Self.riseWindow }

        switch state {
        case .idle:
            let lowest = history.map { $0.angle }.min() ?? angle
            if angle >= Self.raisedAngle, angle - lowest >= Self.minimumRise {
                state = .raised(start: time, peak: angle)
            }
        case .raised(let start, let peak):
            let dwell = time - start
            if angle < Self.loweredAngle || angle <= peak - Self.minimumRise {
                state = .idle
                if Self.dwellRange.contains(dwell), activity <= Self.maximumActivity {
                    return start
                }
            } else if dwell > Self.dwellRange.upperBound {
                state = .held
            } else {
                state = .raised(start: start, peak: max(peak, angle))
            }
        case .held:
            if angle < Self.loweredAngle {
                state = .idle
            }
        }
        return nil
    }
}


// MARK: - Evidence

/// What the wrist, the glucose trace and the clock say right now. Pure, so the rules can be read in one place.
struct EatingEvidence {
    enum Motion: Int {
        case none, moderate, strong
    }

    /// How far back bites count toward a meal.
    static let biteWindow = TimeInterval(minutes: 10)
    /// The newest bite must be this recent, or the meal is already over and a prompt is too late to help.
    static let biteRecency = TimeInterval(minutes: 6)
    /// Glucose climbing at least this fast (mg/dL per minute) backs up a moderate motion signal.
    static let risingRate = 1.0

    var motion: Motion
    var biteCount: Int
    var isGlucoseRising: Bool
    var isUsualMealTime: Bool

    /// Strong motion stands on its own, which is what gets a prompt out before glucose moves.
    /// Moderate motion needs a second witness.
    var suggestsMeal: Bool {
        switch motion {
        case .strong: return true
        case .moderate: return isGlucoseRising || isUsualMealTime
        case .none: return false
        }
    }

    static func classifyMotion(bites: [Date], through end: Date) -> (Motion, Int) {
        let recent = bites.filter { $0 > end.addingTimeInterval(-biteWindow) && $0 <= end }
        guard let newest = recent.max(), end.timeIntervalSince(newest) <= biteRecency else {
            return (.none, recent.count)
        }
        // Bites spread over several minutes are a meal; a burst within one minute is something else.
        let minutes = Set(recent.map { Int($0.timeIntervalSinceReferenceDate / 60) }).count
        if recent.count >= 12, minutes >= 5 {
            return (.strong, recent.count)
        }
        if recent.count >= 6, minutes >= 3 {
            return (.moderate, recent.count)
        }
        return (.none, recent.count)
    }

    /// Whether glucose (mg/dL) has been climbing over the last 10–20 minutes.
    static func glucoseIsRising(_ glucose: [(date: Date, value: Double)], at now: Date) -> Bool {
        guard let newest = glucose.max(by: { $0.date < $1.date }), now.timeIntervalSince(newest.date) <= .minutes(12) else {
            return false
        }
        let earlier = glucose.filter {
            let age = newest.date.timeIntervalSince($0.date)
            return age >= .minutes(9) && age <= .minutes(21)
        }
        guard let reference = earlier.max(by: { $0.date < $1.date }) else {
            return false
        }
        let minutes = newest.date.timeIntervalSince(reference.date) / 60
        let change = newest.value - reference.value
        return change >= 10 && change / minutes >= risingRate
    }

    /// Whether carbs are usually logged around this time of day, from 48 half-hour counts.
    static func mealTimeIsUsual(_ date: Date, histogram: [Int], calendar: Calendar = .current) -> Bool {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let minuteOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        let total = histogram.reduce(0, +)
        guard histogram.count == 48, total >= 20 else {
            // Not enough history yet: breakfast, lunch and dinner hours.
            return (390..<570).contains(minuteOfDay) || (690..<840).contains(minuteOfDay) || (1050..<1260).contains(minuteOfDay)
        }
        let bin = minuteOfDay / 30
        let nearby = histogram[(bin + 47) % 48] + histogram[bin] + histogram[(bin + 1) % 48]
        // Three of 48 half-hours hold 6% of entries by chance; a mealtime holds well over twice that.
        return Double(nearby) / Double(total) >= 0.15
    }
}


// MARK: - Detector

@MainActor
final class EatingDetector {
    static let shared = EatingDetector()

    /// No prompt this soon after carbs were logged, or after the last prompt.
    static let quietPeriod = TimeInterval(minutes: 60)
    /// The phone's context must be this fresh to trust that no carbs were logged there.
    static let contextFreshness = TimeInterval(minutes: 12)
    /// At most this much motion is analyzed in one pass, so a wake in the background stays short.
    static let maximumCatchUp = TimeInterval(minutes: 20)
    static let recordingDuration = TimeInterval(hours: 12)

    private enum Key {
        static let disabled = "EatingDetector.disabled"
        static let bites = "EatingDetector.bites"
        static let processedThrough = "EatingDetector.processedThrough"
        static let glucose = "EatingDetector.glucose"
        static let histogram = "EatingDetector.mealHistogram"
        static let lastCarbDate = "EatingDetector.lastCarbDate"
        static let lastPrompt = "EatingDetector.lastPrompt"
        static let recordingUntil = "EatingDetector.recordingUntil"
    }

    private let log = OSLog(category: "EatingDetector")
    private let defaults = UserDefaults.standard
    private let recorder = CMSensorRecorder()
    private var isAnalyzing = false
    private var lastContextRequest = Date.distantPast

    private var isEnabled: Bool {
        !defaults.bool(forKey: Key.disabled) && CMSensorRecorder.isAccelerometerRecordingAvailable()
    }

    // MARK: Entry points

    /// Call when the app comes to the foreground. The first call is what asks for Motion access.
    func applicationDidBecomeActive(loopManager: LoopDataManager) {
        guard isEnabled else { return }
        if CMSensorRecorder.authorizationStatus() == .notDetermined {
            startRecording()
        }
        update(loopManager: loopManager)
    }

    /// Call whenever the watch has a new reading or context, and on background refreshes.
    func update(loopManager: LoopDataManager) {
        guard isEnabled, CMSensorRecorder.authorizationStatus() == .authorized else { return }

        let now = Date()
        noteGlucose(from: loopManager.glucoseDisplayContext)
        noteCarbs(from: loopManager.activeContext)
        keepRecording(at: now)

        guard !isAnalyzing else { return }
        isAnalyzing = true

        let processedThrough = defaults.object(forKey: Key.processedThrough) as? Date
        let start = max(processedThrough ?? .distantPast, now.addingTimeInterval(-Self.maximumCatchUp))
        let handSign = Self.handSign()
        let recorder = self.recorder

        Task.detached(priority: .utility) {
            let result = EatingDetector.analyze(recorder: recorder, after: start, until: now, handSign: handSign)
            await self.finishAnalysis(result, loopManager: loopManager)
        }
    }

    // MARK: Motion

    private struct Analysis: Sendable {
        var bites: [Date] = []
        var lastSample: Date?
        var sampleCount = 0
    }

    /// +1 when the watch's x axis points toward the hand: left wrist with the crown on the right, or the mirror of that.
    private static func handSign() -> Double {
        let device = WKInterfaceDevice.current()
        return (device.wristLocation == .left) == (device.crownOrientation == .right) ? 1 : -1
    }

    private func startRecording() {
        recorder.recordAccelerometer(forDuration: Self.recordingDuration)
        defaults.set(Date().addingTimeInterval(Self.recordingDuration), forKey: Key.recordingUntil)
    }

    /// Recording runs for a fixed time, so extend it well before it lapses.
    private func keepRecording(at now: Date) {
        let until = defaults.object(forKey: Key.recordingUntil) as? Date ?? .distantPast
        if until.timeIntervalSince(now) < Self.recordingDuration / 2 {
            startRecording()
        }
    }

    private nonisolated static func analyze(recorder: CMSensorRecorder, after start: Date, until end: Date, handSign: Double) -> Analysis {
        var analysis = Analysis()
        // Re-read a few seconds before `start` so a gesture under way at the boundary has its beginning.
        let overlap: TimeInterval = 5
        guard end > start, let list = recorder.accelerometerData(from: start.addingTimeInterval(-overlap), to: end) else {
            return analysis
        }

        var detector = BiteGestureDetector(handSign: handSign)
        var iterator = NSFastEnumerationIterator(list)
        while let sample = iterator.next() as? CMRecordedAccelerometerData {
            let date = sample.startDate
            let acceleration = sample.acceleration
            if let bite = detector.add(time: date.timeIntervalSinceReferenceDate, x: acceleration.x, y: acceleration.y, z: acceleration.z) {
                let biteDate = Date(timeIntervalSinceReferenceDate: bite)
                if biteDate > start {
                    analysis.bites.append(biteDate)
                }
            }
            if date > start {
                analysis.sampleCount += 1
                analysis.lastSample = max(analysis.lastSample ?? date, date)
            }
        }
        return analysis
    }

    private func finishAnalysis(_ analysis: Analysis, loopManager: LoopDataManager) {
        isAnalyzing = false

        // The recorder hands samples over a few minutes late; until it does there is nothing new to judge.
        guard let processedThrough = analysis.lastSample else { return }
        defaults.set(processedThrough, forKey: Key.processedThrough)

        var bites = (defaults.array(forKey: Key.bites) as? [Date] ?? []) + analysis.bites
        bites.removeAll { $0 < processedThrough.addingTimeInterval(-TimeInterval.minutes(30)) }
        defaults.set(bites, forKey: Key.bites)

        evaluate(bites: bites, motionThrough: processedThrough, loopManager: loopManager, mayRefreshContext: true)
    }

    // MARK: Glucose and carbs

    private var glucoseHistory: [(date: Date, value: Double)] {
        let flat = defaults.array(forKey: Key.glucose) as? [Double] ?? []
        return stride(from: 0, to: flat.count - 1, by: 2).map {
            (Date(timeIntervalSinceReferenceDate: flat[$0]), flat[$0 + 1])
        }
    }

    private func noteGlucose(from context: WatchContext?) {
        guard let context, let glucose = context.glucose, let date = context.glucoseDate else { return }
        var history = glucoseHistory
        guard !history.contains(where: { abs($0.date.timeIntervalSince(date)) < 60 }) else { return }
        history.append((date, glucose.doubleValue(for: .milligramsPerDeciliter)))
        history.removeAll { $0.date < date.addingTimeInterval(-TimeInterval.minutes(60)) }
        defaults.set(history.flatMap { [$0.date.timeIntervalSinceReferenceDate, $0.value] }, forKey: Key.glucose)
    }

    /// Remembers the newest carb entry, and learns the time of day it was eaten.
    private func noteCarbs(from context: WatchContext?) {
        guard let date = context?.lastCarbEntryDate else { return }
        let known = defaults.object(forKey: Key.lastCarbDate) as? Date
        guard known.map({ date > $0 }) ?? true else { return }
        defaults.set(date, forKey: Key.lastCarbDate)

        var histogram = defaults.array(forKey: Key.histogram) as? [Int] ?? []
        if histogram.count != 48 {
            histogram = Array(repeating: 0, count: 48)
        }
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        histogram[((components.hour ?? 0) * 60 + (components.minute ?? 0)) / 30] += 1
        defaults.set(histogram, forKey: Key.histogram)
    }

    // MARK: Decision

    private func evaluate(bites: [Date], motionThrough: Date, loopManager: LoopDataManager, mayRefreshContext: Bool) {
        let now = Date()
        let (motion, biteCount) = EatingEvidence.classifyMotion(bites: bites, through: motionThrough)
        let evidence = EatingEvidence(
            motion: motion,
            biteCount: biteCount,
            isGlucoseRising: EatingEvidence.glucoseIsRising(glucoseHistory, at: now),
            isUsualMealTime: EatingEvidence.mealTimeIsUsual(now, histogram: defaults.array(forKey: Key.histogram) as? [Int] ?? [])
        )
        log.default("bites=%d motion=%d rising=%d mealtime=%d", biteCount, motion.rawValue, evidence.isGlucoseRising ? 1 : 0, evidence.isUsualMealTime ? 1 : 0)

        // Motion data older than this describes a meal that is already over.
        guard evidence.suggestsMeal, now.timeIntervalSince(motionThrough) <= .minutes(10) else { return }

        let lastPrompt = defaults.object(forKey: Key.lastPrompt) as? Date ?? .distantPast
        guard now.timeIntervalSince(lastPrompt) >= Self.quietPeriod else { return }

        // Carbs entered on the phone reach the watch in its context. Make sure that is current before
        // prompting; if the phone can't be reached, prompt anyway.
        let contextAge = now.timeIntervalSince(loopManager.activeContext?.creationDate ?? .distantPast)
        if mayRefreshContext, contextAge > Self.contextFreshness, now.timeIntervalSince(lastContextRequest) > .minutes(2) {
            lastContextRequest = now
            loopManager.requestContextUpdate { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.noteCarbs(from: loopManager.activeContext)
                    self.evaluate(bites: bites, motionThrough: motionThrough, loopManager: loopManager, mayRefreshContext: false)
                }
            }
            return
        }

        // A carb entry dated ahead (a pre-bolus) counts as logged too.
        if let lastCarbs = defaults.object(forKey: Key.lastCarbDate) as? Date, now.timeIntervalSince(lastCarbs) < Self.quietPeriod {
            return
        }
        guard loopManager.bolusViewModel == nil else { return }

        defaults.set(now, forKey: Key.lastPrompt)
        sendPrompt(for: evidence)
    }

    private func sendPrompt(for evidence: EatingEvidence) {
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Eating?", comment: "Title of the reminder shown when wrist motion looks like a meal")
        if evidence.isGlucoseRising {
            content.body = NSLocalizedString("Your wrist motion looks like a meal and glucose is rising. No carbs are logged — tap to add them.", comment: "Body of the eating reminder when glucose is rising")
        } else {
            content.body = NSLocalizedString("Your wrist motion looks like a meal. No carbs are logged — tap to add them.", comment: "Body of the eating reminder")
        }
        content.sound = .default

        // Sharing the missed-meal identifier makes a tap open carb entry, as it does for that notification.
        let request = UNNotificationRequest(identifier: LoopNotificationCategory.missedMeal.rawValue, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [log] error in
            if let error {
                log.error("Could not post the eating reminder: %{public}@", String(describing: error))
            }
        }
        log.default("Posted eating reminder (bites=%d)", evidence.biteCount)
    }
}
