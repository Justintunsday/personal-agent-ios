import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
#if canImport(EventKit)
import EventKit
#endif

/// Native Apple public frameworks & local system readout adapter (Spec §8.1, §8.2).
/// Explicitly distinguishes host non-iOS readouts, unauthorized App-context frameworks (EventKit/AlarmKit),
/// and verified device queries — never pretending daemon processes automatically inherit UI App TCC grants.
public struct AppleFrameworksAdapter: Sendable {
    public let healthChecker: RuntimeHealthChecker
    public let daemonGenerationID: String
    public let alarmBackend: any AssistantAlarmBackend

    public init(
        healthChecker: RuntimeHealthChecker = RuntimeHealthChecker(),
        daemonGenerationID: String = "local",
        alarmBackend: any AssistantAlarmBackend = AssistantAlarmBackendFactory.makeDefault()
    ) {
        self.healthChecker = healthChecker
        self.daemonGenerationID = daemonGenerationID
        self.alarmBackend = alarmBackend
    }

    /// First real verifiable local query (Spec §26 Phase 1 Scenario 1: "这台手机的系统版本是多少？").
    public func readDeviceInfo(requestID: String, toolCallID: String) -> ExecutionReceipt {
        let snapshot = healthChecker.captureSnapshot(
            daemonGenerationID: daemonGenerationID,
            ipcTransport: "local",
            ipcHealthy: true
        )
        let isIOS = snapshot.deviceKind == .vphone || snapshot.deviceKind == .physicalIPhone || snapshot.deviceKind == .iosSimulator
        let payload: [String: JSONValue] = [
            "ios_version": .string(snapshot.iosVersion),
            "ios_build": .string(snapshot.iosBuild),
            "hardware_model": .string(snapshot.hardwareModel),
            "device_kind": .string(snapshot.deviceKind.rawValue),
            "bootstrap_type": .string(snapshot.bootstrapType.rawValue),
            "bootstrap_root": snapshot.bootstrapRoot.map { .string($0) } ?? .null,
            "debian_architecture": .string(snapshot.debianArchitecture),
            "execution_uid": .integer(Int64(snapshot.executionUID)),
            "execution_user": .string(snapshot.executionUser),
            "is_root": .bool(snapshot.isRoot)
        ]

        let verification: VerificationStatus
        if snapshot.deviceKind == .vphone {
            verification = .vphoneVerified
        } else if snapshot.deviceKind == .physicalIPhone {
            verification = .deviceVerified
        } else {
            verification = .hostTested
        }

        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "device.info",
            backend: .localCore,
            status: .verified,
            verificationStatus: verification,
            completeForScope: isIOS,
            source: isIOS ? "SystemVersion.plist+sysctl+PlatformRuntime" : "HostPlatformRuntime",
            reason: isIOS ? nil : "non_ios_host_environment",
            payload: payload,
            observedAt: snapshot.observedAt,
            executionLocality: .localDevice
        )
    }

    /// EventKit Calendar read query (Spec §8.2). Fails closed if TCC permission is not granted in current process context.
    public func queryCalendarEvents(
        start: Date,
        end: Date,
        requestID: String,
        toolCallID: String
    ) -> ExecutionReceipt {
        #if canImport(EventKit) && (os(iOS) || os(macOS))
        let status = EKEventStore.authorizationStatus(for: .event)
        let isAuthorized: Bool
        if #available(iOS 17.0, macOS 14.0, *) {
            isAuthorized = (status == .fullAccess || status == .authorized)
        } else {
            isAuthorized = (status == .authorized)
        }
        guard isAuthorized else {
            return ExecutionReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: "calendar.events",
                backend: .applePublicFramework,
                status: .unavailable,
                verificationStatus: .unavailable,
                completeForScope: false,
                source: "EventKit",
                reason: "eventkit_calendar_not_authorized_in_current_context",
                executionLocality: .localDevice
            )
        }
        let store = EKEventStore()
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate)
        let formatter = ISO8601DateFormatter()
        let serialized: [JSONValue] = events.prefix(100).map { ev in
            .object([
                "event_id": .string(ev.eventIdentifier ?? ""),
                "title": .string(ev.title ?? ""),
                "calendar": .string(ev.calendar.title),
                "start": .string(formatter.string(from: ev.startDate)),
                "end": .string(formatter.string(from: ev.endDate)),
                "is_all_day": .bool(ev.isAllDay)
            ])
        }
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "calendar.events",
            backend: .applePublicFramework,
            status: .verified,
            verificationStatus: .implemented,
            completeForScope: events.count <= 100,
            source: "EventKit",
            payload: [
                "count": .integer(Int64(events.count)),
                "events": .array(serialized)
            ],
            executionLocality: .localDevice
        )
        #else
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "calendar.events",
            backend: .applePublicFramework,
            status: .unavailable,
            verificationStatus: .unavailable,
            completeForScope: false,
            source: "EventKit",
            reason: "eventkit_unavailable_on_current_platform",
            executionLocality: .localDevice
        )
        #endif
    }

    /// EventKit Reminders query (Spec §8.2 — notes historical ReminderKit fallback requirement on iOS 16.1.1).
    public func queryReminders(requestID: String, toolCallID: String) -> ExecutionReceipt {
        #if canImport(EventKit) && (os(iOS) || os(macOS))
        let status = EKEventStore.authorizationStatus(for: .reminder)
        let isAuthorized: Bool
        if #available(iOS 17.0, macOS 14.0, *) {
            isAuthorized = (status == .fullAccess || status == .authorized)
        } else {
            isAuthorized = (status == .authorized)
        }
        guard isAuthorized else {
            return ExecutionReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: "reminders.list",
                backend: .applePublicFramework,
                status: .unavailable,
                verificationStatus: .unavailable,
                completeForScope: false,
                source: "EventKit",
                reason: "eventkit_reminders_not_authorized_in_current_context",
                executionLocality: .localDevice
            )
        }
        let store = EKEventStore()
        let lists = store.calendars(for: .reminder).map { cal in
            JSONValue.object([
                "list_id": .string(cal.calendarIdentifier),
                "title": .string(cal.title)
            ])
        }
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "reminders.list",
            backend: .applePublicFramework,
            status: lists.isEmpty ? .partial : .verified,
            verificationStatus: .implemented,
            completeForScope: !lists.isEmpty,
            source: "EventKit",
            reason: lists.isEmpty ? "zero_lists_check_reminderkit_fallback" : nil,
            payload: ["lists": .array(lists)],
            executionLocality: .localDevice
        )
        #else
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "reminders.list",
            backend: .applePublicFramework,
            status: .unavailable,
            verificationStatus: .unavailable,
            completeForScope: false,
            source: "EventKit",
            reason: "eventkit_unavailable_on_current_platform",
            executionLocality: .localDevice
        )
        #endif
    }

    /// EventKit calendar list query (Spec §8.2, Phase 2).
    public func listCalendars(requestID: String, toolCallID: String) -> ExecutionReceipt {
        #if canImport(EventKit) && (os(iOS) || os(macOS))
        let status = EKEventStore.authorizationStatus(for: .event)
        let isAuthorized: Bool
        if #available(iOS 17.0, macOS 14.0, *) {
            isAuthorized = (status == .fullAccess || status == .authorized)
        } else {
            isAuthorized = (status == .authorized)
        }
        guard isAuthorized else {
            return unavailableAppleReceipt(operation: "calendar.list", source: "EventKit", reason: "eventkit_calendar_not_authorized_in_current_context", requestID: requestID, toolCallID: toolCallID)
        }
        let store = EKEventStore()
        let calendars = store.calendars(for: .event).map { cal in
            JSONValue.object([
                "calendar_id": .string(cal.calendarIdentifier),
                "title": .string(cal.title),
                "allows_modifications": .bool(cal.allowsContentModifications)
            ])
        }
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "calendar.list",
            backend: .applePublicFramework,
            status: .verified,
            verificationStatus: .implemented,
            completeForScope: true,
            source: "EventKit",
            payload: ["count": .integer(Int64(calendars.count)), "calendars": .array(calendars)],
            executionLocality: .localDevice
        )
        #else
        return unavailableAppleReceipt(operation: "calendar.list", source: "EventKit", reason: "eventkit_unavailable_on_current_platform", requestID: requestID, toolCallID: toolCallID)
        #endif
    }

    /// EventKit Calendar write operations (P2 sensitive, Spec §8.2, Phase 2).
    public func mutateCalendar(operation: String, parameters: [String: JSONValue], requestID: String, toolCallID: String) -> ExecutionReceipt {
        #if canImport(EventKit) && (os(iOS) || os(macOS))
        let status = EKEventStore.authorizationStatus(for: .event)
        let isAuthorized: Bool
        if #available(iOS 17.0, macOS 14.0, *) {
            isAuthorized = (status == .fullAccess || status == .writeOnly || status == .authorized)
        } else {
            isAuthorized = (status == .authorized)
        }
        guard isAuthorized else {
            return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_calendar_write_not_authorized", requestID: requestID, toolCallID: toolCallID)
        }
        let store = EKEventStore()
        if operation == "calendar.event_create" {
            guard let calID = parameters["calendar_id"]?.stringValue,
                  let calendar = store.calendar(withIdentifier: calID),
                  let title = parameters["title"]?.stringValue,
                  let startStr = parameters["start"]?.stringValue,
                  let endStr = parameters["end"]?.stringValue else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "calendar_not_found_or_invalid_params", requestID: requestID, toolCallID: toolCallID)
            }
            let fmt = ISO8601DateFormatter()
            guard let start = fmt.date(from: startStr), let end = fmt.date(from: endStr) else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "invalid_iso8601_event_dates", requestID: requestID, toolCallID: toolCallID)
            }
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = title
            event.startDate = start
            event.endDate = end
            event.notes = parameters["notes"]?.stringValue
            do {
                try store.save(event, span: .thisEvent, commit: true)
                let readback = store.event(withIdentifier: event.eventIdentifier ?? "")
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: operation,
                    backend: .applePublicFramework,
                    status: readback != nil ? .verified : .partial,
                    verificationStatus: .implemented,
                    completeForScope: readback != nil,
                    source: "EventKit",
                    readbackValue: readback.map { .string($0.eventIdentifier ?? "") },
                    payload: [
                        "event_id": .string(event.eventIdentifier ?? ""),
                        "calendar_id": .string(calID),
                        "title": .string(title)
                    ],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_save_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
            }
        } else if operation == "calendar.event_delete" {
            guard let eventID = parameters["event_id"]?.stringValue,
                  let event = store.event(withIdentifier: eventID) else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "event_not_found", requestID: requestID, toolCallID: toolCallID)
            }
            do {
                try store.remove(event, span: .thisEvent, commit: true)
                let stillExists = store.event(withIdentifier: eventID) != nil
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: operation,
                    backend: .applePublicFramework,
                    status: !stillExists ? .verified : .partial,
                    verificationStatus: .implemented,
                    completeForScope: !stillExists,
                    source: "EventKit",
                    readbackValue: .bool(!stillExists),
                    payload: ["event_id": .string(eventID), "deleted": .bool(!stillExists)],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_remove_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
            }
        }
        return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "unsupported_calendar_mutation", requestID: requestID, toolCallID: toolCallID)
        #else
        return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_unavailable_on_current_platform", requestID: requestID, toolCallID: toolCallID)
        #endif
    }

    /// EventKit Reminders mutations (P2 sensitive, Spec §8.2, Phase 2).
    public func mutateReminder(operation: String, parameters: [String: JSONValue], requestID: String, toolCallID: String) -> ExecutionReceipt {
        #if canImport(EventKit) && (os(iOS) || os(macOS))
        let status = EKEventStore.authorizationStatus(for: .reminder)
        let isAuthorized: Bool
        if #available(iOS 17.0, macOS 14.0, *) {
            isAuthorized = (status == .fullAccess || status == .authorized)
        } else {
            isAuthorized = (status == .authorized)
        }
        guard isAuthorized else {
            return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_reminders_not_authorized", requestID: requestID, toolCallID: toolCallID)
        }
        let store = EKEventStore()
        switch operation {
        case "reminders.create":
            guard let listID = parameters["list_id"]?.stringValue,
                  let list = store.calendar(withIdentifier: listID),
                  let title = parameters["title"]?.stringValue else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "reminder_list_not_found", requestID: requestID, toolCallID: toolCallID)
            }
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = list
            reminder.title = title
            do {
                try store.save(reminder, commit: true)
                let remID = reminder.calendarItemIdentifier
                let readback = store.calendarItem(withIdentifier: remID) as? EKReminder
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: operation,
                    backend: .applePublicFramework,
                    status: readback != nil ? .verified : .partial,
                    verificationStatus: .implemented,
                    completeForScope: readback != nil,
                    source: "EventKit",
                    readbackValue: .string(remID),
                    payload: ["reminder_id": .string(remID), "list_id": .string(listID), "title": .string(title)],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_reminder_save_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
            }
        case "reminders.update":
            guard let remID = parameters["reminder_id"]?.stringValue,
                  let title = parameters["title"]?.stringValue,
                  let reminder = store.calendarItem(withIdentifier: remID) as? EKReminder else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "reminder_not_found", requestID: requestID, toolCallID: toolCallID)
            }
            let oldTitle = reminder.title ?? ""
            reminder.title = title
            do {
                try store.save(reminder, commit: true)
                let readback = (store.calendarItem(withIdentifier: remID) as? EKReminder)?.title
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: operation,
                    backend: .applePublicFramework,
                    status: readback == title ? .verified : .partial,
                    verificationStatus: .implemented,
                    completeForScope: readback == title,
                    source: "EventKit",
                    beforeValue: .string(oldTitle),
                    requestedValue: .string(title),
                    readbackValue: readback.map { .string($0) },
                    payload: ["reminder_id": .string(remID), "title": .string(title)],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_reminder_update_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
            }
        case "reminders.complete":
            guard let remID = parameters["reminder_id"]?.stringValue,
                  let reminder = store.calendarItem(withIdentifier: remID) as? EKReminder else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "reminder_not_found", requestID: requestID, toolCallID: toolCallID)
            }
            reminder.isCompleted = true
            do {
                try store.save(reminder, commit: true)
                let completed = (store.calendarItem(withIdentifier: remID) as? EKReminder)?.isCompleted ?? false
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: operation,
                    backend: .applePublicFramework,
                    status: completed ? .verified : .partial,
                    verificationStatus: .implemented,
                    completeForScope: completed,
                    source: "EventKit",
                    readbackValue: .bool(completed),
                    payload: ["reminder_id": .string(remID), "completed": .bool(completed)],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_reminder_complete_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
            }
        case "reminders.delete":
            guard let remID = parameters["reminder_id"]?.stringValue,
                  let reminder = store.calendarItem(withIdentifier: remID) as? EKReminder else {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "reminder_not_found", requestID: requestID, toolCallID: toolCallID)
            }
            do {
                try store.remove(reminder, commit: true)
                let deleted = store.calendarItem(withIdentifier: remID) == nil
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: operation,
                    backend: .applePublicFramework,
                    status: deleted ? .verified : .partial,
                    verificationStatus: .implemented,
                    completeForScope: deleted,
                    source: "EventKit",
                    readbackValue: .bool(deleted),
                    payload: ["reminder_id": .string(remID), "deleted": .bool(deleted)],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_reminder_delete_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
            }
        default:
            return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "unsupported_reminder_mutation", requestID: requestID, toolCallID: toolCallID)
        }
        #else
        return unavailableAppleReceipt(operation: operation, source: "EventKit", reason: "eventkit_unavailable_on_current_platform", requestID: requestID, toolCallID: toolCallID)
        #endif
    }

    /// iOS 26 AlarmKit assistant-owned alarm query (Spec §8.2: kept strictly separate from system Clock alarms).
    public func queryAssistantAlarms(requestID: String, toolCallID: String) async -> ExecutionReceipt {
        let auth = await alarmBackend.authorizationState()
        switch auth {
        case .unavailable:
            return unavailableAppleReceipt(
                operation: "alarms.list",
                source: alarmBackend.backendSourceName,
                reason: "alarmkit_requires_ios26_app_context_and_vphone_verification",
                requestID: requestID,
                toolCallID: toolCallID
            )
        case .notDetermined:
            return unavailableAppleReceipt(
                operation: "alarms.list",
                source: alarmBackend.backendSourceName,
                reason: "alarmkit_authorization_not_determined_open_app",
                requestID: requestID,
                toolCallID: toolCallID
            )
        case .denied:
            return unavailableAppleReceipt(
                operation: "alarms.list",
                source: alarmBackend.backendSourceName,
                reason: "alarmkit_authorization_denied",
                requestID: requestID,
                toolCallID: toolCallID
            )
        case .authorized:
            do {
                let items = try await alarmBackend.listAlarms()
                let verification: VerificationStatus = alarmBackend.isNativeIOS26AlarmKit ? .implemented : .hostTested
                return ExecutionReceipt(
                    toolCallID: toolCallID,
                    requestID: requestID,
                    operation: "alarms.list",
                    backend: .applePublicFramework,
                    status: .verified,
                    verificationStatus: verification,
                    completeForScope: true,
                    source: alarmBackend.backendSourceName,
                    payload: [
                        "ownership": .string("assistant_alarmkit"),
                        "count": .integer(Int64(items.count)),
                        "alarms": .array(items.map(\.jsonObject))
                    ],
                    executionLocality: .localDevice
                )
            } catch {
                return unavailableAppleReceipt(
                    operation: "alarms.list",
                    source: alarmBackend.backendSourceName,
                    reason: "alarmkit_list_failed: \(error.localizedDescription)",
                    requestID: requestID,
                    toolCallID: toolCallID
                )
            }
        }
    }

    /// iOS 26 AlarmKit assistant-owned alarm mutation with mandatory independent readback (Spec §8.2, §15).
    /// Strictly manages assistant-owned alarms; NEVER claims to mutate Apple system Clock alarms.
    public func mutateAssistantAlarm(
        operation: String,
        parameters: [String: JSONValue] = [:],
        requestID: String,
        toolCallID: String
    ) async -> ExecutionReceipt {
        let auth = await alarmBackend.authorizationState()
        switch auth {
        case .unavailable:
            return unavailableAppleReceipt(
                operation: operation,
                source: alarmBackend.backendSourceName,
                reason: "alarmkit_requires_ios26_app_context_and_vphone_verification",
                requestID: requestID,
                toolCallID: toolCallID
            )
        case .notDetermined:
            return unavailableAppleReceipt(
                operation: operation,
                source: alarmBackend.backendSourceName,
                reason: "alarmkit_authorization_not_determined_open_app",
                requestID: requestID,
                toolCallID: toolCallID
            )
        case .denied:
            return unavailableAppleReceipt(
                operation: operation,
                source: alarmBackend.backendSourceName,
                reason: "alarmkit_authorization_denied",
                requestID: requestID,
                toolCallID: toolCallID
            )
        case .authorized:
            let verification: VerificationStatus = alarmBackend.isNativeIOS26AlarmKit ? .implemented : .hostTested
            switch operation {
            case "alarms.create":
                guard let hour = parameters["hour"]?.intValue, (0...23).contains(hour),
                      let minute = parameters["minute"]?.intValue, (0...59).contains(minute) else {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "invalid_alarm_time", requestID: requestID, toolCallID: toolCallID)
                }
                let title = parameters["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "个人助手闹钟"
                let newID = UUID()
                do {
                    let created = try await alarmBackend.scheduleRelativeAlarm(id: newID, hour: hour, minute: minute, title: title)
                    // Mandatory independent readback verification (Spec §15)
                    let readbackList = try await alarmBackend.listAlarms()
                    let verifiedMatch = readbackList.first { $0.id == created.id }
                    let readbackOK = verifiedMatch != nil
                    return ExecutionReceipt(
                        toolCallID: toolCallID,
                        requestID: requestID,
                        operation: operation,
                        backend: .applePublicFramework,
                        status: readbackOK ? .verified : .partial,
                        verificationStatus: readbackOK ? verification : .partial,
                        completeForScope: readbackOK,
                        source: alarmBackend.backendSourceName,
                        reason: readbackOK ? nil : "alarmkit_create_readback_missing",
                        readbackValue: verifiedMatch?.jsonObject,
                        payload: [
                            "ownership": .string("assistant_alarmkit"),
                            "alarm_id": .string(created.id),
                            "title": .string(created.title),
                            "hour": .integer(Int64(hour)),
                            "minute": .integer(Int64(minute))
                        ],
                        executionLocality: .localDevice
                    )
                } catch {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "alarmkit_create_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
                }

            case "alarms.update":
                guard let rawID = parameters["alarm_id"]?.stringValue, let uuid = UUID(uuidString: rawID),
                      let hour = parameters["hour"]?.intValue, (0...23).contains(hour),
                      let minute = parameters["minute"]?.intValue, (0...59).contains(minute) else {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "invalid_alarm_update_params", requestID: requestID, toolCallID: toolCallID)
                }
                let title = parameters["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "个人助手闹钟"
                do {
                    // Best-effort cancel prior schedule on the same UUID before re-scheduling cleanly
                    try? await alarmBackend.cancelAlarm(id: uuid)
                    let updated = try await alarmBackend.scheduleRelativeAlarm(id: uuid, hour: hour, minute: minute, title: title)
                    let readbackList = try await alarmBackend.listAlarms()
                    let verifiedMatch = readbackList.first { $0.id == updated.id }
                    let readbackOK = verifiedMatch != nil
                    return ExecutionReceipt(
                        toolCallID: toolCallID,
                        requestID: requestID,
                        operation: operation,
                        backend: .applePublicFramework,
                        status: readbackOK ? .verified : .partial,
                        verificationStatus: readbackOK ? verification : .partial,
                        completeForScope: readbackOK,
                        source: alarmBackend.backendSourceName,
                        reason: readbackOK ? nil : "alarmkit_update_readback_missing",
                        readbackValue: verifiedMatch?.jsonObject,
                        payload: [
                            "ownership": .string("assistant_alarmkit"),
                            "alarm_id": .string(updated.id),
                            "title": .string(updated.title),
                            "hour": .integer(Int64(hour)),
                            "minute": .integer(Int64(minute))
                        ],
                        executionLocality: .localDevice
                    )
                } catch {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "alarmkit_update_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
                }

            case "alarms.set_enabled":
                guard let rawID = parameters["alarm_id"]?.stringValue, let uuid = UUID(uuidString: rawID),
                      let enabled = parameters["enabled"]?.boolValue else {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "invalid_alarm_set_enabled_params", requestID: requestID, toolCallID: toolCallID)
                }
                if !enabled {
                    do {
                        try await alarmBackend.cancelAlarm(id: uuid)
                        let remaining = try await alarmBackend.listAlarms()
                        let removed = !remaining.contains { $0.id == uuid.uuidString }
                        return ExecutionReceipt(
                            toolCallID: toolCallID,
                            requestID: requestID,
                            operation: operation,
                            backend: .applePublicFramework,
                            status: removed ? .verified : .partial,
                            verificationStatus: removed ? verification : .partial,
                            completeForScope: removed,
                            source: alarmBackend.backendSourceName,
                            reason: removed ? nil : "alarmkit_disable_readback_still_present",
                            readbackValue: .bool(false),
                            payload: [
                                "ownership": .string("assistant_alarmkit"),
                                "alarm_id": .string(uuid.uuidString),
                                "enabled": .bool(false)
                            ],
                            executionLocality: .localDevice
                        )
                    } catch {
                        return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "alarmkit_disable_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
                    }
                } else {
                    // AlarmKit has no unscheduled-toggle state; enabling requires schedule parameters or an already-active alarm.
                    do {
                        let existing = try await alarmBackend.listAlarms()
                        if let found = existing.first(where: { $0.id == uuid.uuidString }) {
                            return ExecutionReceipt(
                                toolCallID: toolCallID,
                                requestID: requestID,
                                operation: operation,
                                backend: .applePublicFramework,
                                status: .verified,
                                verificationStatus: verification,
                                completeForScope: true,
                                source: alarmBackend.backendSourceName,
                                readbackValue: .bool(true),
                                payload: [
                                    "ownership": .string("assistant_alarmkit"),
                                    "alarm_id": .string(found.id),
                                    "enabled": .bool(true)
                                ],
                                executionLocality: .localDevice
                            )
                        }
                        return unavailableAppleReceipt(
                            operation: operation,
                            source: alarmBackend.backendSourceName,
                            reason: "alarmkit_reenable_requires_reschedule_with_time",
                            requestID: requestID,
                            toolCallID: toolCallID
                        )
                    } catch {
                        return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "alarmkit_enable_check_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
                    }
                }

            case "alarms.delete":
                guard let rawID = parameters["alarm_id"]?.stringValue, let uuid = UUID(uuidString: rawID) else {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "invalid_alarm_id_uuid", requestID: requestID, toolCallID: toolCallID)
                }
                do {
                    try await alarmBackend.cancelAlarm(id: uuid)
                    let remaining = try await alarmBackend.listAlarms()
                    let deleted = !remaining.contains { $0.id == uuid.uuidString }
                    return ExecutionReceipt(
                        toolCallID: toolCallID,
                        requestID: requestID,
                        operation: operation,
                        backend: .applePublicFramework,
                        status: deleted ? .verified : .partial,
                        verificationStatus: deleted ? verification : .partial,
                        completeForScope: deleted,
                        source: alarmBackend.backendSourceName,
                        reason: deleted ? nil : "alarmkit_delete_readback_still_present",
                        readbackValue: .bool(deleted),
                        payload: [
                            "ownership": .string("assistant_alarmkit"),
                            "alarm_id": .string(uuid.uuidString),
                            "deleted": .bool(deleted)
                        ],
                        executionLocality: .localDevice
                    )
                } catch {
                    return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "alarmkit_delete_failed: \(error.localizedDescription)", requestID: requestID, toolCallID: toolCallID)
                }

            default:
                return unavailableAppleReceipt(operation: operation, source: alarmBackend.backendSourceName, reason: "unsupported_alarm_mutation", requestID: requestID, toolCallID: toolCallID)
            }
        }
    }

    private func unavailableAppleReceipt(operation: String, source: String, reason: String, requestID: String, toolCallID: String) -> ExecutionReceipt {
        ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: operation,
            backend: .applePublicFramework,
            status: .unavailable,
            verificationStatus: .unavailable,
            completeForScope: false,
            source: source,
            reason: reason,
            executionLocality: .localDevice
        )
    }
}
