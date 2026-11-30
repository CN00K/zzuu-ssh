//  zzuu-sshWidgets — WidgetKit 入口（F13，v4）
//
//  两个小组件（视图与时间线在 ServerStatusWidget.swift）：
//  - 服务器状态（中号）：一台服务器的 CPU/内存/磁盘 + 状态点，点开进 App 对应服务器。
//  - 快捷连接（小号）：一键连接某台服务器，点按进 App 并打开对应会话。
//
//  Target 配置（协调人在 pbxproj 里建，见汇报清单）：
//  - 新 PBXNativeTarget，extension 类型，Bundle ID me.zzuu.zzuu-ssh.widgets
//  - entitlements：App Groups（group.me.zzuu.zzuu-ssh，见 WidgetServerCache.appGroupID）
//  - 本 target 的文件：ZZUUSSHWidgets.swift、ServerStatusWidget.swift、
//    WidgetServerCache.swift（WidgetServerCache.swift 同时留在主 App target
//    里，两边各编一份，见该文件头）。
//  - Deployment Target 与主 App 一致：iOS 17。
//
//  注意：本机无 Swift 工具链，未编译过；WidgetKit API 签名以 Xcode 16 +
//  iOS 17 SDK 为准，v3 CI 编译时核对。

import SwiftUI
import WidgetKit

@main
struct ZZUUSSHWidgets: WidgetBundle {
    var body: some Widget {
        ServerStatusWidget()
        QuickConnectWidget()
    }
}
