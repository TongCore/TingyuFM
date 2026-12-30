import SwiftUI
import UIKit

struct PlaybackDiagnosticsView: View {
    let player: Player
    @Environment(\.scenePhase) private var phase
    @State private var report = ""
    @State private var copied = false
    @State private var confirmClear = false

    private func refresh(mark: Bool = false) {
        report = player.diagnosticReport(mark: mark)
        copied = false
    }

    var body: some View {
        List {
            Section {
                Text("播放一首歌，回到桌面后轻点灵动岛。如果跳错 App，请手动回到荔枝音乐，点下方按钮标记，再复制报告。")
                Button("标记刚刚跳错 App") { refresh(mark: true) }
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": report]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                    copied = true
                } label: {
                    Label(copied ? "已复制，10 分钟内可粘贴" : "复制报告",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }.disabled(report.isEmpty)
                ShareLink(item: report) { Label("分享报告", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("仅在本次运行期间保留最近 100 条事件，不自动上传。含系统版本、应用标识和音频输出类型，不含账号、歌名或设备名称。")
            }
            Section("报告预览") {
                Text(verbatim: report).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button("清空事件记录", role: .destructive) { confirmClear = true }
            }
        }
        .navigationTitle("灵动岛诊断报告")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("刷新") { refresh() } }
        .onAppear { refresh() }
        .onChange(of: phase) { _, value in
            if value == .active { refresh() }
        }
        .confirmationDialog("清空本次运行的事件记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                player.clearDiagnostics()
                refresh()
            }
        }
    }
}
