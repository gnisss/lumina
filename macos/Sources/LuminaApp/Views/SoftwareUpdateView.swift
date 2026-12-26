import SwiftUI

struct UpdateBanner: View {
    @Environment(AssetStore.self) private var store

    var body: some View {
        let updater = store.updater
        if updater.showBanner, let update = updater.available {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                if updater.installing {
                    Text(updater.message)
                    if let value = updater.progress {
                        ProgressView(value: value).frame(maxWidth: 150)
                        Text(value, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    } else { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("取消") { updater.cancel() }
                } else {
                    Text(updater.failed ? updater.message : "Lumina \(update.version) 已发布")
                        .lineLimit(2)
                    Spacer()
                    Button("查看详情") { store.openUpdates() }.buttonStyle(.borderless)
                    Button("更新并重启") { updater.install(store: store) }
                        .buttonStyle(.borderedProminent).disabled(updater.busy)
                    Button { updater.dismissed = update.version } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("稍后提醒")
                }
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}

struct SoftwareUpdateView: View {
    @Environment(AssetStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var updater = store.updater
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 58, height: 58)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Lumina \(updater.version)").font(.title3.weight(.semibold))
                    Text(updater.message).font(.callout)
                        .foregroundStyle(updater.failed ? Color.orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if updater.busy { ProgressView().controlSize(.small) }
            }
            if let progress = updater.progress {
                HStack {
                    ProgressView(value: progress)
                    Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
            }
            if let update = updater.available, !update.notes.isEmpty {
                ScrollView {
                    Text(update.notes).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 124).padding(12).background(.quaternary, in: .rect(cornerRadius: 10))
            }
            Toggle("自动检查更新", isOn: $updater.automatic).disabled(updater.installing)
            Text("启动时及运行期间每 15 分钟检查 GitHub 公开正式版，无需登录或填写令牌。安装前会验证发布签名。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if updater.hasLegacyToken {
                HStack {
                    Text("旧版保存在本机钥匙串的 GitHub 令牌已不再用于更新。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("移除本机旧令牌") { updater.removeLegacyToken() }.disabled(updater.busy)
                }
            }
            Divider()
            HStack {
                if let date = updater.checkedAt {
                    Text("上次检查 \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                if updater.installing {
                    Button("取消更新") { updater.cancel() }
                } else {
                    Button("检查更新") { updater.check() }.disabled(updater.busy)
                    if updater.available != nil {
                        Button("更新并重启") {
                            // An attached sheet can prevent AppKit from quitting for the swap.
                            dismiss()
                            updater.install(store: store)
                        }
                            .buttonStyle(.borderedProminent).disabled(updater.busy)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
