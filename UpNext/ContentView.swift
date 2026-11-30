////
///  ContentView.swift
//

import SwiftUI
import Combine

typealias Event = EventController.Event
var textToCopy = ""

struct ContentView: View {
    @StateObject var controller = EventController()
    @State var selectingCalendars = false
    let timer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if let soonEvent = controller.soonEvent {
                SoonEventView(soonEvent)
                    .onTap {
                        self.controller.dismiss()
                    }
            }
            else if !controller.hasLinkedSource {
                LinkSourcesView(controller: controller)
            }
            else {
                // System navigation bar + toolbar items let iOS place the
                // controls correctly (including vertical bars on iPhone Duo).
                NavigationStack {
                    EventsView(controller.events ?? [])
                        .onCalendarsTap { selectingCalendars = true }
                        .isLoading(controller.events == nil)
                        .hasErrors(controller.hasErrors)
                }
                .sheet(isPresented: $selectingCalendars) {
                    CalendarsView(
                        controller.selectedCalendars,
                        linkStates: controller.linkStates,
                        errors: controller.errors,
                        onToggle: { calendar in
                            controller.toggle(calendar)
                        },
                        onLink: { kind in
                            controller.link(kind)
                        },
                        onUnlink: { kind in
                            controller.unlink(kind)
                        }
                    )
                        .onDismiss {
                            selectingCalendars = false
                        }
                }
            }
        }.onReceive(timer) { _ in
            self.controller.tick()
        }
    }
}

/// Shown at launch until at least one calendar source is linked.
struct LinkSourcesView: View {
    @ObservedObject var controller: EventController

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "calendar")
                .font(.system(size: 56))
                .foregroundStyle(.tint)
            Text("To use this app we will need access to your calendar(s).")
                .multilineTextAlignment(.center)
            VStack(spacing: 16) {
                ForEach(CalendarSourceKind.allCases) { kind in
                    LinkSourceButton(
                        kind: kind,
                        state: controller.linkState(kind),
                        error: controller.errors[kind],
                        isProminent: true,
                        onLink: { controller.link(kind) }
                    )
                }
            }
            Spacer()
        }
        .padding()
        .frame(maxWidth: 500)
    }
}

/// "Use Apple Calendar" / "Sign in with Google", or the reason it can't be
/// used.
struct LinkSourceButton: View {
    let kind: CalendarSourceKind
    let state: LinkState
    let error: String?
    var isProminent = false
    let onLink: () -> Void

    @Environment(\.openURL) private var openURL

    var systemImage: String {
        switch kind {
        case .apple: return "calendar"
        case .google: return "g.circle"
        }
    }

