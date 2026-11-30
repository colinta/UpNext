////
///  GoogleCalendarSource.swift
//
//  Reads calendars and events directly from the Google Calendar API, so RSVP
//  changes show up without waiting for iOS to sync its CalDAV account.
//

import Foundation

@MainActor
final class GoogleCalendarSource: CalendarSource {
    let kind = CalendarSourceKind.google
    /// Network-backed; keep well under per-user API quotas.
    let refreshInterval: TimeInterval = 30
    var onChange: (() -> Void)?

    private static let baseURL = URL(string: "https://www.googleapis.com/calendar/v3")!

    private let auth: GoogleAuth
    private var isSigningIn = false

    init(auth: GoogleAuth? = nil) {
        self.auth = auth ?? GoogleAuth()
    }

    var linkState: LinkState {
        if !auth.isConfigured {
            return .unavailable("Add a GoogleClientID to Info.plist to enable Google Calendar.")
        }
        if isSigningIn {
            return .linking
        }
        return auth.isSignedIn ? .linked : .notLinked
    }

    func link() async throws {
        isSigningIn = true
        onChange?()
        defer {
            isSigningIn = false
            onChange?()
        }
        try await auth.signIn()
    }

    func unlink() {
        auth.signOut()
        onChange?()
    }

    // MARK: Fetching

