import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentWidgetShared

/// Unit tests covering the iOS 26 native AlarmKit adapter seam and lock-screen-safe Widget/Live Activity snapshot store.
/// Strictly HOST_TESTED on Linux/macOS — real iOS 26 AlarmKit firing & WidgetKit rendering require vPhone/device verification.
final class IOS26NativeCapabilitiesTests: XCTestCase {

    func testAlarmKitAdapterEnforcesTriStateAuthorizationAndReadbackVerification() async throws {
        let mockBackend = InMemoryAssistantAlarmBackend(authState: .notDetermined)
        let adapter = AppleFrameworksAdapter(alarmBackend: mockBackend)

        // 1. notDetermined -> fail closed honestly without hanging
        let notDet = await adapter.queryAssistantAlarms(requestID: "req-ak-1", toolCallID: "tc-ak-1")
        XCTAssertEqual(notDet.status, .unavailable)
        XCTAssertEqual(notDet.reason, "alarmkit_authorization_not_determined_open_app")

        // 2. denied -> fail closed honestly
        await mockBackend.setAuthorizationState(.denied)
        let denied = await adapter.mutateAssistantAlarm(
            operation: "alarms.create",
            parameters: ["hour": .integer(7), "minute": .integer(30), "title": .string("早起会议")],
            requestID: "req-ak-2",
            toolCallID: "tc-ak-2"
        )
        XCTAssertEqual(denied.status, .unavailable)
        XCTAssertEqual(denied.reason, "alarmkit_authorization_denied")

        // 3. authorized -> create + independent readback + list + update + disable + delete
        await mockBackend.setAuthorizationState(.authorized)
        let created = await adapter.mutateAssistantAlarm(
            operation: "alarms.create",
            parameters: ["hour": .integer(7), "minute": .integer(30), "title": .string("早起会议")],
            requestID: "req-ak-3",
            toolCallID: "tc-ak-3"
        )
        XCTAssertEqual(created.status, .verified)
        XCTAssertEqual(created.verificationStatus, .hostTested)
        XCTAssertEqual(created.payload["ownership"]?.stringValue, "assistant_alarmkit")
        guard let alarmID = created.payload["alarm_id"]?.stringValue else {
            XCTFail("Expected created alarm_id")
            return
        }
        XCTAssertNotNil(UUID(uuidString: alarmID))
        XCTAssertNotNil(created.readbackValue, "Create MUST perform independent readback")

        let listed = await adapter.queryAssistantAlarms(requestID: "req-ak-4", toolCallID: "tc-ak-4")
        XCTAssertEqual(listed.status, .verified)
        XCTAssertEqual(listed.payload["count"]?.intValue, 1)

        // Update time on same UUID + independent readback
        let updated = await adapter.mutateAssistantAlarm(
            operation: "alarms.update",
            parameters: [
                "alarm_id": .string(alarmID),
                "hour": .integer(8),
                "minute": .integer(15),
                "title": .string("推迟后的会议")
            ],
            requestID: "req-ak-5",
            toolCallID: "tc-ak-5"
        )
        XCTAssertEqual(updated.status, .verified)
        XCTAssertEqual(updated.payload["hour"]?.intValue, 8)
        XCTAssertEqual(updated.payload["minute"]?.intValue, 15)

        // Disable alarm (cancels active schedule & verifies absence via readback)
        let disabled = await adapter.mutateAssistantAlarm(
            operation: "alarms.set_enabled",
            parameters: ["alarm_id": .string(alarmID), "enabled": .bool(false)],
            requestID: "req-ak-6",
            toolCallID: "tc-ak-6"
        )
        XCTAssertEqual(disabled.status, .verified)
        XCTAssertEqual(disabled.readbackValue, .bool(false))

        // Attempting to re-enable a cancelled AlarmKit alarm without time must honestly explain reschedule required
        let reenableMissing = await adapter.mutateAssistantAlarm(
            operation: "alarms.set_enabled",
            parameters: ["alarm_id": .string(alarmID), "enabled": .bool(true)],
            requestID: "req-ak-7",
            toolCallID: "tc-ak-7"
        )
        XCTAssertEqual(reenableMissing.status, .unavailable)
        XCTAssertEqual(reenableMissing.reason, "alarmkit_reenable_requires_reschedule_with_time")

        // Delete on newly created alarm
        let created2 = await adapter.mutateAssistantAlarm(
            operation: "alarms.create",
            parameters: ["hour": .integer(9), "minute": .integer(0), "title": .string("吃药提醒")],
            requestID: "req-ak-8",
            toolCallID: "tc-ak-8"
        )
        let id2 = try XCTUnwrap(created2.payload["alarm_id"]?.stringValue)
        let deleted = await adapter.mutateAssistantAlarm(
            operation: "alarms.delete",
            parameters: ["alarm_id": .string(id2)],
            requestID: "req-ak-9",
            toolCallID: "tc-ak-9"
        )
        XCTAssertEqual(deleted.status, .verified)
        XCTAssertEqual(deleted.readbackValue, .bool(true))

        let emptyList = await adapter.queryAssistantAlarms(requestID: "req-ak-10", toolCallID: "tc-ak-10")
        XCTAssertEqual(emptyList.payload["count"]?.intValue, 0)
    }

