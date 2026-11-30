////
///  AppleCalendarSource.swift
//

import Foundation
import EventKit

@MainActor
final class AppleCalendarSource: CalendarSource {
    let kind = CalendarSourceKind.apple
    /// EventKit reads are local and cheap, and we also get change
    /// notifications, so this is just a fallback.
    let refreshInterval: TimeInterval = 10
    var onChange: (() -> Void)?

    private let eventStore = EKEventStore()
    private var isRequestingAccess = false
    private var lastRefreshedSources: Date?
    private var storeObserver: NSObjectProtocol?

    init() {
        storeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: eventStore,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onChange?()
            }
        }
    }

    deinit {
        if let storeObserver {
            NotificationCenter.default.removeObserver(storeObserver)
        }
    }

    var linkState: LinkState {
        if isRequestingAccess {
            return .linking
        }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return .linked
        case .notDetermined:
            return .notLinked
        case .denied, .restricted, .writeOnly:
            return .denied
        @unknown default:
            return .denied
        }
    }

    func link() async throws {
        isRequestingAccess = true
        onChange?()
        defer {
            isRequestingAccess = false
            onChange?()
        }
        _ = try await eventStore.requestFullAccessToEvents()
    }

    /// Calendar permission can only be revoked in Settings.
    func unlink() {}

    func fetchCalendars() async throws -> [SourceCalendar] {
        guard linkState == .linked else { return [] }
        return eventStore.calendars(for: .event).map { calendar in
            SourceCalendar(source: kind, nativeID: calendar.calendarIdentifier, title: calendar.title)
        }
    }

    func fetchEvents(in calendars: [SourceCalendar], from start: Date, to end: Date) async throws -> [CalendarEvent] {
        guard linkState == .linked else { return [] }

        let now = Date()
        let isStale = lastRefreshedSources.map { now.timeIntervalSince($0) > 60 } ?? true
        if isStale {
            // Asks EventKit to sync remote accounts (CalDAV, Exchange). Results
            // arrive later via .EKEventStoreChanged.
            eventStore.refreshSourcesIfNecessary()
            lastRefreshedSources = now
        }

        let nativeIDs = Set(calendars.map(\.nativeID))
        let ekCalendars = eventStore.calendars(for: .event).filter { nativeIDs.contains($0.calendarIdentifier) }
        guard !ekCalendars.isEmpty else { return [] }

        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: ekCalendars)
        return eventStore.events(matching: predicate).compactMap { event in
            guard let startDate = event.startDate, let endDate = event.endDate else { return nil }

            let me = event.attendees?.first(where: \.isCurrentUser)
            let status: AttendeeStatus
            if let me {
                status = AttendeeStatus(me.participantStatus)
            } else if event.attendees?.isEmpty ?? true {
                status = .accepted
            } else {
                status = .unknown
            }

            return CalendarEvent(
                source: kind,
                // EventKit can reuse an identifier across occurrences of a
                // recurring event; EventController appends the start date.
                id: event.eventIdentifier ?? event.calendarItemIdentifier,
                calendarID: event.calendar?.calendarIdentifier ?? "",
                externalID: event.calendarItemExternalIdentifier,
                title: event.title ?? "",
                startDate: startDate,
                endDate: endDate,
                isAllDay: event.isAllDay,
                isFree: event.availability == .free,
                notes: event.notes,
                status: status
            )
        }
    }
}

private extension AttendeeStatus {
    init(_ status: EKParticipantStatus) {
        switch status {
        case .accepted, .completed, .inProcess:
            self = .accepted
        case .tentative:
            self = .tentative
        case .declined:
            self = .declined
        case .pending:
            self = .pending
        default:
            self = .unknown
        }
    }
}