    var body: some View {
        VStack(alignment: isProminent ? .center : .leading, spacing: 6) {
            switch state {
            case .linked:
                EmptyView()
            case .linking:
                HStack {
                    ProgressView()
                    Text(kind == .google ? "Signing in to Google…" : "Requesting permission…")
                }
            case .notLinked:
                button(kind.linkActionTitle, systemImage: systemImage, action: onLink)
            case .denied:
                button("Open Settings", systemImage: "gear") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                caption("Access to \(kind.displayName) has been denied.")
            case let .unavailable(reason):
                button(kind.linkActionTitle, systemImage: systemImage, action: {})
                    .disabled(true)
                caption(reason)
            }
            if let error {
                caption(error).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func button(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        if isProminent {
            Button(action: action) {
                Label(title, systemImage: systemImage)
                    .frame(minWidth: 220)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else {
            Button(action: action) {
                Label(title, systemImage: systemImage)
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(isProminent ? .center : .leading)
    }
}

struct SoonEventView: View {
    let soonEvent: Event
    let onTap: (() -> Void)?
	@Environment(\.colorScheme) var currentMode

    init(_ event: Event, onTap: (() -> Void)? = nil) {
        self.soonEvent = event
        self.onTap = onTap
    }

    func onTap(_ onTap: @escaping () -> Void) -> Self {
        return SoonEventView(soonEvent, onTap: onTap)
    }
	
	var startingText: String {
		if soonEvent.remaining > 0 {
			return "is starting soon"
		} else {
			return "just started"
		}
	}
	
	var color1: Color {
		currentMode == .dark ? Color.orange : Color.init(hue: 354/360, saturation: 77/100, brightness: 87/100)
	}
	var color2: Color {
		currentMode == .dark ? Color.purple : Color.mint
	}
	var urgentColor1: Color {
		Color.red
	}
	var urgentColor2: Color {
		Color.blue
	}
	func bgColor(altColor: Bool) -> Color {
		if soonEvent.isStarted {
			return altColor ? urgentColor1 : urgentColor2
		} else if soonEvent.isVerySoon {
			return altColor ? color1 : color2
		} else {
			return currentMode == .dark ? Color.black : Color.white
		}
	}

    var body: some View {
        VStack {
            Group {
                Spacer()
                Text("\(soonEvent.title) \(startingText) (\(soonEvent.remainingUntilStartDesc))")
                Spacer()
            }
            .padding([.leading, .trailing], 10)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        }
        // Only the background bleeds to the edges; the text stays inside the
        // safe area (camera, vertical bars on iPhone Duo, etc).
        .background(bgColor(altColor: Int(soonEvent.remaining) % 2 == 0).ignoresSafeArea())
        .contentShape(Rectangle())
        .onTapGesture {
            self.onTap?()
        }
    }
}

struct CalendarsView: View {
    let calendars: [EventController.SelectedCalendar]
    let linkStates: [CalendarSourceKind: LinkState]
    let errors: [CalendarSourceKind: String]
    let onToggle: (_: EventController.SelectedCalendar) -> Void
    let onLink: (_: CalendarSourceKind) -> Void
    let onUnlink: (_: CalendarSourceKind) -> Void
    var onDismiss: (() -> Void)?

    init(
        _ calendars: [EventController.SelectedCalendar],
        linkStates: [CalendarSourceKind: LinkState],
        errors: [CalendarSourceKind: String] = [:],
        onToggle: @escaping (_: EventController.SelectedCalendar) -> Void,
        onLink: @escaping (_: CalendarSourceKind) -> Void = { _ in },
        onUnlink: @escaping (_: CalendarSourceKind) -> Void = { _ in },
        onDismiss: (() -> Void)? = nil
    ) {
        self.calendars = calendars
        self.linkStates = linkStates
        self.errors = errors
        self.onToggle = onToggle
        self.onLink = onLink
        self.onUnlink = onUnlink
        self.onDismiss = onDismiss
    }

    func onDismiss(_ onDismiss: @escaping () -> Void) -> Self {
        var copy = self
        copy.onDismiss = onDismiss
        return copy
    }

    var linkedSources: [CalendarSourceKind] {
        CalendarSourceKind.allCases.filter { linkStates[$0] == .linked }
    }

    var unlinkedSources: [CalendarSourceKind] {
        CalendarSourceKind.allCases.filter { linkStates[$0] != .linked }
    }

    @ViewBuilder
    func footer(for source: CalendarSourceKind) -> some View {
        if let error = errors[source] {
            Text(error).foregroundStyle(.red)
        } else if source == .apple, linkedSources.contains(.google) {
            Text("If your Google account is also added to Apple Calendar, uncheck those calendars here. Google Calendar events update faster.")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(linkedSources) { source in
                    Section {
                        ForEach(calendars.filter { $0.source == source }, id: \.id) { calendar in
                            Button(action: {
                                onToggle(calendar)
                            }) {
                                HStack {
                                    Image(systemName: calendar.isSelected ? "checkmark.circle.fill" : "checkmark.circle")
                                    Text(calendar.title)
                                }
                            }
                        }
                        if source == .google {
                            Button(role: .destructive, action: { onUnlink(source) }) {
                                Label("Sign out of Google", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        }
                    } header: {
                        Text(source.displayName)
                    } footer: {
                        footer(for: source)
                    }
                }

                if !unlinkedSources.isEmpty {
                    Section("Add Calendars") {
                        ForEach(unlinkedSources) { source in
                            LinkSourceButton(
                                kind: source,
                                state: linkStates[source] ?? .notLinked,
                                error: errors[source],
                                onLink: { onLink(source) }
                            )
                        }
                    }
                }
            }
            .navigationTitle("Calendars")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: onDismiss ?? {}) {
                        Label("Done", systemImage: "checkmark")
                    }
                }
            }
        }
    }
}

struct EventsView: View {
    typealias EventAndPrev = (Event, Event?)
    let events: [Event]
    var onCalendarsTap: (() -> Void)?
    /// No source has finished loading yet.
    var isLoading = false
    /// A calendar source failed; flagged on the Calendars button.
    var hasErrors = false

    init(_ events: [Event], onCalendarsTap: (() -> Void)? = nil) {
        self.events = events
        self.onCalendarsTap = onCalendarsTap
    }

    func onCalendarsTap(_ onCalendarsTap: @escaping () -> Void) -> Self {
        var copy = self
        copy.onCalendarsTap = onCalendarsTap
        return copy
    }

    func isLoading(_ isLoading: Bool) -> Self {
        var copy = self
        copy.isLoading = isLoading
        return copy
    }

    func hasErrors(_ hasErrors: Bool) -> Self {
        var copy = self
        copy.hasErrors = hasErrors
        return copy
    }

    var title: String {
        if isLoading {
            return "Loading…"
        }
        return "\(events.count) Upcoming Event" + (events.count == 1 ? "" : "s")
    }

    // Title + symbol (Label) lets the system choose the representation:
    // icon-only in a vertical bar, title + icon in an overflow menu.
    @ToolbarContentBuilder
    func toolbarItems() -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: {
                copyToClipboard(text: textToCopy)
            }) {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
        if let onCalendarsTap = onCalendarsTap {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: {
                    onCalendarsTap()
                }) {
                    Label("Calendars", systemImage: hasErrors ? "calendar.badge.exclamationmark" : "calendar")
                }
            }
        }
    }

	func copyToClipboard(text: String) {
		UIPasteboard.general.string = text
	}
	
    func listItemText(_ text: String) -> some View {
        HStack {
            VStack {
                Text(text)
            }.padding([.leading], 10)
            Spacer()
        }
    }
	@Environment(\.colorScheme) var currentMode
	var bgBar: Color {
		currentMode == .dark ? Color.gray.opacity(0.4) : Color.gray.opacity(0.2)
	}

	func listItem(_ event: Event) -> some View {
		ZStack {
			GeometryReader { metrics in
				if event.status == .accepted {
					if (event.hasStarted) {
						HStack {
							bgBar.frame(width: metrics.size.width * event.remainingPercent, height: metrics.size.height)
								.padding(0)
							Spacer()
						}
					} else {
						Color.clear
					}
				} else if event.status == .declined {
					ZStack {
						Stripes(config: StripesConfig(
							background: Color.pink.opacity(0.2),
							foreground: Color.pink.opacity(0.5),
							degrees: 30))
					}
				} else if event.status == .unknown || event.status == .pending {
					ZStack {
						Stripes(config: StripesConfig(
							background: Color.clear,
							foreground: bgBar,
							degrees: 30, barWidth: 10))
					}
				} else {
					Color.gray.opacity(0.2)
				}
			}
			
			VStack {
				if (event.hasStarted) {
					listItemText("\(event.title) until \(event.endTime) (\(event.nearestRemainingDesc))")
				} else {
					listItemText("\(event.title) at \(event.startTime) (\(event.nearestRemainingDesc))")
				}
			}.padding(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
		}
	}

    func eventsAndPrev(_ events: [Event]) -> [EventAndPrev] {
        var prevEvent: Event? = nil
        return events.map { event in
            let value = (event, prevEvent)
            prevEvent = event
            return value
        }
    }

    /// Set when the inner display is partially folded (an active `.division`
    /// reserved region intersects this view).
    @State private var isFolded = false
    /// Regular width: iPhone Duo inner display (open or folded), iPad, etc.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var todayList: some View {
        eventList(events.filter(\.isToday), emptyText: "No events today")
    }

    var laterList: some View {
        eventList(events.filter { !$0.isToday }, emptyText: "No upcoming events")
    }

    /// Pre-27.1 fallback: wider than tall → side by side, else top/bottom.
    @State private var isLandscape = true

    var body: some View {
        ZStack {
            if isLoading {
                if hasErrors {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                        Text("Couldn't load events. Tap the calendar button for details.")
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                } else {
                    ProgressView()
                }
            } else if #available(iOS 27.1, *), isFolded || horizontalSizeClass == .regular {
                // Split arrangement: side by side when wider than tall, top/bottom
                // when taller than wide, and each pane on its own side of the
                // fold when partially folded. Today is leading/top.
                ArrangementView {
                    todayList
                } secondary: {
                    laterList
                }
                .arrangementViewStyle(.split)
            } else if horizontalSizeClass == .regular {
                let layout = isLandscape
                    ? AnyLayout(HStackLayout(spacing: 0))
                    : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    todayList
                    Divider()
                    laterList
                }
            } else {
                eventList(events, emptyText: "No Events")
            }
        }
        .modifier(FoldDetector(isFolded: $isFolded))
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width > proxy.size.height
        } action: { isLandscape in
            self.isLandscape = isLandscape
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarItems() }
    }

    func eventList(_ events: [Event], emptyText: String) -> some View {
        VStack {
            if events.count == 0 {
				Group {
					Spacer()
					Text(emptyText)
					Spacer()
				}
            }
            else {
                List(eventsAndPrev(events), id: \EventAndPrev.0.id) { (event, prevEvent) in
                    if let header = event.dayHeader,
                       prevEvent.map({ !event.sameDay(as: $0) }) ?? true {
                        Text(header)
                    }
					listItem(event)
						.listRowInsets(EdgeInsets())
                }.listStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Reports whether the device fold (an active `.division` reserved region,
/// e.g. iPhone Duo partially folded) currently intersects the modified view.
struct FoldDetector: ViewModifier {
    @Binding var isFolded: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.onGeometryChange(for: Bool.self) { proxy in
                proxy.reservedRegions(kind: .division).contains { $0.isActive }
            } action: { isFolded in
                self.isFolded = isFolded
            }
        } else {
            content
        }
    }
}

  // //
 // //  PREVIEWS
// //

struct EventsView_Upcoming_Previews: PreviewProvider {
    static var previews: some View {
        let now = Date()
        let calendar = Calendar.current
        let oneDay = 1440
        let offsets: [(String, Int, Int, AttendeeStatus)] = [
            ("Start the day off right, with a long meeting. ", -30, 30, .accepted),
            ("Something quick", 30, 60, .accepted),
            ("Meet with and discuss lots of interesting features and changes that may or may not have impact to users. ", 90, 150, .declined),
            ("Another one", oneDay, 150, .accepted),
            ("Something else", oneDay + 15, 150, .unknown),
			("Nothing!", oneDay + oneDay + 15, 150, .tentative),
        ]
        let events: [Event] = offsets.map { (title, startOffset, endOffset, status) in
            let startComponents = DateComponents(minute: startOffset)
            let endComponents = DateComponents(minute: endOffset)
            let startTime = calendar.date(byAdding: startComponents, to: now)!
            let endTime = calendar.date(byAdding: endComponents, to: now)!
            let postfix: String = ({
                switch status {
                case .accepted:
                    return " (accepted)"
                case .tentative:
                    return " (maybe)"
                case .declined:
                    return " (declined)"
				case .unknown:
                    return " (unknown)"
				default:
					return " (???)"
                }
            })()
            return Event(id: "\(startTime)-\(endComponents)", title: "\(title)\(postfix)", startDate: startTime, endDate: endTime, status: status)
        }

        return NavigationStack {
            EventsView(events, onCalendarsTap: {})
        }
    }
}

struct EventsView_Status_Previews: PreviewProvider {
    static var previews: some View {
        let now = Date()
        let calendar = Calendar.current
        let offsets: [(Int, Int, AttendeeStatus)] = [
            (-15, 15, .accepted),
			(15, 30, .accepted),
            (30, 60, .tentative),
            (90, 150, .declined),
            (180, 150, .unknown)
        ]
        let events: [Event] = offsets.map { (startOffset, endOffset, status) in
            let startComponents = DateComponents(minute: startOffset)
            let endComponents = DateComponents(minute: endOffset)
            let startTime = calendar.date(byAdding: startComponents, to: now)!
            let endTime = calendar.date(byAdding: endComponents, to: now)!
            let title: String = ({
                switch status {
                case .accepted:
                    return "Working, confirmed"
                case .tentative:
                    return "Working, maybe"
                case .declined:
                    return "Working, no way"
                default:
                    return "Working, unknown"
                }
            })()
            return Event(id: "\(startTime)-\(endComponents)", title: title, startDate: startTime, endDate: endTime, status: status)
        }

        return NavigationStack {
            EventsView(events, onCalendarsTap: {})
        }
    }
}

struct EventsView_Current_Previews: PreviewProvider {
    static var previews: some View {
        let now = Date()
        let calendar = Calendar.current

        let startComponents = DateComponents(minute: -5)
        let endComponents = DateComponents(minute: 25)
        let startTime = calendar.date(byAdding: startComponents, to: now)!
        let endTime = calendar.date(byAdding: endComponents, to: now)!

        let event = Event(id: "\(startTime)-\(endComponents)", title: "Do some work", startDate: startTime, endDate: endTime, status: .accepted)

        let events: [Event] = [(15, 30), (30, 60), (90, 150)].map { (startOffset, endOffset) in
            let startComponents = DateComponents(minute: startOffset)
            let endComponents = DateComponents(minute: endOffset)
            let startTime = calendar.date(byAdding: startComponents, to: now)!
            let endTime = calendar.date(byAdding: endComponents, to: now)!
            return Event(id: "\(startTime)-\(endComponents)", title: "Do some work", startDate: startTime, endDate: endTime, status: .accepted)
        }

        return NavigationStack {
            EventsView([event] + events)
        }
    }
}

struct SoonEvent_Previews: PreviewProvider {
    static var previews: some View {
        let calendar = Calendar.current
        let now = calendar.date(byAdding: DateComponents(second: 0), to: Date())!

        let startComponents = DateComponents(minute: 5)
        let endComponents = DateComponents(minute: 31)
        let startTime = calendar.date(byAdding: startComponents, to: now)!
        let endTime = calendar.date(byAdding: endComponents, to: now)!

        let event = Event(id: "\(startTime)-\(endComponents)", title: "Do some work", startDate: startTime, endDate: endTime, status: .accepted)

        VStack {
            SoonEventView(event)
        }
    }
}

struct VerySoonEvent_Previews: PreviewProvider {
    static var previews: some View {
        let calendar = Calendar.current
        let now = calendar.date(byAdding: DateComponents(second: 0), to: Date())!

        let eventSoon: () -> Event = {
            let startComponents = DateComponents(second: 30)
            let endComponents = DateComponents(minute: 31)
            let startTime = calendar.date(byAdding: startComponents, to: now)!
            let endTime = calendar.date(byAdding: endComponents, to: now)!
            
            return Event(id: "\(startTime)-\(endComponents)", title: "Do some work", startDate: startTime, endDate: endTime, status: .accepted)
        }
        
        let eventStarted: () -> Event = {
            let startComponents = DateComponents(second: -31)
            let endComponents = DateComponents(minute: 31)
            let startTime = calendar.date(byAdding: startComponents, to: now)!
            let endTime = calendar.date(byAdding: endComponents, to: now)!
            
            return Event(id: "\(startTime)-\(endComponents)", title: "Do some work", startDate: startTime, endDate: endTime, status: .accepted)
        }

        Group {
            SoonEventView(eventSoon()).previewDisplayName("Very Soon")
            SoonEventView(eventStarted()).previewDisplayName("Just Started")
        }
    }
}

struct Calendars_Previews: PreviewProvider {
    static var previews: some View {
        CalendarsView([
            EventController.SelectedCalendar(
                isSelected: true,
                title: "Selected Calendar",
                id: "apple:0",
                source: .apple
            ),
            EventController.SelectedCalendar(
                isSelected: false,
                title: "Ignored Calendar",
                id: "apple:1",
                source: .apple
            )
        ], linkStates: [.apple: .linked, .google: .notLinked], onToggle: { _ in })
    }
}
