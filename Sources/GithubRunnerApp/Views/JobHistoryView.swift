import SwiftUI
import GithubRunnerCore

struct JobHistoryView: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectedStatus: StatusFilter = .all
    @State private var selectedRepoFullName: String = "全部仓库"
    @State private var searchQuery: String = ""
    @State private var isSearchPresented = false

    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case succeeded = "成功"
        case failed = "失败"
        case cancelled = "已取消"

        var id: String { rawValue }

        func matches(_ status: CompletedJobStatus) -> Bool {
            switch self {
            case .all: return true
            case .succeeded: return status == .succeeded
            case .failed: return status == .failed
            case .cancelled: return status == .cancelled
            }
        }
    }

    private var availableRepositories: [String] {
        let names = Set(appState.coordinatorSnapshot.completedJobs.map(\.repositoryFullName))
        return ["全部仓库"] + names.sorted()
    }

    private var filteredJobs: [CompletedJobRecord] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.coordinatorSnapshot.completedJobs.filter { record in
            guard selectedStatus.matches(record.status) else { return false }
            if selectedRepoFullName != "全部仓库" && record.repositoryFullName != selectedRepoFullName {
                return false
            }
            guard !query.isEmpty else { return true }
            return record.repositoryFullName.localizedCaseInsensitiveContains(query)
                || (record.jobName?.localizedCaseInsensitiveContains(query) ?? false)
                || record.runnerName.localizedCaseInsensitiveContains(query)
                || record.runID.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let jobs = filteredJobs

        VStack(spacing: 0) {
            filterBar(visibleCount: jobs.count, totalCount: appState.coordinatorSnapshot.completedJobs.count)

            Divider()

            if appState.coordinatorSnapshot.completedJobs.isEmpty {
                ContentUnavailableView(
                    "暂无历史作业记录",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("本地临时运行器完成、失败或手动停止的构建作业将自动归档在此，支持回放完整落盘日志与跳转 GitHub Actions。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if jobs.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的历史作业", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("请调整状态、仓库筛选或清空搜索关键词。")
                } actions: {
                    Button("重置筛选") {
                        selectedStatus = .all
                        selectedRepoFullName = "全部仓库"
                        searchQuery = ""
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(jobs) { record in
                            jobRowCard(record)
                        }
                    }
                    .padding(24)
                }
                .transaction { $0.animation = nil }
            }
        }
        .background(AppSurface.windowBackground)
        .navigationTitle("作业历史")
        .searchable(text: $searchQuery, isPresented: $isSearchPresented, prompt: "搜索仓库、作业名或运行 ID…（⌘F）")
        .onChange(of: appState.searchFocusRequestCount) { _, _ in
            if appState.selectedSection == .jobHistory {
                isSearchPresented = true
            }
        }
    }

    private func filterBar(visibleCount: Int, totalCount: Int) -> some View {
        HStack(spacing: 12) {
            Picker("状态筛选", selection: $selectedStatus) {
                ForEach(StatusFilter.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)

            Picker("仓库", selection: $selectedRepoFullName) {
                ForEach(availableRepositories, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 220)

            Spacer(minLength: 8)

            Text(visibleCount == totalCount ? "共 \(totalCount) 条记录" : "显示 \(visibleCount) / \(totalCount) 条")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func jobRowCard(_ record: CompletedJobRecord) -> some View {
        let tint = statusTint(record.status)
        let statusTitle = statusLabel(record.status)

        return SurfaceCard(padding: 14) {
            HStack(alignment: .center, spacing: 12) {
                IconBadge(
                    systemImage: statusIcon(record.status),
                    tint: tint,
                    size: 34,
                    iconSize: 15
                )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(record.repositoryFullName)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        StatusPill(title: statusTitle, showDot: true, tint: tint)

                        if let exitCode = record.exitCode {
                            StatusPill(title: "退出码 \(exitCode)", tint: exitCode == 0 ? .green : .secondary)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(record.jobName ?? "临时运行器会话")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text("•")
                            .foregroundStyle(.tertiary)

                        Text(record.runnerName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text("•")
                            .foregroundStyle(.tertiary)

                        Text("耗时 \(formatDuration(record.durationSeconds))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if let error = record.errorMessage, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(record.status == .failed ? .red : .secondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 6) {
                    Text(record.finishedAt, style: .relative)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        Button {
                            appState.navigateToSessionLogs(runID: record.runID)
                        } label: {
                            Label("查看日志", systemImage: "doc.text.magnifyingglass")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if let actionsURL = record.actionsURL, GitHubURLSafety.isSafeGitHubURL(actionsURL) {
                            Button {
                                appState.openSafeGitHubURL(actionsURL)
                            } label: {
                                Label("打开 Actions", systemImage: "safari")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func statusTint(_ status: CompletedJobStatus) -> Color {
        switch status {
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }

    private func statusIcon(_ status: CompletedJobStatus) -> String {
        switch status {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle.fill"
        }
    }

    private func statusLabel(_ status: CompletedJobStatus) -> String {
        switch status {
        case .succeeded: return "成功"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 {
            return "\(total) 秒"
        }
        let minutes = total / 60
        let rem = total % 60
        if minutes < 60 {
            return rem == 0 ? "\(minutes) 分" : "\(minutes) 分 \(rem) 秒"
        }
        let hours = minutes / 60
        let remMin = minutes % 60
        return "\(hours) 小时 \(remMin) 分"
    }
}
