////
///  AppState.swift
//


import Foundation
import UIKit
import SwiftUI

private let calendar = Calendar.current
private let dayMonthYearComponents: Set<Foundation.Calendar.Component> = [.day, .month, .year]

private extension Date {
    func isSameDay(as date: Date) -> Bool {
        let startComponents = calendar.dateComponents(dayMonthYearComponents, from: self)
        let dateComponents = calendar.dateComponents(dayMonthYearComponents, from: date)
        return startComponents.day == dateComponents.day && startComponents.month == dateComponents.month && startComponents.year == dateComponents.year
    }
}

@MainActor
class EventController: ObservableObject {
    struct SelectedCalendar {
        let isSelected: Bool
        let title: String
        /// `SourceCalendar.id` (unique across sources).
        let id: String
        let source: CalendarSourceKind
    }

    struct Event {
        static let timeFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return formatter
        }()

        static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter
        }()

        let id: String
        let title: String
        let startDate: Date
        let endDate: Date
        let status: AttendeeStatus

        init(id: String, title: String, startDate: Date, endDate: Date, status: AttendeeStatus) {
            // EventKit can reuse an identifier across occurrences of a recurring
            // event. List identity and dismissal must identify one occurrence.
            self.id = "\(id)|\(startDate.timeIntervalSinceReferenceDate)"
            self.title = title
            self.startDate = startDate
            self.endDate = endDate
            self.status = status
        }

        var hasStarted: Bool {
            remaining < 0
        }

        var startTime: String {
            Event.timeFormatter.string(from: startDate)
        }
        var endTime: String {
            Event.timeFormatter.string(from: endDate)
        }
        var remaining: TimeInterval {
            startDate.timeIntervalSinceNow.rounded()
        }
        var remainingPercent: TimeInterval {
            Date().timeIntervalSince(startDate) / (endDate.timeIntervalSinceNow - startDate.timeIntervalSinceNow)
        }

        var isSoon: Bool {
            remaining < 300
        }
        var isVerySoon: Bool {
            remaining < 60
        }
		var isStarted: Bool {
			remaining < 0
		}
        /// Starts before tomorrow (includes ongoing events that started earlier).
        var isToday: Bool {
            let startOfToday = calendar.startOfDay(for: Date())
            guard let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) else { return false }
            return startDate < startOfTomorrow
        }
        var dayHeader: String? {
            guard !isToday else { return nil }
            if calendar.isDateInTomorrow(startDate) {
                return "Tomorrow"
            }
            return Event.dateFormatter.string(from: startDate)
        }
        var nearestRemainingDesc: String {
            var prefix: String, suffix: String
            let interval: TimeInterval
            if (hasStarted) {
                prefix = ""
                suffix = " remaining"
                interval = endDate.timeIntervalSinceNow
            } else {
                prefix = "in "
                suffix = ""
                interval = startDate.timeIntervalSinceNow
            }

            return remainingDesc(interval: interval, prefix: prefix, suffix: suffix)
        }

        var remainingUntilStartDesc: String {
            let interval = startDate.timeIntervalSince1970 - Date().timeIntervalSince1970

            if interval < 0 {
                return remainingDesc(interval: -interval, prefix: "", suffix: " ago")
            } else {
                return remainingDesc(interval: interval, prefix: "in ", suffix: "")
            }
        }

        private func remainingDesc(interval: TimeInterval, prefix: String, suffix: String) -> String {
            let remaining = Double(interval.rounded())

            if remaining < 60 && remaining > -60 {
                return "\(prefix)\(Int(remaining.rounded()))s\(suffix)"
            }
            if remaining <= 300 {
                let minutes = Int(remaining) / 60
                let seconds = Int((remaining - Double(minutes) * 60).rounded(.up))
                return "\(prefix)\(minutes)m \(seconds < 10 ? "0" : "")\(seconds)s\(suffix)"
            }
            let remainingMinutes = remaining / 60
            if remainingMinutes < 60 {
                return "\(prefix)\(Int(remainingMinutes.rounded()))m\(suffix)"
            }
            if remainingMinutes < 240 {
                let hours = Int(remainingMinutes) / 60
                let minutes = Int((remainingMinutes - Double(hours) * 60).rounded(.up))
                return "\(prefix)\(hours)h \(minutes)m\(suffix)"
            }
            let remainingHours = remainingMinutes / 60
            if remainingHours < 24 {
                return "\(prefix)\(Int(remainingHours.rounded()))h\(suffix)"
            }
            let remainingDays = remainingHours / 24
            return "\(prefix)\(Int(remainingDays.rounded()))d\(suffix)"
        }

        func sameDay(as date: Event) -> Bool {
            startDate.isSameDay(as: date.startDate)
        }
    }
    
    private static let ignoredIdsKey = "ignoredCalendarIds"
    private static let legacyIgnoredIdsKey = "EKCalendar.ignoredIds"

    let sources: [any CalendarSource]
    var dismissedEvents: [Event] = []

    @Published private(set) var linkStates: [CalendarSourceKind: LinkState] = [:]
    /// Last error per source (cleared on the next successful fetch).
    @Published private(set) var errors: [CalendarSourceKind: String] = [:]
    @Published private(set) var selectedCalendars: [SelectedCalendar] = []
    @Published private(set) var events: [Event]? = nil
    @Published private(set) var lastFetched: Date? = nil
    @Published var soonEvent: Event?

    private var ignoredIds: Set<String>
    private var calendars: [CalendarSourceKind: [SourceCalendar]] = [:]
    private var rawEvents: [CalendarSourceKind: [CalendarEvent]] = [:]
    private var lastRefresh: [CalendarSourceKind: Date] = [:]
    private var inFlight: Set<CalendarSourceKind> = []
    private var pendingRefresh: Set<CalendarSourceKind> = []
    private var activeObserver: NSObjectProtocol?

    var lastFetchedAgo: Int? {
        lastFetched.map { Int(Date().timeIntervalSince1970 - $0.timeIntervalSince1970) }
    }

    var nextEvents: [Event] {
        guard let events = events else { return [] }
        return events.filter { $0.startDate > Date() }
    }

    var currentEvents: [Event] {
        guard let events = events else { return [] }
        return events.filter { $0.endDate > Date() && $0.startDate < Date() }
    }

    func linkState(_ kind: CalendarSourceKind) -> LinkState {
        linkStates[kind] ?? .notLinked
    }

    var hasLinkedSource: Bool {
        linkStates.values.contains(.linked)
    }

    var isLinking: Bool {
        linkStates.values.contains(.linking)
    }

    var hasErrors: Bool {
        !errors.isEmpty
    }

    let nowOffset: TimeInterval

    init(
        nowOffset: TimeInterval = 0,
        sources: [any CalendarSource]? = nil
    ) {
        let sources = sources ?? [AppleCalendarSource(), GoogleCalendarSource()]
        self.nowOffset = nowOffset
        self.sources = sources
        self.ignoredIds = Self.loadIgnoredIds()

        for source in sources {
            let kind = source.kind
            source.onChange = { [weak self] in
                self?.sourceDidChange(kind)
            }
        }
        syncLinkStates()

        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAll()
            }
        }

        tick()
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    private static func loadIgnoredIds() -> Set<String> {
        let defaults = UserDefaults.standard
        if let ids = defaults.array(forKey: ignoredIdsKey) as? [String] {
            return Set(ids)
        }
        // Before multiple sources, ids were bare EventKit calendar identifiers.
        let legacy = defaults.array(forKey: legacyIgnoredIdsKey) as? [String] ?? []
        let migrated = Set(legacy.map { "\(CalendarSourceKind.apple.rawValue):\($0)" })
        defaults.set(Array(migrated), forKey: ignoredIdsKey)
        return migrated
    }

    private func source(_ kind: CalendarSourceKind) -> (any CalendarSource)? {
        sources.first { $0.kind == kind }
    }

    // MARK: Linking

    func link(_ kind: CalendarSourceKind) {
        guard let source = source(kind) else { return }
        errors[kind] = nil
        Task {
            do {
                try await source.link()
            } catch GoogleAuthError.cancelled {
                // User backed out; nothing to report.
            } catch {
                errors[kind] = error.localizedDescription
            }
            sourceDidChange(kind)
        }
    }

    func unlink(_ kind: CalendarSourceKind) {
        source(kind)?.unlink()
        sourceDidChange(kind)
    }

    private func syncLinkStates() {
        var states: [CalendarSourceKind: LinkState] = [:]
        for source in sources {
            states[source.kind] = source.linkState
        }
        if states != linkStates {
            linkStates = states
        }
    }

    private func sourceDidChange(_ kind: CalendarSourceKind) {
        syncLinkStates()
        if linkState(kind) == .linked {
            refresh(kind)
        } else {
            calendars[kind] = nil
            rawEvents[kind] = nil
            lastRefresh[kind] = nil
            updateSelectedCalendars()
            recompute()
        }
    }

    // MARK: Fetching

    /// Called frequently (timer). Starts any due source refreshes, and
    /// recomputes the visible events from the cache (countdowns, ended events,
    /// "soon" event).
    func tick() {
        // Permission can change outside the app (Settings).
        syncLinkStates()
        let now = Date()
        for source in sources where source.linkState == .linked && !inFlight.contains(source.kind) {
            let isDue = lastRefresh[source.kind].map { now.timeIntervalSince($0) >= source.refreshInterval } ?? true
            if isDue {
                refresh(source.kind)
            }
        }
        recompute()
    }

    func refreshAll() {
        syncLinkStates()
        for source in sources where source.linkState == .linked {
            refresh(source.kind)
        }
    }

    /// Fetches now. If a fetch is already running, another one runs after it
    /// (its results may predate whatever triggered this call).
    private func refresh(_ kind: CalendarSourceKind) {
        guard !inFlight.contains(kind) else {
            pendingRefresh.insert(kind)
            return
        }
        guard let source = source(kind), source.linkState == .linked else { return }

        inFlight.insert(kind)
        Task {
            await performRefresh(source)
            inFlight.remove(kind)
            lastRefresh[kind] = Date()
            if pendingRefresh.remove(kind) != nil {
                refresh(kind)
            }
        }
    }

    private func performRefresh(_ source: any CalendarSource) async {
        let kind = source.kind
        let now = Date(timeIntervalSinceNow: nowOffset)
        let start = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: DateComponents(day: 2), to: now) else { return }

        do {
            let sourceCalendars = try await source.fetchCalendars()
            let included = sourceCalendars.filter { !ignoredIds.contains($0.id) }
            let fetched = try await source.fetchEvents(in: included, from: start, to: end)

            // Unlinked while the request was in flight.
            guard source.linkState == .linked else { return }
            calendars[kind] = sourceCalendars
            rawEvents[kind] = fetched
            errors[kind] = nil
            lastFetched = Date()
        } catch {
            errors[kind] = error.localizedDescription
        }

        syncLinkStates()
        if source.linkState != .linked {
            // e.g. Google refresh token was revoked.
            calendars[kind] = nil
            rawEvents[kind] = nil
        }
        updateSelectedCalendars()
        recompute()
    }

    // MARK: Calendar selection

    func toggle(_ selectedCalendar: SelectedCalendar) {
        if ignoredIds.contains(selectedCalendar.id) {
            ignoredIds.remove(selectedCalendar.id)
        } else {
            ignoredIds.insert(selectedCalendar.id)
        }
        UserDefaults.standard.set(Array(ignoredIds), forKey: Self.ignoredIdsKey)

        updateSelectedCalendars()
        // Hiding is instant (filtered in recompute); showing needs a fetch.
        recompute()
        refresh(selectedCalendar.source)
    }

    private func updateSelectedCalendars() {
        selectedCalendars = sources.flatMap { source in
            (calendars[source.kind] ?? []).map { calendar in
                SelectedCalendar(
                    isSelected: !ignoredIds.contains(calendar.id),
                    title: calendar.title,
                    id: calendar.id,
                    source: source.kind
                )
            }
        }
    }

    // MARK: Events

    func dismiss() {
        guard let event = soonEvent else { return }
        self.soonEvent = nil
        dismissedEvents.append(event)
    }

    func isDismissed(_ event: Event) -> Bool {
        dismissedEvents.contains(where: { $0.id == event.id })
    }

    private func recompute() {
        let now = Date(timeIntervalSinceNow: self.nowOffset)
        self.dismissedEvents = self.dismissedEvents.filter { $0.endDate > now }

        let loadedSources = sources.filter { linkState($0.kind) == .linked && rawEvents[$0.kind] != nil }
        guard !loadedSources.isEmpty else {
            if events != nil { events = nil }
            soonEvent = nil
            return
        }

        // When the same meeting comes from more than one source (e.g. a Google
        // account that is also synced into Apple Calendar), keep the copy from
        // the source that updates fastest (Google, since it's read directly).
        let preferred = loadedSources.sorted { $0.kind == .google && $1.kind != .google }
        var seenKeys: Set<String> = []
        var allEvents: [Event] = []
        for source in preferred {
            var sourceKeys: Set<String> = []
            for event in rawEvents[source.kind] ?? [] {
                guard
                    !ignoredIds.contains("\(source.kind.rawValue):\(event.calendarID)"),
                    !event.isFree,
                    !event.isAllDay,
                    event.endDate > now
                else { continue }
                if let notes = event.notes, notes.contains("focus time") || notes.contains("#ignore") {
                    continue
                }
                guard event.status == .accepted || event.startDate > now else { continue }

                if let externalID = event.externalID {
                    let key = "\(externalID)|\(event.startDate.timeIntervalSinceReferenceDate)"
                    guard !seenKeys.contains(key) else { continue }
                    sourceKeys.insert(key)
                }

                allEvents.append(Event(
                    id: "\(source.kind.rawValue):\(event.id)",
                    title: event.title,
                    startDate: event.startDate,
                    endDate: event.endDate,
                    status: event.status
                ))
            }
            seenKeys.formUnion(sourceKeys)
        }

        self.events = allEvents.sorted { $0.startDate < $1.startDate }

        if let soonEvent = self.soonEvent,
           !allEvents.contains(where: { $0.id == soonEvent.id }) ||
           soonEvent.startDate.timeIntervalSinceNow < -300 ||
            soonEvent.endDate.timeIntervalSinceNow < 0
        {
            self.soonEvent = nil
        }

        if self.soonEvent == nil {
            self.soonEvent = self.events?.first(where: {
                $0.startDate > now
                && $0.isSoon
                && !isDismissed($0)
                && $0.status == .accepted
            })
        }
    }
}
