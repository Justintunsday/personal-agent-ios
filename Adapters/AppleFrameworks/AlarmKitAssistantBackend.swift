import Foundation
import PersonalAgentContracts

#if PERSONAL_AGENT_IOS26 && canImport(AlarmKit) && canImport(SwiftUI) && os(iOS)
import AlarmKit
import SwiftUI
#endif

/// Tri-state + unavailable authorization view for iOS 26 AlarmKit (Spec §8.2).
public enum AssistantAlarmAuthState: String, Codable, Sendable, Equatable {
    case notDetermined = "not_determined"
    case authorized = "authorized"
    case denied = "denied"
    case unavailable = "unavailable"
}

/// Assistant-owned alarm record strictly distinct from system Clock alarms (Spec §8.2).
public struct AssistantAlarmRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let hour: Int?
    public let minute: Int?
    public let state: String
    public let enabled: Bool
    public let ownership: String

    public init(
        id: String,
        title: String,
        hour: Int? = nil,
        minute: Int? = nil,
        state: String,
        enabled: Bool,
        ownership: String = "assistant_alarmkit"
    ) {
        self.id = id
        self.title = title
        self.hour = hour
        self.minute = minute
        self.state = state
        self.enabled = enabled
        self.ownership = ownership
    }

    public var jsonObject: JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(id),
            "title": .string(title),
            "state": .string(state),
            "enabled": .bool(enabled),
            "ownership": .string(ownership)
        ]
        if let hour { obj["hour"] = .integer(Int64(hour)) }
        if let minute { obj["minute"] = .integer(Int64(minute)) }
        return .object(obj)
    }
}

/// Testable seam in front of iOS 26 `AlarmKit` (`AlarmKit.Alarm` has no public initializer).
public protocol AssistantAlarmBackend: Sendable {
    var backendSourceName: String { get }
    var isNativeIOS26AlarmKit: Bool { get }
    func authorizationState() async -> AssistantAlarmAuthState
    func requestAuthorization() async throws -> AssistantAlarmAuthState
    func listAlarms() async throws -> [AssistantAlarmRecord]
    func scheduleRelativeAlarm(id: UUID, hour: Int, minute: Int, title: String) async throws -> AssistantAlarmRecord
    func cancelAlarm(id: UUID) async throws
}

/// Fallback backend used on Linux hosts, macOS, and iOS < 26 where AlarmKit is absent.
public struct UnavailableAssistantAlarmBackend: AssistantAlarmBackend {
    public let reason: String

    public init(reason: String = "alarmkit_requires_ios26_runtime") {
        self.reason = reason
    }

    public var backendSourceName: String { "AlarmKit" }
    public var isNativeIOS26AlarmKit: Bool { false }

    public func authorizationState() async -> AssistantAlarmAuthState {
        .unavailable
    }

    public func requestAuthorization() async throws -> AssistantAlarmAuthState {
        .unavailable
    }

