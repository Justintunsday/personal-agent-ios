#if canImport(WidgetKit) && canImport(SwiftUI) && os(iOS)
import WidgetKit
import SwiftUI
import PersonalAgentWidgetShared
import PersonalAgentAdapters

#if canImport(ActivityKit)
import ActivityKit
#endif

#if PERSONAL_AGENT_IOS26 && canImport(AlarmKit)
import AlarmKit
#endif

@main
enum PersonalAgentWidgetEntrypoint {
    static func main() {
        #if PERSONAL_AGENT_IOS26 && canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            PersonalAgentIOS26WidgetBundle.main()
            return
        }
        #endif
        PersonalAgentLegacyWidgetBundle.main()
    }
}

struct PersonalAgentLegacyWidgetBundle: WidgetBundle {
    @WidgetBundleBuilder
    var body: some Widget {
        PersonalAgentStatusWidget()
        #if canImport(ActivityKit)
        PersonalAgentTaskLiveActivity()
        #endif
    }
}

#if PERSONAL_AGENT_IOS26 && canImport(AlarmKit)
@available(iOS 26.0, *)
struct PersonalAgentIOS26WidgetBundle: WidgetBundle {
    @WidgetBundleBuilder
    var body: some Widget {
        PersonalAgentStatusWidget()
        #if canImport(ActivityKit)
        PersonalAgentTaskLiveActivity()
        #endif
        PersonalAgentAlarmLiveActivity()
    }
}
#endif

// MARK: - 1. Home Screen & Lock Screen Status Widget (Privacy-Redacted, Spec §19.4, §22)

struct PersonalAgentStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: PersonalAgentWidgetSnapshot
}

struct PersonalAgentStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> PersonalAgentStatusEntry {
        PersonalAgentStatusEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (PersonalAgentStatusEntry) -> Void) {
        let snap = PersonalAgentWidgetSnapshotStore.load()
        completion(PersonalAgentStatusEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PersonalAgentStatusEntry>) -> Void) {
        let now = Date()
        let snap = PersonalAgentWidgetSnapshotStore.load()
        let entry = PersonalAgentStatusEntry(date: now, snapshot: snap)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

struct PersonalAgentStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PersonalAgentStatusEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    Label("个人助手", systemImage: "shield.lefthalf.filled")
                        .font(.caption.bold())
                    Text(entry.snapshot.lockScreenSafeText)
                        .font(.caption2)
                        .lineLimit(2)
                }
            default:
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(.indigo)
                        Text("个人助手")
                            .font(.headline)
                        Spacer()
                        if entry.snapshot.pendingApprovalCount > 0 {
                            Text("\(entry.snapshot.pendingApprovalCount) 待确认")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.2))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        }
                    }

                    Text(entry.snapshot.lockScreenSafeText)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Spacer(minLength: 0)

                    HStack(spacing: 12) {
                        Label("\(entry.snapshot.activeTaskCount) 任务", systemImage: "checklist")
                        if entry.snapshot.waitingDotTaskCount > 0 {
                            Label("\(entry.snapshot.waitingDotTaskCount) Dot", systemImage: "cloud")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(4)
            }
        }
        .modifier(WidgetContainerBackgroundCompat())
        .widgetURL(URL(string: entry.snapshot.pendingApprovalCount > 0 ? "personalagent://approvals" : "personalagent://tasks"))
    }
}

private struct WidgetContainerBackgroundCompat: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(.fill.tertiary, for: .widget)
        } else {
            content.padding()
        }
    }
}

