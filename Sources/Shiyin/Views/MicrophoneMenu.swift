import SwiftUI

// 录音画面的麦克风菜单（从 RecordingView.swift 分出来，2026-12-01）

/// 录音画面的麦克风名称（design §38.3、R58.2）：写出实际在收音的那一支，点一下从清单换，录音不中断。
/// 自己画的菜单（R105.5）；名字放不下时从中间截掉（窗口窄的时候先缩这个），所以不用固定大小的 FloatingMenuDropdown
struct MicrophoneMenu: View {
    @Environment(AppModel.self) private var model
    let recorder: Recorder
    @State private var box = MenuAnchorBox()
    @State private var hovering = false

    var body: some View {
        let current = recorder.micDevice
        Button {
            if let view = box.view { FloatingMenuController.shared.show(entries(), below: view) }
        } label: {
            HStack(spacing: 4) {
                Text(current?.name ?? String(localized: "麦克风")).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(hovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .background(MenuAnchor(box: box))
        }
        .buttonStyle(.borderless)
        .onHover { hovering = $0 }
        .help(current.map { String(localized: "正在用「\($0.name)」收音，点一下可以换") } ?? String(localized: "点一下可以换麦克风"))
        .accessibilityLabel(String(localized: "麦克风：\(current?.name ?? "")"))
        #if DEBUG
        .onAppear { FloatingMenuDropdownRegistry.shared.add(String(localized: "麦克风"), box: box, entries: entries) }
        #endif
    }

    /// 暂停麦克风、系统默认、每一支麦克风（正在用的打勾）
    private func entries() -> [MenuEntry] {
        let monitor = MicrophoneMonitor.shared, recorder = recorder, model = model
        var items: [MenuEntry] = []
        // 单独暂停麦克风、电脑声音照录（design §90、R116）
        if recorder.canPauseMic {
            items.append(.action(recorder.micPaused ? String(localized: "继续录麦克风") : String(localized: "暂停麦克风（只录电脑声音）"),
                                 icon: recorder.micPaused ? "mic" : "mic.slash") { recorder.setMicPaused(!recorder.micPaused) })
            items.append(.divider)
        }
        items.append(.action(monitor.defaultInput.map { String(localized: "系统默认（\($0.name)）") } ?? String(localized: "系统默认")) {
            model.switchMicrophone("")
        })
        items.append(.divider)
        let current = recorder.micDevice?.uid
        items += monitor.inputs.map { device in
            .action(device.name, icon: device.uid == current ? "checkmark" : nil) { model.switchMicrophone(device.uid) }
        }
        return items
    }
}
