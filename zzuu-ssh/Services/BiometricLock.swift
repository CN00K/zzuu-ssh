//  zzuu-ssh — 面容 / 指纹锁：LocalAuthentication（v2 安全部分）
//
// 接线约定（会话工人按此把锁接进 App 入口，本文件只提供这两个东西）：
//   BiometricLock.shared.isEnabled / .isUnlocked / .unlock()
//   锁屏用无参 LockView()。
// 默认关闭；只在用户在设置里打开后，启动时才视为未解锁。
//
// 不设 App 内密码：LA 失败就保持锁定，不 fallback 到任何密码。
// 策略刻意用 `.deviceOwnerAuthenticationWithBiometrics`（纯生物识别），
// 不用 `.deviceOwnerAuthentication`（那个会 fallback 到设备密码）。
// 注意：连续多次识别失败后系统会锁定生物识别并报 biometryLockout，
// 此时须用户在系统设置里用设备密码重新启用，App 内不提供绕过。
import Foundation
import LocalAuthentication

/// @MainActor：状态只在主线程改，视图层直接读。
@MainActor
@Observable
final class BiometricLock {
    static let shared = BiometricLock()

    private static let enabledKey = "zzuu-ssh.biometricLockEnabled"

    /// 开关，UserDefaults 持久化，默认关闭。
    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            // 关掉 = 立即视为已解锁；打开则下次启动才生效（不把正在用的用户当场踢出去）。
            if !isEnabled { isUnlocked = true }
        }
    }

    /// 启动时 false。入口的判断必须是 `isEnabled && !isUnlocked`，
    /// 不能只看 isUnlocked（开关关闭时它在启动瞬间也是 false）。
    var isUnlocked = false

    /// 正在等系统弹生物识别框时 true（锁屏按钮据此转圈圈、防重复点按）。
    var isUnlocking = false

    /// 最近一次解锁失败的中文原因，成功后清掉；锁屏页直接显示。
    var lastErrorMessage: String?

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    /// 设备能不能做生物识别（已录入面容/指纹且可用）。
    var canUseBiometrics: Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    /// "面容 ID" / "触控 ID" / "生物识别"；未设置时返回 "面容 ID / 触控 ID"。
    var biometryLabel: String {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return "面容 ID / 触控 ID"
        }
        switch context.biometryType {
        case .faceID: return "面容 ID"
        case .touchID: return "触控 ID"
        case .opticID: return "视网膜 ID"
        default: return "生物识别"
        }
    }

    /// 锁屏 / 设置页用的图标名。
    var biometryIconName: String {
        switch biometryLabel {
        case "面容 ID": return "faceid"
        case "触控 ID": return "touchid"
        default: return "lock.fill"
        }
    }

    /// 解锁。开关关闭时直接放行；已解锁时直接成功。
    /// 失败不抛错，只记 lastErrorMessage 并返回 false，保持锁定。
    func unlock() async -> Bool {
        if !isEnabled {
            isUnlocked = true
            return true
        }
        if isUnlocked { return true }
        // 第 4 轮审计 C-14：并发调两次会弹两个生物识别框。
        // 本类是 @MainActor，“检查-设置”之间没有交错窗口，缺的是检查本身。
        guard !isUnlocking else { return false }

        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            lastErrorMessage = message(for: error)
            return false
        }

        isUnlocking = true
        defer { isUnlocking = false }
        do {
            // v3 CI 核对：async 版 evaluatePolicy 的签名与可用性
            //（本机无 Swift 工具链，未编译过；iOS 17 最低部署目标下应为
            // `evaluatePolicy(_:localizedReason:) async throws -> Bool`）。
            let ok = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "解锁 zzuu-ssh"
            )
            if ok {
                isUnlocked = true
                lastErrorMessage = nil
            }
            return ok
        } catch {
            lastErrorMessage = message(for: error)
            return false
        }
    }

    /// 主动上锁（退到后台即锁，ContentView 的 scenePhase 切后台时调）。
    func lock() {
        isUnlocked = false
    }

    // MARK: - 错误文案（中文）

    private func message(for error: Error?) -> String {
        guard let laError = error as? LAError else {
            return error?.localizedDescription ?? "生物识别不可用"
        }
        switch laError.code {
        case .userCancel:
            return "已取消解锁"
        case .userFallback:
            return "生物识别不可用"
        case .systemCancel:
            return "系统中断了解锁，请重试"
        case .appCancel:
            return "解锁被中断，请重试"
        case .biometryNotAvailable:
            return "此设备不支持面容 ID / 触控 ID"
        case .biometryNotEnrolled:
            return "未录入面容 / 指纹，请先在系统设置里录入"
        case .biometryLockout:
            return "生物识别已被锁定，请先在系统设置里用设备密码重新启用"
        case .authenticationFailed:
            return "识别失败，请重试"
        case .invalidContext:
            return "生物识别上下文失效，请重试"
        case .notInteractive:
            return "当前无法弹出识别框，请重试"
        default:
            return laError.localizedDescription
        }
    }
}
