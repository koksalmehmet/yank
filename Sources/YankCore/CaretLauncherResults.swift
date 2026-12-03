// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum CaretLauncherResults {
    struct Value: Equatable {
        let title: String
        var detail: String? = nil
        let kind: String
    }

    private static let namedDates = ["today", "tomorrow", "yesterday", "date"]
    private static let namedTimes = ["now", "time"]
    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let minimumDatePrefix = 3

    static func snippets(matching query: String, in library: LauncherLibrary, now: Date) -> [LauncherSnippet] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let spacedQuery = query.contains(where: \.isWhitespace) ? LauncherSearchText(query) : nil
        var registry = LauncherCommandRegistry()
        registry.replaceCommands(of: LauncherLibrary.snippetProvider, with: library.snippetCommands.compactMap { command in
            let alternateKeywords = command.keywords.compactMap { keyword -> String? in
                guard keyword.first == CaretLauncherInput.trigger else { return nil }
                return String(keyword.dropFirst())
            }
            if let spacedQuery, !([command.title] + command.keywords + alternateKeywords).contains(where: {
                LauncherFuzzyMatcher.score(spacedQuery, in: LauncherSearchText($0)) != nil
            }) { return nil }
            return LauncherCommand(id: command.id, title: command.title, subtitle: command.subtitle,
                                   keywords: command.keywords + alternateKeywords,
                                   defaultAction: command.defaultAction, otherActions: command.otherActions)
        })
        let byID = Dictionary(uniqueKeysWithValues: library.snippets.map { ($0.id.uuidString, $0) })
        return LauncherSearch.commands(matching: query, in: registry, usage: LauncherUsage(), now: now,
                                       limit: CaretLauncherInput.resultLimit)
            .compactMap { byID[$0.id.name] }
    }

    static func values(
        matching query: String, now: Date, locale: Locale, timeZone: TimeZone, includeCalculation: Bool = true
    ) -> [Value] {
        let typedQuery = query

        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let name = typedQuery.lowercased()
        if namedTimes.contains(name) {
            return times(now, locale: locale, timeZone: timeZone)
        }
        if name.count >= minimumDatePrefix, let day = date(for: name, now: now, locale: locale, timeZone: timeZone) {
            let format = DateFormatter()
            format.locale = locale
            format.timeZone = timeZone
            format.calendar = Calendar(identifier: .gregorian)
            format.setLocalizedDateFormatFromTemplate("EEEE d MMMM")
            if locale.language.languageCode?.identifier == "en", format.dateFormat.hasPrefix("EEEE ") {
                format.dateFormat = "EEEE, " + format.dateFormat.dropFirst("EEEE ".count)
            }
            let long = format.string(from: day)
            format.setLocalizedDateFormatFromTemplate("d MMM y")
            let iso = isoFormatter(timeZone: timeZone)
            iso.formatOptions = [.withFullDate]
            return [long, format.string(from: day), iso.string(from: day)].map { Value(title: $0, kind: "Date") }
        }
        guard includeCalculation, LauncherCalculator.parseNumber(query, locale: locale) == nil,
              let value = LauncherCalculator.evaluate(query, locale: locale) else { return [] }
        return [Value(title: LauncherCalculator.format(value, locale: locale),
                      detail: query.replacingOccurrences(of: "*", with: " × ")
                          .replacingOccurrences(of: "/", with: " ÷ "),
                      kind: "Calculation")]
    }

    private static func date(for query: String, now: Date, locale: Locale, timeZone: TimeZone) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = timeZone
        if let name = namedDates.first(where: { matches(query, name: $0) }) {
            let offset = name == "tomorrow" ? 1 : name == "yesterday" ? -1 : 0
            return calendar.date(byAdding: .day, value: offset, to: now)
        }
        let dateSymbols = DateFormatter()
        dateSymbols.locale = locale
        dateSymbols.calendar = calendar
        let localWeekdays = dateSymbols.weekdaySymbols ?? weekdays
        let day = weekdays.indices.first {
            matches(query, name: weekdays[$0]) || matches(query, name: localWeekdays[$0].lowercased())
        }
        guard let day else { return nil }
        let offset = (day + 1 - calendar.component(.weekday, from: now) + weekdays.count) % weekdays.count
        return calendar.date(byAdding: .day, value: offset, to: now)
    }

    private static func matches(_ query: String, name: String) -> Bool {
        query.count >= minimumDatePrefix && name.hasPrefix(query)
    }

    private static func times(_ now: Date, locale: Locale, timeZone: TimeZone) -> [Value] {
        let local = DateFormatter()
        local.locale = locale
        local.timeZone = timeZone
        local.timeStyle = .short
        let short = local.string(from: now)
        local.timeStyle = .medium
        let medium = local.string(from: now)
        return [short, medium, isoFormatter(timeZone: timeZone).string(from: now)]
            .map { Value(title: $0, kind: "Time") }
    }

    private static func isoFormatter(timeZone: TimeZone) -> ISO8601DateFormatter {
        let format = ISO8601DateFormatter()
        format.timeZone = timeZone
        return format
    }
}
