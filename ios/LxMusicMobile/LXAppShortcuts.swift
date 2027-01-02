import Foundation
import AppIntents

// iOS 16+ App Intents：把 打开音乐 / 播放 / 暂停 / 上一首 / 下一首 暴露到「快捷指令」App 与 Siri。
// 动作经 UserDefaults 队列 + LXRemoteCommand 通知送入现有 JS remote-command 漏斗（与锁屏/灵动岛同一套）。
@available(iOS 16.0, *)
private enum LXShortcutCommandStore {
    static let pendingKey = "lx_shortcut_pending_commands"
    static let remoteCommandNotificationName = Notification.Name("LXRemoteCommand")

    static func enqueue(_ command: String) {
        var list = UserDefaults.standard.stringArray(forKey: pendingKey) ?? []
        list.append(command)
        if list.count > 20 { list.removeFirst(list.count - 20) }
        UserDefaults.standard.set(list, forKey: pendingKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: remoteCommandNotificationName,
                object: nil,
                userInfo: ["command": command, "lxShortcut": true]
            )
        }
    }
}

@available(iOS 16.0, *)
struct LXOpenMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "打开音乐"
    static var description = IntentDescription("打开 LX-Y Music")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        return .result()
    }
}

@available(iOS 16.0, *)
struct LXPlayMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "播放音乐"
    static var description = IntentDescription("继续播放当前歌曲")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        LXShortcutCommandStore.enqueue("play")
        return .result()
    }
}

@available(iOS 16.0, *)
struct LXPauseMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "暂停音乐"
    static var description = IntentDescription("暂停当前播放")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        LXShortcutCommandStore.enqueue("pause")
        return .result()
    }
}

@available(iOS 16.0, *)
struct LXPreviousMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "上一首音乐"
    static var description = IntentDescription("播放上一首歌曲")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        LXShortcutCommandStore.enqueue("previous")
        return .result()
    }
}

@available(iOS 16.0, *)
struct LXNextMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "下一首音乐"
    static var description = IntentDescription("播放下一首歌曲")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        LXShortcutCommandStore.enqueue("next")
        return .result()
    }
}

@available(iOS 16.0, *)
struct LXMusicAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: LXOpenMusicIntent(),
            phrases: [
                "打开\(.applicationName)"
            ],
            shortTitle: "打开音乐",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: LXPlayMusicIntent(),
            phrases: [
                "播放\(.applicationName)",
                "\(.applicationName) 播放"
            ],
            shortTitle: "播放音乐",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: LXPauseMusicIntent(),
            phrases: [
                "暂停\(.applicationName)",
                "\(.applicationName) 暂停"
            ],
            shortTitle: "暂停音乐",
            systemImageName: "pause.fill"
        )
        AppShortcut(
            intent: LXPreviousMusicIntent(),
            phrases: [
                "上一首\(.applicationName)",
                "\(.applicationName) 上一首"
            ],
            shortTitle: "上一首音乐",
            systemImageName: "backward.end.fill"
        )
        AppShortcut(
            intent: LXNextMusicIntent(),
            phrases: [
                "下一首\(.applicationName)",
                "\(.applicationName) 下一首"
            ],
            shortTitle: "下一首音乐",
            systemImageName: "forward.end.fill"
        )
    }
}
