import SwiftUI
import AVFoundation

@main
struct ElementViewerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var locked = TimePasscode.enabled

    init() {
        // 允许后台/静音键下继续播放音频
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                ContentView()

                // 切到多任务界面时盖上计算器，避免内容被看到
                if !locked && scenePhase != .active && TimePasscode.enabled {
                    LockView(onUnlock: {})
                        .allowsHitTesting(false)
                }

                if locked {
                    LockView { locked = false }
                        .transition(.opacity)
                        .zIndex(10)
                }
            }
            .animation(.easeOut(duration: 0.2), value: locked)
        }
        .onChange(of: scenePhase) { phase in
            // 进入后台后再回来需要重新输入密码
            if phase == .background && TimePasscode.enabled {
                locked = true
            }
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
