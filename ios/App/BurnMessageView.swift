// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

enum BurnMessageDisplay: Equatable {
    case ordinary, sealed(BurnDuration), awaitingAcceptance(BurnDuration), countdown(Date), expired

    init(duration: BurnDuration?, deadlineMs: Int64?, outgoing: Bool, now: Date) {
        if let deadlineMs {
            let deadline = Self.date(milliseconds: deadlineMs)
            self = now < deadline ? .countdown(deadline) : .expired
        } else if let duration {
            self = outgoing ? .awaitingAcceptance(duration) : .sealed(duration)
        } else {
            self = .ordinary
        }
    }

    static func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
}

struct BurnMessageView<Content: View>: View {
    let duration: BurnDuration?
    let deadlineMs: Int64?
    let outgoing: Bool
    let open: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured

    var body: some View {
        let now = Date.now
        let display = BurnMessageDisplay(duration: duration, deadlineMs: deadlineMs, outgoing: outgoing, now: now)
        if display == .ordinary || (phase == .active && !captured) {
            switch display {
            case .ordinary:
                content()
            case .sealed(let duration):
                Button(action: open) {
                    Label("点击查看", systemImage: "timer")
                        .font(.body.weight(.medium))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 15))
                }
                .buttonStyle(.plain)
                .accessibilityHint("打开后，消息将在\(duration.label)后从本机消失")
            case .awaitingAcceptance(let duration):
                content()
                Label("\(duration.label) · 等待服务端接收", systemImage: "timer")
                    .font(.caption).foregroundStyle(.secondary)
            case .countdown(let deadline):
                content()
                Label {
                    HStack(spacing: 3) {
                        Text("剩余")
                        Text(timerInterval: now...deadline, countsDown: true)
                            .monospacedDigit().fixedSize()
                    }
                } icon: { Image(systemName: "timer") }
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            case .expired:
                EmptyView()
            }
        }
    }
}
