// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreGraphics
import Foundation

/// Reads a finger's path across the letter keys as a word. It follows the shape matching of SHARK2 (Kristensson
/// and Zhai, 2004) that Hex's swipe decoder is built on (Hex, MIT, see NOTICE): the path and each candidate
/// word's ideal path through its keys are resampled to the same number of points, in key pitches, and the word
/// whose path runs closest to the finger's, starting and ending where the finger did, wins.
///
/// Words come from `words`, which gives the words that start with a two-letter prefix, most common first. The
/// start of the word is one of the keys near where the finger went down and the next letter one of the keys the
/// first stretch of the path passed near, so only a few dozen prefixes are asked for.
struct KeyboardSwipeDecoder {
    private enum Tuning {
        static let samples = 32
        static let startRadius = 1.6
        static let endRadius = 2.25
        static let maxStartKeys = 4
        static let maxEndKeys = 10
        static let maxSecondKeys = 5
        static let nearRadius = 1.95
        static let minLengthRatio = 0.34
        static let maxLengthRatio = 1.95
        static let startSigma = 0.26
        static let endSigma = 0.3
        static let startStraySigma = 0.8
        static let endStraySigma = 0.9
        static let stray = 0.15
        static let locationWeight = 29.0
        static let shapeWeight = 50.0
        static let lengthWeight = 2.0
        static let frequencyWeight = 1.2
        static let minimumLength = 0.6
        static let earlyFraction = 0.4
        static let minimumStep = 0.02
        static let maxResults = 3
    }

    struct Key {
        let letter: Character
        let center: CGPoint
    }

    private let centers: [Character: CGPoint]
    private let pitch: CGSize

    /// `keys` are the letter keys with their centres, and `pitch` is a key's width plus the gap across and its
    /// height plus the gap down, in the same coordinates as the paths given to `decode`. Everything inside is
    /// then counted in pitches.
    init(keys: [Key], pitch: CGSize) {
        var centers: [Character: CGPoint] = [:]
        for key in keys { centers[key.letter] = CGPoint(x: key.center.x / pitch.width, y: key.center.y / pitch.height) }
        self.centers = centers
        self.pitch = pitch
    }

    /// The most likely words for `path`, best first. Empty when the path is too short to be a swipe or no word fits.
    func decode(path rawPath: [CGPoint], words: (String) -> [String]) -> [String] {
        let path = normalised(rawPath)
        guard path.count >= 2, let first = path.first, let last = path.last else { return [] }
        let pathLength = Self.length(of: path)
        guard pathLength >= Tuning.minimumLength else { return [] }
        let gesture = Self.resample(path, count: Tuning.samples)

        let starts = keys(near: first, within: Tuning.startRadius, limit: Tuning.maxStartKeys)
        let ends = Set(keys(near: last, within: Tuning.endRadius, limit: Tuning.maxEndKeys))
        let early = Array(gesture.prefix(Int(Double(Tuning.samples) * Tuning.earlyFraction)))
        var nearEarly: [(letter: Character, distance: Double)] = []
        for (letter, center) in centers {
            var nearest = Double.infinity
            for point in early { nearest = min(nearest, Self.distance(point, center)) }
            if nearest <= Tuning.nearRadius { nearEarly.append((letter, nearest)) }
        }
        nearEarly.sort { $0.distance < $1.distance }
        let seconds: [Character] = nearEarly.prefix(Tuning.maxSecondKeys).map { $0.letter }

        var candidates: [String: Int] = [:]
        for start in starts {
            for second in seconds {
                for (index, word) in words(String([start, second])).enumerated() {
                    let lowered = word.lowercased()
                    guard lowered.count >= 2, let end = lowered.last, ends.contains(end),
                          lowered.allSatisfy({ centers[$0] != nil }) else { continue }
                    candidates[lowered] = min(candidates[lowered] ?? index, index)
                }
            }
        }

        var scored: [(word: String, cost: Double)] = []
        for (word, index) in candidates {
            if let value = cost(of: word, frequencyRank: index, gesture: gesture, path: path, pathLength: pathLength) {
                scored.append((word, value))
            }
        }
        scored.sort { $0.cost == $1.cost ? $0.word < $1.word : $0.cost < $1.cost }
        return scored.prefix(Tuning.maxResults).map { $0.word }
    }

    private func cost(of word: String, frequencyRank: Int, gesture: [CGPoint], path: [CGPoint],
                      pathLength: Double) -> Double? {
        var letters: [Character] = []
        for letter in word where letters.last != letter { letters.append(letter) }
        guard letters.count >= 2 else { return nil }
        let ideal = letters.compactMap { centers[$0] }
        guard ideal.count == letters.count, let idealStart = ideal.first, let idealEnd = ideal.last,
              let gestureStart = path.first, let gestureEnd = path.last else { return nil }
        let idealLength = Self.length(of: ideal)
        guard idealLength > 0 else { return nil }
        let ratio = idealLength / pathLength
        guard (Tuning.minLengthRatio...Tuning.maxLengthRatio).contains(ratio) else { return nil }
        guard ideal.allSatisfy({ Self.distance(to: path, from: $0) <= Tuning.nearRadius }) else { return nil }

        let sampled = Self.resample(ideal, count: Tuning.samples)
        let location = Self.meanSquaredDistance(gesture, sampled)
        let shape = Self.meanSquaredDistance(Self.unitBox(gesture), Self.unitBox(sampled))
        let startCost = Self.endpointCost(Self.squaredDistance(gestureStart, idealStart),
                                          sigma: Tuning.startSigma, stray: Tuning.startStraySigma)
        let endCost = Self.endpointCost(Self.squaredDistance(gestureEnd, idealEnd),
                                        sigma: Tuning.endSigma, stray: Tuning.endStraySigma)
        let frequency = Tuning.frequencyWeight * log(1 + Double(frequencyRank))
        var total: Double = Tuning.locationWeight * location
        total += Tuning.shapeWeight * shape
        total += startCost + endCost
        total += Tuning.lengthWeight * abs(log(ratio))
        total += frequency
        return total
    }

