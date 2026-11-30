////
///  CalendarSource.swift
//
//  Abstraction over the places events can come from (Apple's EventKit,
//  Google Calendar API). EventController only talks to `CalendarSource`; it
//  never touches EventKit or Google types directly.
//

import Foundation

enum CalendarSourceKind: String, CaseIterable, Identifiable {
    case apple
    case google

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .apple: return "Apple Calendar"
        case .google: return "Google Calendar"
        }
    }

    var linkActionTitle: String {
        switch self {
        case .apple: return "Use Apple Calendar"
        case .google: return "Sign in with Google"
        }
    }
}

enum LinkState: Equatable {
    case notLinked
    case linking
    case linked
    /// The user said no (e.g. denied calendar permission). Only fixable in
    /// Settings.
    case denied
    /// This source can't be used in this build (e.g. missing Google client
    /// ID).
    case unavailable(String)
}

/// The current user's response to an event. Source-agnostic replacement for
/// `EKParticipantStatus`.
enum AttendeeStatus {
    case accepted
    case tentative
    case declined
    /// Invited, hasn't responded yet.
    case pending
    case unknown
}

struct SourceCalendar: Identifiable, Hashable {
    let source: CalendarSourceKind
    /// Identifier native to the source (EKCalendar.calendarIdentifier, Google
    /// calendar id).
    let nativeID: String
    let title: String

    /// Globally unique across sources; used for the ignore list.
    var id: String { "\(source.rawValue):\(nativeID)" }
}

/// A raw event as reported by a source, before the app's display filtering.
struct CalendarEvent {
    let source: CalendarSourceKind
    /// Unique per occurrence within the source.
    let id: String
    /// `SourceCalendar.nativeID` of the calendar this event belongs to.
    let calendarID: String
    /// iCalendar UID. The same meeting synced to both Apple Calendar and
    /// Google Calendar shares this, which lets us de-duplicate.
    let externalID: String?
    let title: String
    let startDate: Date
    let endDate: Date
    let isAllDay: Bool
    /// Marked "free" / transparent: doesn't block time.
    let isFree: Bool
    let notes: String?
    let status: AttendeeStatus
}

@MainActor
protocol CalendarSource: AnyObject {
    var kind: CalendarSourceKind { get }
    var linkState: LinkState { get }
    /// How long cached events are considered fresh.
    var refreshInterval: TimeInterval { get }
    /// Called by the source when it knows its data changed (or its link state
    /// changed) outside of a fetch.
    var onChange: (() -> Void)? { get set }

    func link() async throws
    func unlink()

    func fetchCalendars() async throws -> [SourceCalendar]
    func fetchEvents(in calendars: [SourceCalendar], from start: Date, to end: Date) async throws -> [CalendarEvent]
}
