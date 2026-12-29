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

    public init(
        healthChecker: RuntimeHealthChecker = RuntimeHealthChecker(),
        daemonGenerationID: String = "local"
    ) {
        self.healthChecker = healthChecker
        self.daemonGenerationID = daemonGenerationID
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

    /// iOS 26 AlarmKit assistant-owned alarm query boundary (Spec §8.2: kept strictly separate from system Clock alarms).
    public func queryAssistantAlarms(requestID: String, toolCallID: String) -> ExecutionReceipt {
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: "alarms.list",
            backend: .applePublicFramework,
            status: .unavailable,
            verificationStatus: .implemented,
            completeForScope: false,
            source: "AlarmKit",
            reason: "alarmkit_requires_ios26_app_context_and_vphone_verification",
            executionLocality: .localDevice
        )
    }
}