    // MARK: Geometry, in key pitches

    private func normalised(_ points: [CGPoint]) -> [CGPoint] {
        var result: [CGPoint] = []
        for point in points {
            let scaled = CGPoint(x: point.x / pitch.width, y: point.y / pitch.height)
            if let last = result.last, Self.distance(last, scaled) < Tuning.minimumStep { continue }
            result.append(scaled)
        }
        return result
    }

    /// The letters whose keys are within `radius` of `point`, nearest first. Their centres are in pitches too.
    private func keys(near point: CGPoint, within radius: Double, limit: Int) -> [Character] {
        var found: [(letter: Character, distance: Double)] = []
        for (letter, center) in centers {
            let distance = Self.distance(point, center)
            if distance <= radius { found.append((letter, distance)) }
        }
        found.sort { $0.distance < $1.distance }
        return found.prefix(limit).map { $0.letter }
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        squaredDistance(a, b).squareRoot()
    }

    private static func squaredDistance(_ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = Double(a.x - b.x)
        let dy = Double(a.y - b.y)
        return dx * dx + dy * dy
    }

    private static func length(of points: [CGPoint]) -> Double {
        var total = 0.0
        for (a, b) in zip(points, points.dropFirst()) { total += distance(a, b) }
        return total
    }

    /// How far `point` is from the nearest part of the polyline.
    private static func distance(to polyline: [CGPoint], from point: CGPoint) -> Double {
        var best = Double.infinity
        for (a, b) in zip(polyline, polyline.dropFirst()) {
            let abx = Double(b.x - a.x)
            let aby = Double(b.y - a.y)
            let lengthSquared = abx * abx + aby * aby
            var along = 0.0
            if lengthSquared > 0 {
                let dot: Double = Double(point.x - a.x) * abx + Double(point.y - a.y) * aby
                along = max(0, min(1, dot / lengthSquared))
            }
            let nearest = CGPoint(x: Double(a.x) + along * abx, y: Double(a.y) + along * aby)
            best = min(best, distance(point, nearest))
        }
        return best
    }

    /// `count` points spaced evenly along the polyline's length.
    private static func resample(_ points: [CGPoint], count: Int) -> [CGPoint] {
        guard let first = points.first else { return [] }
        let total = length(of: points)
        guard total > 0 else { return Array(repeating: first, count: count) }
        let step = total / Double(count - 1)
        var result = [first]
        var travelled = 0.0
        var target = step
        for (a, b) in zip(points, points.dropFirst()) {
            let segment = distance(a, b)
            while segment > 0, travelled + segment >= target, result.count < count - 1 {
                let t = (target - travelled) / segment
                let x = Double(a.x) + t * Double(b.x - a.x)
                let y = Double(a.y) + t * Double(b.y - a.y)
                result.append(CGPoint(x: x, y: y))
                target += step
            }
            travelled += segment
        }
        while result.count < count { result.append(points[points.count - 1]) }
        return result
    }

    private static func meanSquaredDistance(_ a: [CGPoint], _ b: [CGPoint]) -> Double {
        var total = 0.0
        for (left, right) in zip(a, b) { total += squaredDistance(left, right) }
        return total / Double(max(1, min(a.count, b.count)))
    }

    /// The points moved to the origin and scaled so the longer side of their box is 1, which compares shape alone.
    private static func unitBox(_ points: [CGPoint]) -> [CGPoint] {
        guard let first = points.first else { return [] }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        let side = max(maxX - minX, maxY - minY, 1e-6)
        return points.map { CGPoint(x: ($0.x - minX) / side, y: ($0.y - minY) / side) }
    }

    /// The cost, in nats, of a touch landing `squared` pitches squared from where the word's first or last key is:
    /// a mixture of a tight and a stray spread, as in Hex's decoder.
    private static func endpointCost(_ squared: Double, sigma: Double, stray strayingSigma: Double) -> Double {
        let near: Double = (1 - Tuning.stray) / (sigma * sigma)
        let far: Double = Tuning.stray / (strayingSigma * strayingSigma)
        let tight: Double = near * exp(-squared / (2 * sigma * sigma))
        let loose: Double = far * exp(-squared / (2 * strayingSigma * strayingSigma))
        let density = max(tight + loose, Double.leastNormalMagnitude)
        return log((near + far) / density)
    }
}