    public func listAlarms() async throws -> [AssistantAlarmRecord] {
        throw NSError(domain: "PersonalAgent.AlarmKit", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
    }

    public func scheduleRelativeAlarm(id: UUID, hour: Int, minute: Int, title: String) async throws -> AssistantAlarmRecord {
        throw NSError(domain: "PersonalAgent.AlarmKit", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
    }

    public func cancelAlarm(id: UUID) async throws {
        throw NSError(domain: "PersonalAgent.AlarmKit", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
    }
}

/// Deterministic in-memory AlarmKit seam for host unit/integration tests (strictly tagged HOST_TESTED).
public actor InMemoryAssistantAlarmBackend: AssistantAlarmBackend {
    public nonisolated var backendSourceName: String { "AlarmKitMock" }
    public nonisolated var isNativeIOS26AlarmKit: Bool { false }

    private var authState: AssistantAlarmAuthState
    private var records: [UUID: AssistantAlarmRecord] = [:]

    public init(authState: AssistantAlarmAuthState = .authorized, initialAlarms: [AssistantAlarmRecord] = []) {
        self.authState = authState
        for item in initialAlarms {
            if let uuid = UUID(uuidString: item.id) {
                self.records[uuid] = item
            }
        }
    }

    public func setAuthorizationState(_ state: AssistantAlarmAuthState) {
        self.authState = state
    }

    public func authorizationState() async -> AssistantAlarmAuthState {
        authState
    }

    public func requestAuthorization() async throws -> AssistantAlarmAuthState {
        if authState == .notDetermined {
            authState = .authorized
        }
        return authState
    }

    public func listAlarms() async throws -> [AssistantAlarmRecord] {
        guard authState == .authorized else {
            throw NSError(domain: "PersonalAgent.AlarmKitMock", code: 403, userInfo: [NSLocalizedDescriptionKey: "alarmkit_not_authorized"])
        }
        return records.values.sorted { $0.id < $1.id }
    }

    public func scheduleRelativeAlarm(id: UUID, hour: Int, minute: Int, title: String) async throws -> AssistantAlarmRecord {
        guard authState == .authorized else {
            throw NSError(domain: "PersonalAgent.AlarmKitMock", code: 403, userInfo: [NSLocalizedDescriptionKey: "alarmkit_not_authorized"])
        }
        let rec = AssistantAlarmRecord(
            id: id.uuidString,
            title: title,
            hour: hour,
            minute: minute,
            state: "scheduled",
            enabled: true
        )
        records[id] = rec
        return rec
    }

    public func cancelAlarm(id: UUID) async throws {
        guard authState == .authorized else {
            throw NSError(domain: "PersonalAgent.AlarmKitMock", code: 403, userInfo: [NSLocalizedDescriptionKey: "alarmkit_not_authorized"])
        }
        records.removeValue(forKey: id)
    }
}

#if PERSONAL_AGENT_IOS26 && canImport(AlarmKit) && canImport(SwiftUI) && os(iOS)
/// Shared AlarmKit metadata type used identically by BOTH `PersonalAgent.app` and `PersonalAgentWidgets.appex`.
@available(iOS 26.0, *)
public struct PersonalAgentAlarmMetadata: AlarmMetadata, Codable, Hashable, Sendable {
    public var label: String
    public var assistantScope: String

    public init(label: String, assistantScope: String = "personal-agent-assistant") {
        self.label = label
        self.assistantScope = assistantScope
    }
}

/// Real iOS 26 `AlarmKit` backend using `AlarmManager.shared` (Spec §8.2).
/// - Requires iOS 26.0+, `NSAlarmKitUsageDescription` in `PersonalAgent.app/Info.plist`, and user authorization.
/// - Manages ONLY assistant-owned alarms; never impersonates or mutates Apple system Clock alarms.
/// - Never caches stale authorization across Settings revocations.
@available(iOS 26.0, *)
public actor IOS26AlarmKitBackend: AssistantAlarmBackend {
    public nonisolated var backendSourceName: String { "AlarmKit" }
    public nonisolated var isNativeIOS26AlarmKit: Bool { true }

    /// Lightweight in-process label cache keyed by alarm UUID (since `AlarmKit.Alarm` does not expose custom metadata on readback).
    private var labelByID: [UUID: String] = [:]

    public init() {}

    public func authorizationState() async -> AssistantAlarmAuthState {
        switch AlarmManager.shared.authorizationState {
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .unavailable
        }
    }

    public func requestAuthorization() async throws -> AssistantAlarmAuthState {
        let state = try await AlarmManager.shared.requestAuthorization()
        switch state {
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .unavailable
        }
    }

    public func listAlarms() async throws -> [AssistantAlarmRecord] {
        let alarms = try AlarmManager.shared.alarms
        return alarms.map { alarm in
            var hour: Int?
            var minute: Int?
            if let schedule = alarm.schedule {
                switch schedule {
                case .relative(let relative):
                    hour = relative.time.hour
                    minute = relative.time.minute
                case .fixed(let fireDate):
                    let comps = Calendar.current.dateComponents([.hour, .minute], from: fireDate)
                    hour = comps.hour
                    minute = comps.minute
                @unknown default:
                    break
                }
            }
            let stateStr: String
            switch alarm.state {
            case .scheduled: stateStr = "scheduled"
            case .countdown: stateStr = "countdown"
            case .paused: stateStr = "paused"
            case .alerting: stateStr = "alerting"
            @unknown default: stateStr = "unknown"
            }
            return AssistantAlarmRecord(
                id: alarm.id.uuidString,
                title: labelByID[alarm.id] ?? "个人助手闹钟",
                hour: hour,
                minute: minute,
                state: stateStr,
                enabled: true
            )
        }
    }

    private nonisolated static func scheduleOnAlarmManager(
        id: UUID,
        hour: Int,
        minute: Int,
        title: String
    ) async throws -> (id: UUID, state: String) {
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: title))
        } else {
            alert = AlarmPresentation.Alert(
                title: LocalizedStringResource(stringLiteral: title),
                stopButton: AlarmButton(text: "停止", textColor: .white, systemImageName: "stop.circle.fill")
            )
        }
        let presentation = AlarmPresentation(alert: alert)
        let attributes = AlarmAttributes(
            presentation: presentation,
            metadata: PersonalAgentAlarmMetadata(label: title),
            tintColor: .indigo
        )
        let schedule = Alarm.Schedule.relative(
            .init(
                time: .init(hour: hour, minute: minute),
                repeats: .never
            )
        )
        let configuration = AlarmManager.AlarmConfiguration<PersonalAgentAlarmMetadata>.alarm(
            schedule: schedule,
            attributes: attributes,
            sound: .default
        )
        let scheduled = try await AlarmManager.shared.schedule(id: id, configuration: configuration)
        let stateStr: String
        switch scheduled.state {
        case .scheduled: stateStr = "scheduled"
        case .countdown: stateStr = "countdown"
        case .paused: stateStr = "paused"
        case .alerting: stateStr = "alerting"
        @unknown default: stateStr = "unknown"
        }
        return (scheduled.id, stateStr)
    }

    public func scheduleRelativeAlarm(id: UUID, hour: Int, minute: Int, title: String) async throws -> AssistantAlarmRecord {
        let scheduled = try await Self.scheduleOnAlarmManager(id: id, hour: hour, minute: minute, title: title)
        labelByID[scheduled.id] = title
        return AssistantAlarmRecord(
            id: scheduled.id.uuidString,
            title: title,
            hour: hour,
            minute: minute,
            state: scheduled.state,
            enabled: true
        )
    }

    public func cancelAlarm(id: UUID) async throws {
        try AlarmManager.shared.cancel(id: id)
        labelByID.removeValue(forKey: id)
    }
}
#endif

/// Factory selecting real iOS 26 `AlarmKit` when running on iOS 26+, or honest unavailable fallback otherwise.
public enum AssistantAlarmBackendFactory {
    public static func makeDefault() -> any AssistantAlarmBackend {
        #if PERSONAL_AGENT_IOS26 && canImport(AlarmKit) && canImport(SwiftUI) && os(iOS)
        if #available(iOS 26.0, *) {
            return IOS26AlarmKitBackend()
        }
        #endif
        return UnavailableAssistantAlarmBackend()
    }
}