    func fetchCalendars() async throws -> [SourceCalendar] {
        var calendars: [CalendarListEntry] = []
        var pageToken: String?
        repeat {
            var query = [
                URLQueryItem(name: "maxResults", value: "250"),
                URLQueryItem(name: "fields", value: "items(id,summary,summaryOverride,primary),nextPageToken"),
            ]
            if let pageToken {
                query.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let page: CalendarListResponse = try await get(path: "users/me/calendarList", query: query)
            calendars += page.items ?? []
            pageToken = page.nextPageToken
        } while pageToken != nil

        return calendars
            .sorted { ($0.primary ?? false) && !($1.primary ?? false) }
            .map { entry in
                SourceCalendar(
                    source: kind,
                    nativeID: entry.id,
                    title: entry.summaryOverride ?? entry.summary ?? entry.id
                )
            }
    }

    func fetchEvents(in calendars: [SourceCalendar], from start: Date, to end: Date) async throws -> [CalendarEvent] {
        guard !calendars.isEmpty else { return [] }

        let results = await withTaskGroup(of: Result<[CalendarEvent], Error>.self) { group in
            for calendar in calendars {
                group.addTask {
                    do {
                        return .success(try await self.fetchEvents(calendarID: calendar.nativeID, from: start, to: end))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var results: [Result<[CalendarEvent], Error>] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        // One broken calendar (e.g. a stale subscription) shouldn't hide the
        // rest, but auth failures and total failures should surface.
        var events: [CalendarEvent] = []
        var firstError: Error?
        var anySucceeded = false
        for result in results {
            switch result {
            case let .success(calendarEvents):
                anySucceeded = true
                events += calendarEvents
            case let .failure(error):
                if case GoogleAuthError.notSignedIn = error { throw error }
                firstError = firstError ?? error
            }
        }
        if let firstError, !anySucceeded {
            throw firstError
        }
        return events
    }

    private func fetchEvents(calendarID: String, from start: Date, to end: Date) async throws -> [CalendarEvent] {
        let formatter = ISO8601DateFormatter()
        var events: [CalendarEvent] = []
        var pageToken: String?
        repeat {
            var query = [
                URLQueryItem(name: "timeMin", value: formatter.string(from: start)),
                URLQueryItem(name: "timeMax", value: formatter.string(from: end)),
                // Expand recurring events into individual occurrences.
                URLQueryItem(name: "singleEvents", value: "true"),
                URLQueryItem(name: "orderBy", value: "startTime"),
                URLQueryItem(name: "maxResults", value: "250"),
                // With 1, Google returns only the current user as an attendee.
                URLQueryItem(name: "maxAttendees", value: "1"),
                URLQueryItem(name: "fields", value: "items(id,iCalUID,summary,description,status,transparency,eventType,start,end,attendees(self,responseStatus)),nextPageToken"),
            ]
            if let pageToken {
                query.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let page: EventsResponse = try await get(
                path: "calendars/\(Self.escapePathComponent(calendarID))/events",
                query: query
            )
            events += (page.items ?? []).compactMap { makeEvent($0, calendarID: calendarID) }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return events
    }

    private func makeEvent(_ item: EventItem, calendarID: String) -> CalendarEvent? {
        guard item.status != "cancelled" else { return nil }
        // Not meetings: working location markers and focus time blocks.
        if let eventType = item.eventType, eventType == "workingLocation" || eventType == "focusTime" {
            return nil
        }
        guard
            let start = item.start?.resolvedDate,
            let end = item.end?.resolvedDate
        else { return nil }

        let status: AttendeeStatus
        let attendees = item.attendees ?? []
        if let me = attendees.first(where: { $0.`self` == true }) {
            status = AttendeeStatus(googleResponse: me.responseStatus)
        } else if attendees.isEmpty {
            status = .accepted
        } else {
            status = .unknown
        }

        return CalendarEvent(
            source: kind,
            id: item.id,
            calendarID: calendarID,
            externalID: item.iCalUID,
            title: item.summary ?? "(No title)",
            startDate: start,
            endDate: end,
            isAllDay: item.start?.date != nil,
            isFree: item.transparency == "transparent",
            notes: item.description,
            status: status
        )
    }

    // MARK: HTTP

    private func get<T: Decodable>(path: String, query: [URLQueryItem]) async throws -> T {
        var components = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath += "/" + path
        components.queryItems = query
        guard let url = components.url else { throw GoogleAuthError.invalidCallback }

        var (data, statusCode) = try await send(url: url, forceRefresh: false)
        if statusCode == 401 {
            // Token may have been revoked/expired early; refresh once.
            (data, statusCode) = try await send(url: url, forceRefresh: true)
        }
        guard (200..<300).contains(statusCode) else {
            let message = (try? JSONDecoder().decode(APIErrorResponse.self, from: data))?.error.message
            throw GoogleAuthError.server(message ?? "Google Calendar request failed (HTTP \(statusCode)).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func send(url: URL, forceRefresh: Bool) async throws -> (Data, Int) {
        let token = try await auth.validAccessToken(forceRefresh: forceRefresh)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Calendar IDs contain "@" and "#" (e.g. holiday calendars).
    private static func escapePathComponent(_ string: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }
}

// MARK: - API types

private struct CalendarListResponse: Decodable {
    let items: [CalendarListEntry]?
    let nextPageToken: String?
}

private struct CalendarListEntry: Decodable {
    let id: String
    let summary: String?
    let summaryOverride: String?
    let primary: Bool?
}

private struct EventsResponse: Decodable {
    let items: [EventItem]?
    let nextPageToken: String?
}

private struct EventItem: Decodable {
    struct When: Decodable {
        /// Timed events.
        let dateTime: String?
        /// All-day events ("yyyy-MM-dd").
        let date: String?

        private static let internetFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
        private static let fractionalFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private static let dayFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter
        }()

        var resolvedDate: Date? {
            if let dateTime {
                return Self.internetFormatter.date(from: dateTime) ?? Self.fractionalFormatter.date(from: dateTime)
            }
            if let date {
                return Self.dayFormatter.date(from: date)
            }
            return nil
        }
    }

    struct Attendee: Decodable {
        let `self`: Bool?
        let responseStatus: String?
    }

    let id: String
    let iCalUID: String?
    let summary: String?
    let description: String?
    let status: String?
    let transparency: String?
    let eventType: String?
    let start: When?
    let end: When?
    let attendees: [Attendee]?
}

private struct APIErrorResponse: Decodable {
    struct Body: Decodable {
        let message: String?
    }
    let error: Body
}

private extension AttendeeStatus {
    init(googleResponse: String?) {
        switch googleResponse {
        case "accepted": self = .accepted
        case "tentative": self = .tentative
        case "declined": self = .declined
        case "needsAction": self = .pending
        default: self = .unknown
        }
    }
}
