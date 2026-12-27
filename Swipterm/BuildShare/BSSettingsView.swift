#if SIDELOAD && !JAILBREAK
import SwiftUI
import UniformTypeIdentifiers

struct BSSettingsView: View {
    @EnvironmentObject private var receiver: BSController
    @State private var picking = false
    @State private var confirmForget = false
    @State private var pickerFailed = false

    var body: some View {
        Form {
            Section {
                Label(receiver.status, systemImage: receiver.working ? "gearshape.2" : "tray")
                if let result = receiver.lastResult {
                    Text(result).font(.subheadline.monospacedDigit())
                }
                if let date = receiver.lastScan {
                    HStack {
                        Text("上次扫描")
                        Spacer()
                        Text(date, style: .time).foregroundStyle(.secondary)
                    }
                }
                if let issue = receiver.issue {
                    Text(issue).font(.footnote).foregroundStyle(.orange)
                }
                if pickerFailed {
                    Text("无法选取目录，原设置未变。").font(.footnote).foregroundStyle(.orange)
                }
            } header: {
                Text("接收状态")
            } footer: {
                Text("仅在原 Ubuntu 运行且系统允许时接收。切到后台后可能暂停；系统清退后需重开，已领取的任务不会自动重跑。")
            }

            Section {
                if let binding = receiver.binding {
                    Label("BuildShare", systemImage: "folder")
                    Text("Ubuntu · \(binding.user) · \(binding.containerID.prefix(8))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("配对编号：\(binding.pair.prefix(8))…")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !receiver.enabled {
                    Button(receiver.binding == nil ? "选取 BuildShare 文件夹…" : "重新选取文件夹…") {
                        picking = true
                    }
                    .disabled(receiver.changing || receiver.working)
                }
            } header: {
                Text("本地文件夹")
            } footer: {
                Text("先由 Minis 初始化专用空目录，再选取“我的 iPhone”中同一个 BuildShare。配对编号不是密码；请勿使用云盘或多人共享目录。")
            }

            if receiver.binding != nil {
                Section {
                    Toggle("接收 Ubuntu 环境检查", isOn: Binding(
                        get: { receiver.enabled }, set: { receiver.setEnabled($0) }
                    ))
                    .disabled(receiver.changing || (!receiver.enabled && receiver.working))
                    if receiver.working {
                        Button("申请取消当前检查", role: .destructive) { receiver.cancelActive() }
                    } else if receiver.enabled {
                        Button("立即核对任务") { receiver.scanNow() }.disabled(receiver.changing)
                    }
                } footer: {
                    Text("启用后会处理目录内已有及新提交的检查。只回传系统类型、架构、指定工具是否可见及阶段状态，不执行外部命令、安装或编译。关闭时请求取消正在执行的检查。")
                }
            }
            if !receiver.enabled && (receiver.binding != nil || receiver.issue != nil) {
                Section {
                    Button("移除本机连接", role: .destructive) { confirmForget = true }
                        .disabled(receiver.changing || receiver.working)
                }
            }
        }
        .navigationTitle("BuildShare")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            Task { @MainActor in
                switch result {
                case let .success(url):
                    pickerFailed = false
                    receiver.bind(url)
                case .failure:
                    pickerFailed = true
                }
            }
        }
        .confirmationDialog("仅移除本机保存的连接？共享文件、任务记录和 Ubuntu 不受影响。",
                            isPresented: $confirmForget, titleVisibility: .visible) {
            Button("移除连接", role: .destructive) { receiver.forget() }
            Button("取消", role: .cancel) {}
        }
    }
}
#endif
