//
//  BangCommandPanelController.swift
//  PingIsland
//
//  Countdown panel for BangCommandRunner: top-right of the screen, one row per
//  pending `! <cmd>` with "Run now" / "Cancel", plus "Turn off" for the whole
//  feature. Ordered out whenever nothing is pending, so it costs nothing idle.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class BangCommandPanelController {
    private enum Metrics {
        static let width: CGFloat = 360
        static let inset: CGFloat = 12
    }

    private let runner: BangCommandRunner
    private var panel: MiniPromptPanel?
    private var hostingView: NSHostingView<BangCommandPanelView>?
    private var cancellables = Set<AnyCancellable>()

    init(runner: BangCommandRunner) {
        self.runner = runner

        runner.$pending
            .combineLatest(runner.$notice)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pending, notice in
                self?.update(rowCount: pending.count, hasFailure: notice != nil)
            }
            .store(in: &cancellables)

        // Monitor plugged/unplugged, resolution or arrangement changed: the
        // frame computed at show time can now be off screen. Re-anchor on the
        // next turn so ScreenSelector's own refresh has run first.
        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.position() }
            }
            .store(in: &cancellables)
    }

    private func update(rowCount: Int, hasFailure: Bool) {
        guard rowCount > 0 || hasFailure else {
            panel?.orderOut(nil)
            panel?.contentView = nil
            hostingView = nil
            panel = nil
            return
        }

        let panel = panel ?? MiniPromptPanel(contentRect: NSRect(x: 0, y: 0, width: Metrics.width, height: 100))
        self.panel = panel

        if hostingView == nil {
            // Root view is set once; the view observes the runner itself, so
            // countdown ticks never re-create it (that would eat button clicks).
            let hosting = NSHostingView(rootView: BangCommandPanelView(runner: runner))
            hostingView = hosting
            panel.contentView = hosting
        }

        // Let SwiftUI lay out the new row set before measuring.
        DispatchQueue.main.async { [weak self] in
            self?.position()
        }
        panel.orderFrontRegardless()
    }

    private func position() {
        guard let panel, let hostingView else { return }
        // selectedScreen is cached; refresh so a disconnected or resized
        // display never supplies a stale frame.
        ScreenSelector.shared.refreshScreens()
        let screen = ScreenSelector.shared.selectedScreen ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let height = min(max(hostingView.fittingSize.height, 44), visible.height - 2 * Metrics.inset)
        let origin = CGPoint(
            x: max(visible.minX + Metrics.inset, visible.maxX - Metrics.width - Metrics.inset),
            y: max(visible.minY + Metrics.inset, visible.maxY - height - Metrics.inset)
        )
        panel.setFrame(NSRect(origin: origin, size: CGSize(width: Metrics.width, height: height)), display: true)
    }
}

struct BangCommandPanelView: View {
    @ObservedObject var runner: BangCommandRunner

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(runner.pending) { entry in
                row(entry)
            }

            if let notice = runner.notice {
                noticeRow(notice)
            }

            if !runner.pending.isEmpty {
                HStack {
                    Spacer()
                    Button {
                        AppSettings.shared.autoRunBangCommands = false
                    } label: {
                        Text(appLocalized: "关闭自动执行 ! 命令")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                    .help(Text(appLocalized: "可在设置中重新开启"))
                }
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private func row(_ entry: BangCommandRunner.Pending) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.6))
                Text(entry.sessionTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let fireAt = entry.fireAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(fireAt.timeIntervalSince(context.date).rounded(.up)))
                        Text(verbatim: AppLocalization.format("%d 秒后执行", remaining))
                            .font(.system(size: 15, weight: .bold).monospacedDigit())
                            .foregroundColor(TerminalColors.amber)
                    }
                } else if !entry.canType {
                    Text(appLocalized: "无法自动输入")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(TerminalColors.amber)
                } else {
                    Text(appLocalized: "选择要执行的命令")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(TerminalColors.amber)
                }
            }

            if !entry.canType {
                ForEach(entry.commands, id: \.self) { command in
                    HStack(spacing: 8) {
                        commandText(command)
                        copyButton(entry, command: command)
                    }
                }
                HStack {
                    Spacer()
                    cancelButton(entry)
                }
            } else if entry.commands.count == 1, let command = entry.commands.first {
                commandText(command)

                if let fireAt = entry.fireAt {
                    countdownBar(queuedAt: entry.queuedAt, fireAt: fireAt)
                }

                HStack(spacing: 8) {
                    Spacer()
                    cancelButton(entry)
                    runButton(entry, command: command, titleKey: "立即执行")
                }
            } else {
                ForEach(entry.commands, id: \.self) { command in
                    HStack(spacing: 8) {
                        commandText(command)
                        runButton(entry, command: command, titleKey: "执行")
                    }
                }

                HStack {
                    Spacer()
                    cancelButton(entry)
                }
            }
        }
    }

    /// Bar that drains from full to empty over the countdown. 10 Hz is smooth
    /// enough and only runs while an entry is pending.
    private func countdownBar(queuedAt: Date, fireAt: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let total = max(fireAt.timeIntervalSince(queuedAt), 0.1)
            let left = min(max(fireAt.timeIntervalSince(context.date) / total, 0), 1)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(TerminalColors.amber)
                        .frame(width: proxy.size.width * left)
                }
            }
            .frame(height: 4)
        }
    }

    private func commandText(_ command: String) -> some View {
        Text("! \(command)")
            .font(.system(size: 12, design: .monospaced))
            .foregroundColor(.white)
            .lineLimit(3)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(0.08))
            )
    }

    private func cancelButton(_ entry: BangCommandRunner.Pending) -> some View {
        Button {
            runner.cancel(entry.id)
        } label: {
            Text(appLocalized: "取消")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }

    private func copyButton(_ entry: BangCommandRunner.Pending, command: String) -> some View {
        Button {
            runner.copy(entry.id, command: command)
        } label: {
            Text(appLocalized: "复制")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.9)))
        }
        .buttonStyle(.plain)
    }

    private func runButton(_ entry: BangCommandRunner.Pending, command: String, titleKey: String) -> some View {
        Button {
            runner.run(entry.id, command: command)
        } label: {
            Text(appLocalized: titleKey)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.9)))
        }
        .buttonStyle(.plain)
    }

    private func noticeRow(_ notice: BangCommandRunner.Notice) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: notice.offersCopy ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 12))
                .foregroundColor(TerminalColors.amber)
            VStack(alignment: .leading, spacing: 2) {
                if let command = notice.command {
                    Text("! \(command)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(1)
                }
                Text(notice.message)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if notice.offersCopy, let command = notice.command {
                Button {
                    runner.copy(command)
                } label: {
                    Text(appLocalized: "复制")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
            }
            Button {
                runner.dismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
    }
}