struct PersonalAgentStatusWidget: Widget {
    let kind: String = "PersonalAgentStatusWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: PersonalAgentStatusProvider()) { entry in
            PersonalAgentStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("个人助手状态")
        .description("只读显示活跃任务与待确认计数（锁屏已脱敏，不含私密正文）。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

// MARK: - 2. Task & Approval Live Activity (Dynamic Island + Lock Screen, Spec §19.4, §22)

#if canImport(ActivityKit)
@available(iOS 16.1, *)
struct PersonalAgentTaskLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PersonalAgentTaskAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: context.state.pendingApprovalsCount > 0 ? "hand.raised.fill" : "waveform.path.ecg")
                    .font(.title3)
                    .foregroundStyle(context.state.pendingApprovalsCount > 0 ? .orange : .indigo)

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("个人助手 · \(context.state.stateLabel)")
                            .font(.subheadline.bold())
                        Spacer()
                        Text(context.attributes.executorLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(context.state.lockScreenSafeSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding()
            .widgetURL(URL(string: context.state.pendingApprovalsCount > 0 ? "personalagent://approvals" : "personalagent://tasks"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.state.stateLabel, systemImage: context.state.pendingApprovalsCount > 0 ? "hand.raised.fill" : "shield.lefthalf.filled")
                        .font(.caption.bold())
                        .foregroundStyle(context.state.pendingApprovalsCount > 0 ? .orange : .indigo)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.activeTasksCount) 任务")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.lockScreenSafeSummary)
                        .font(.caption)
                        .lineLimit(2)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text("执行器：\(context.attributes.executorLabel)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if context.state.pendingApprovalsCount > 0 {
                            Text("打开 App 确认")
                                .font(.caption2.bold())
                                .foregroundStyle(.orange)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.pendingApprovalsCount > 0 ? "hand.raised.fill" : "shield.lefthalf.filled")
                    .foregroundStyle(context.state.pendingApprovalsCount > 0 ? .orange : .indigo)
            } compactTrailing: {
                Text("\(max(context.state.pendingApprovalsCount, context.state.activeTasksCount))")
                    .font(.caption2.monospacedDigit().bold())
            } minimal: {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(context.state.pendingApprovalsCount > 0 ? .orange : .indigo)
            }
            .widgetURL(URL(string: context.state.pendingApprovalsCount > 0 ? "personalagent://approvals" : "personalagent://tasks"))
        }
    }
}
#endif

// MARK: - 3. iOS 26 AlarmKit Countdown / Paused Live Activity (Spec §8.2)

#if PERSONAL_AGENT_IOS26 && canImport(AlarmKit)
@available(iOS 26.0, *)
struct PersonalAgentAlarmLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AlarmAttributes<PersonalAgentAlarmMetadata>.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "alarm.fill")
                    .font(.title2)
                    .foregroundStyle(context.attributes.tintColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.metadata?.label ?? "个人助手闹钟")
                        .font(.headline)
                    Text("助手独立闹钟（AlarmKit）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                PersonalAgentAlarmTimeLabel(state: context.state)
                    .font(.title3.monospacedDigit().bold())
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "alarm.fill")
                        .foregroundStyle(context.attributes.tintColor)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    PersonalAgentAlarmTimeLabel(state: context.state)
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.metadata?.label ?? "个人助手闹钟")
                        .font(.subheadline.bold())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text("个人助手 AlarmKit 提醒")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } compactLeading: {
                Image(systemName: "alarm.fill")
                    .foregroundStyle(context.attributes.tintColor)
            } compactTrailing: {
                PersonalAgentAlarmTimeLabel(state: context.state)
                    .font(.caption2.monospacedDigit())
            } minimal: {
                Image(systemName: "alarm.fill")
                    .foregroundStyle(context.attributes.tintColor)
            }
            .keylineTint(context.attributes.tintColor)
        }
    }
}

@available(iOS 26.0, *)
private struct PersonalAgentAlarmTimeLabel: View {
    let state: AlarmPresentationState

    var body: some View {
        switch state.mode {
        case .countdown(let info):
            Text(info.fireDate, style: .timer)
        case .paused(let info):
            let remaining = max(0, info.totalCountdownDuration - info.previouslyElapsedDuration)
            Text(Duration.seconds(remaining), format: .time(pattern: .minuteSecond))
        case .alert(let info):
            Text("\(info.time.hour):\(String(format: "%02d", info.time.minute))")
        @unknown default:
            Text("--:--")
        }
    }
}
#endif
#endif
