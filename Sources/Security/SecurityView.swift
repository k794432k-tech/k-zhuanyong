import SwiftUI

struct SecurityView: View {
    @ObservedObject var hard = Hardening.shared

    var body: some View {
        List {
            Section {
                Toggle("安全防护模式", isOn: $hard.lockdown)
            } header: {
                Text("强化模式")
            } footer: {
                Text("打开后，在网页里禁用漏洞利用链常用的能力：WebAssembly、SharedArrayBuffer、Atomics、WebGL / WebGPU、OffscreenCanvas，并给计时器加抖动（削弱时间侧信道）。这不是修补漏洞，而是让常见的攻击手法用不上。少数网站（在线游戏、某些编辑器、需要 WebGL 的地图）可能会受影响，遇到问题可临时关掉。")
            }

            Section {
                Toggle("拦截已知恶意 / 挂马域名", isOn: $hard.blockMalware)
                Toggle("系统欺诈网站警告", isOn: $hard.fraudWarning)
            } footer: {
                Text("恶意域名拦截用内容拦截规则挡掉常见的挂马、漏洞工具包和网页挖矿域名。欺诈网站警告是 iOS/WebKit 自带的（类似 Safari 的「安全浏览」），打开后访问已知钓鱼/诈骗网站会提示。")
            }

            Section {
                Label("WebKit 内核本身的漏洞只有把 iOS 升级到最新版才能真正修复。这个 App 用的是系统内核，改不了内核代码。请保持 iOS 为最新版本。", systemImage: "info.circle")
                    .font(.footnote).foregroundColor(.secondary)
            } header: {
                Text("重要")
            }
        }
        .navigationTitle("安全防护")
    }
}
