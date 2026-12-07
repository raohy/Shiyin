import SwiftUI

/// 设置的「iCloud 同步」（R147、design §124.4）：开关、状态、说明、删除 iCloud 里的会议。Mac 在账号页，iPhone 是设置首页的一页
struct ICloudSyncSettings: View {
    @Environment(AppModel.self) private var model
    @State private var enabling = false
    @State private var confirm: ConfirmRequest?

    private var icloud: ICloudSync { .shared }
    private var cloud: CloudRecords { .icloud }

    /// 打开了、这个账号也打开了同步
    private var syncing: Bool { icloud.account != nil && cloud.enabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("用 iCloud 同步这台的会议", isOn: Binding(get: { syncing }, set: { on in
                if on {
                    icloud.setOn(true)
                    cloud.refreshCounts()
                    enabling = true
                } else {
                    cloud.disable()
                    icloud.setOn(false)
                }
            }))
            .disabled(!syncing && icloud.blockedReason != nil)
            if !syncing, let reason = icloud.blockedReason {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if syncing {
                LabeledContent("状态") { Text(CloudRecordsText.status(cloud)).multilineTextAlignment(.trailing) }
                LocalAudioSetting()
                HStack {
                    Spacer()
                    Button("删除 iCloud 里的会议…", role: .destructive) {
                        let count = cloud.usage?.count ?? cloud.counts.synced
                        confirm = ConfirmRequest(id: "icloudDeleteRemote", title: String(localized: "删除 iCloud 里的会议？"),
                                                 message: CloudRecordsText.sentences(String(localized: "iCloud 里的 \(count) 场会议会删掉，其他设备不再同步。各台设备上的会议不会删。"),
                                                                                     CloudRecordsText.deleteRemoteWarning(cloud)),
                                                 confirmTitle: String(localized: "删除 iCloud 里的会议")) {
                            Task {
                                do {
                                    try await cloud.deleteRemote()
                                    icloud.setOn(false)
                                } catch {
                                    model.errorMessage = error.localizedDescription
                                }
                            }
                        }
                    }
                }
            }
            Text(Self.explanation)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if syncing, CloudRecords.server.enabled {
                // 云端记录也开着（R147.5、design §124.7）：这些会议也会在服务器上
                Text(EnterpriseServer.named(String(localized: "云端记录也开着：这些会议也会存在 \(EnterpriseServer.shared.host)，iPhone 的修改由这台传上去。"),
                                            cloud: String(localized: "云端记录也开着：这些会议也会存在拾音云端，iPhone 的修改由这台传上去。")))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        // 第一次打开：现有的要不要也放进去；取消就关回去（不然云端记录停着、iCloud 也没在同步）
        .sheet(isPresented: $enabling) { CloudEnableSheet(cloud: .icloud, onCancel: { icloud.setOn(false) }) }
        .sheet(item: $confirm) { ConfirmSheet(request: $0) }
    }

    nonisolated static var explanation: String {
        String(localized: "会议（含录音）加密后存在你自己的 iCloud，只有登录同一个 Apple ID 的 Mac、iPhone 读得到，拾音的服务器看不到。两台都能改，几秒内同步。")
    }
}