    func testDefaultNonIOS26AlarmBackendFailsClosedHonestly() async {
        let adapter = AppleFrameworksAdapter()
        let res = await adapter.queryAssistantAlarms(requestID: "req-host-ak", toolCallID: "tc-host-ak")
        XCTAssertEqual(res.status, .unavailable)
        XCTAssertEqual(res.source, "AlarmKit")
    }

    func testWidgetSnapshotSanitizesSecretsAndPersistsAtomically() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-widget-snap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. Secret-bearing text MUST be scrubbed before entering lock-screen/widget surfaces
        let leaked = PersonalAgentWidgetSnapshot(
            activeTaskCount: 2,
            pendingApprovalCount: 1,
            waitingDotTaskCount: 1,
            primaryTaskState: "AwaitingApproval",
            lockScreenSafeText: "Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig 机密内容"
        )
        XCTAssertFalse(leaked.lockScreenSafeText.contains("Bearer"))
        XCTAssertFalse(leaked.lockScreenSafeText.contains("eyJ"))
        XCTAssertEqual(leaked.lockScreenSafeText, "个人助手：有状态更新，请解锁查看")

        // 2. Snapshot derived from tasks + approvals contains ONLY aggregate lock-screen-safe text (never raw private task titles)
        let privateTask = TaskRecord(
            id: "t-priv",
            conversationID: "c-priv",
            initiatingMessageID: "m-priv",
            idempotencyKey: "k-priv",
            title: "查询我的私人医疗报告与银行卡密码",
            goal: "查询我的私人医疗报告",
            state: .waitingExternal,
            executor: .dot
        )
        let approval = ApprovalRequestRecord(
            id: "appr-priv",
            taskID: "t-priv",
            conversationID: "c-priv",
            operation: "reminders.create",
            targetResource: "reminder_list:default",
            normalizedParamsJSON: "{}",
            riskLevel: .p2Sensitive,
            title: "记录私人诊断结果",
            impactDescription: "写入提醒事项",
            expiresAt: Date().addingTimeInterval(120)
        )
        let snap = PersonalAgentWidgetSnapshot.from(tasks: [privateTask], pendingApprovals: [approval])
        XCTAssertEqual(snap.activeTaskCount, 1)
        XCTAssertEqual(snap.pendingApprovalCount, 1)
        XCTAssertEqual(snap.waitingDotTaskCount, 1)
        XCTAssertFalse(snap.lockScreenSafeText.contains("医疗"))
        XCTAssertFalse(snap.lockScreenSafeText.contains("银行卡"))
        XCTAssertFalse(snap.lockScreenSafeText.contains("诊断"))

        try PersonalAgentWidgetSnapshotStore.save(snap, in: tmp)
        let loaded = PersonalAgentWidgetSnapshotStore.load(in: tmp)
        XCTAssertEqual(loaded.activeTaskCount, snap.activeTaskCount)
        XCTAssertEqual(loaded.pendingApprovalCount, snap.pendingApprovalCount)
        XCTAssertEqual(loaded.lockScreenSafeText, snap.lockScreenSafeText)
    }
}
