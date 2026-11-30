# iSH 模块（纯 Swift）

dsh-go 的 iSH Linux 沙箱集成，剥掉 Flutter 壳之后的样子，给新 SSH
客户端的本地终端用。来源是 dsh-go `port/1.1.1-ish` 工作树
（`app/ios/Runner/` + `third_party/ish/`，2026-11-29 取用）：
iSH 内核 0fd17a13 + Alpine 3.21 + AOT 6 张镜像（清单 1f3bb5a0）。

> 验证状态（先说清楚）：这台 VM 没有 Swift 工具链（`which swift`
> 为空），**没有编译过**。下面"复核"一节写了人工逐项核对过什么；
> 编译和真机验证必须等 CI（macOS runner）+ 真机，清单在最后。
> 不要把本模块当成"已验证能编译"。

## 目录

```
ish/
  README.md                  本文件
  ISHBridgingHeader.h        App target 的 bridging header
  Sources/
    ISHRuntime.swift         iSH 生命周期（纯 Swift 转换，见下）
    RootfsManager.swift      rootfs 安装/校验/备份（原样复制）
    ISHSession.swift         新写：一个本地 PTY 会话的薄封装
    ISHKernel.{h,m}          ObjC：内核桥（原样复制，见注释改动）
    ISHShellExecutor.{h,m}   ObjC：一/多次命令执行器（原样复制）
    ISHFakefsMeta.{h,m}      ObjC：fakefs meta.db 操作（原样复制）
    ISHCrashHandler.{h,m}    ObjC：信号 handler（原样复制）
    ISHResourceGovernor.{h,m} ObjC：资源 governor（原样复制）
    ISHZip.{h,m}             ObjC：raw-deflate 解压（原样复制）
  third_party/ish/
    build-ish.sh             编 libish.a/libish_emu.a/libfakefs.a + VDSO
    build-aot.sh             编/取 libish_aot.a
    prepare-rootfs.sh        打 alpine-rootfs.zip
    record-aot.sh            重录 AOT 镜像（需要时才用）
    install-rootfs-packages.py  rootfs 包安装助手（prepare-rootfs.sh 调用）
    rootfs-packages.txt      rootfs 包清单
    aot-manifest.json        AOT 清单（含下载 URL + SHA256）
    source.json              iSH 源码 pin（OpenMinis/ish-arm64 @ 0fd17a13）
    patches/ish-kernel-fixes.diff  iSH 内核补丁（build-ish.sh 应用）
    aot-tools/image_info.py  AOT 镜像信息工具（record-aot.sh 调用）
    aot-workloads/pcre_train.sh  AOT 训练负载（record-aot.sh 调用）
```

## 文件对照：来源、改动

| 本模块文件 | 来源 | 改动 |
|---|---|---|
| `Sources/ISHRuntime.swift` | `app/ios/Runner/ISHRuntime.swift`（690 行） | **转换**：见下一节。逻辑（phase 状态机、lifecycleBusy 串行化、100 条日志环、workspace 绑定挂载、/root 备份恢复）逐行保留 |
| `Sources/RootfsManager.swift` | `app/ios/Runner/RootfsManager.swift`（956 行） | **原样复制，逐字节相同**（`cmp` 验证）。无 Flutter 引用，只 import Foundation + CryptoKit |
| `Sources/ISHKernel.{h,m}` 等 12 个 ObjC 文件 | `app/ios/Runner/ISH*.{h,m}` | **原样复制**，只改了 4 行注释里的 "Flutter" 字样（见下）。无 Flutter 代码引用 |
| `third_party/ish/*` | `port/third_party/ish/*` | **原样复制**，只在 4 个 `.sh` 各加了 4 行 `ISH_ARTIFACTS_DIR` 覆盖（见下）。不含已编好的 rootfs zip / libish_aot.a（构建产物，见"构建产物"） |
| `Sources/ISHSession.swift` | 新写 | 薄封装，见"公开 API" |
| `ISHBridgingHeader.h` | 新写，改编自 `Runner-Bridging-Header.h` | 去掉了 `GeneratedPluginRegistrant.h`（旧插件注册）和 `dsh_phone_self_runner.h`（dsh-go 专属）；其余 import 不变 |

### ISHRuntime.swift 删了什么（逐项）

- `import Flutter`、`register(with:)`、`onListen`/`onCancel`、
  `FlutterMethodCall`/`FlutterResult`/`FlutterError`/`FlutterEventSink`/
  `FlutterMethodNotImplemented`、`handle(_:result:)`（含 `getLogs`/
  `logs`/`getLogSnapshot`/`status`/`ensureWorkspace`/`boot`/`stop`/
  `restart`/`reset` 的 channel 分发）——全部删除，改为下面的
  Swift API。
- `eventSink` → 两个闭包属性 `onStatusChange` / `onLogEntry`，
  主队列投递，不引入 Combine。
- `ptyOutputSink`（loopback 服务的 raw PTY 字节出口）→ 删除。
  日志环仍收同一批字节的行切分；要字节流的会话用 ISHSession
  的 per-session handler。
- `status` 里的 6 个 loopback 诊断键（`loopbackRunning`、
  `loopbackPort`、`loopbackState`、`loopbackStartCalled`、
  `loopbackStartCount`、`loopbackError`）→ 删除。
- 3 处 `IShLoopbackService.shared.start()/stop()` 调用 → 删除
  （performBoot 两处、performReset 一处），连同直接 attached 的
  注释块。
- `@objc(DshIshRuntime)`、FlutterStreamHandler 遵循 → 删除；
  类改为 `public final class ISHRuntime: NSObject`，`shared` 改为 public。
- `error(_:_:)` helper 现在返回 `ISHError`（不再是 FlutterError）；
  错误码字符串全部不变（见 ISHError 注释里的完整列表）。
- `finish(result:value:)` → `finish(completion:error:)`；
  perform* 系列改为 completion 形式，public 层用
  `withCheckedThrowingContinuation` 包成 async/throws。
- 头注释重写：Flutter/Dart/Node 的描述改为纯 Swift 说明；
  "DSH gateway" 的说法改为 "terminal layer"（新 App 没有 gateway）；
  crash handler 的顺序要求保留（performBoot 自己装 handler，
  宿主自己的 handler 要先装，让 iSH 的经 g_prev 链上）。

### ObjC 文件的 4 行注释改动（仅注释，无行为变化）

为让 `grep Flutter` 在模块内（除本 README 的解释文字外）为零：

1. `ISHKernel.m:723`："this process also runs NodeMobile + DSH's JS
   heap + Flutter, so" → "this process also runs the host app's
   other runtimes, so"（匿名内存 cap 取 0.5 而非 0.8 的原因）。
2. `ISHShellExecutor.m:477-480`：SIGPIPE 注释里的 "Dart/Flutter
   already ignore SIGPIPE" → "Do not rely on the host runtime
   ignoring SIGPIPE; set it explicitly…"（行为不变：本来就是显式
   设置，与宿主是否忽略 SIGPIPE 无关）。
3. `ISHResourceGovernor.h:14`："NodeMobile + DSH's JS heap + Flutter"
   → "other host runtimes"。
4. `ISHResourceGovernor.h:71-72`："if Node or Flutter dominate
   background CPU" → "if other host work dominates background CPU"。

其余注释里残留的 loopback 提及（`ISHShellExecutor.h:224`、
`ISHShellExecutor.m:889`、`ISHKernel.h:102` 的历史注释）是注释，
不引用任何符号，保留原样。

### 脚本的 ISH_ARTIFACTS_DIR 覆盖（每脚本 4 行）

4 个 `.sh` 原来把产物写到 `$REPO_ROOT/app/ios/IShArtifacts`
（dsh-go 布局；`REPO_ROOT` 是 `third_party/ish/` 往上两级）。
本模块在 `<repo>/ish/` 下，`REPO_ROOT` 会算成模块根，默认路径
不对。各脚本在 `ARTIFACTS=...` 赋值后加了：

```bash
# zzuu-ssh: this module lives at <repo>/ish/, not the dsh-go repo root.
# Override the staging directory when the app target lives elsewhere
# (CI sets ISH_ARTIFACTS_DIR to the Xcode project's IShArtifacts dir).
ARTIFACTS="${ISH_ARTIFACTS_DIR:-$ARTIFACTS}"
```

默认值不变（在 dsh-go 树里跑行为不变）；`ISH_SRC`/`CACHE_DIR`/
`WORK_DIR`/`AOT_DIR` 仍落在模块下，是构建暂存，无需覆盖。

## 公开 Swift API

### ISHRuntime — 生命周期（单例）

```swift
public final class ISHRuntime: NSObject {
  public static let shared: ISHRuntime

  /// 状态字典：phase / booted / rootfsReady / rootfsVersion /
  /// kernelVersion / guestMemoryBytes / guestProcessCount /
  /// governors / error?（与旧 dsh/ish channel 的 status 同形，
  /// 减去 loopback 诊断键）
  public var status: [String: Any]

  /// 状态变化时调用（主队列；error 已压成 "code: message" 字符串）
  public var onStatusChange: (([String: Any]) -> Void)?
  /// 每条新日志 {seq, line, stream} 时调用（主队列）
  public var onLogEntry: (([String: Any]) -> Void)?

  public func getLogs(lines: Int = 100) -> [String]
  public func getLogSnapshot(lines: Int = 100) -> (entries: [[String: Any]], throughSeq: Int)
  public func ensureWorkspace() throws  // 建 /home/workspace 宿主目录并绑定挂载；不是 lifecycle 操作，不受 ish_busy 限制
  public func boot() async throws      // 幂等；已 boot 时原地修树后返回成功
  public func stop() async throws      // 幂等；5s 停不下来抛 ish_stop_blocked
  public func restart() async throws   // 未 boot 时等于 boot
  public func reset(keepUserData: Bool = false) async throws
}

/// 错误码与旧 channel 完全一致（ish_busy、ish_workspace_missing、
/// ish_rootfs_*、ish_boot_*、ish_stop_blocked、ish_reset_failed…），
/// 完整列表见 ISHRuntime.swift 里 ISHError 的注释。
public struct ISHError: Error, LocalizedError, Equatable {
  public let code: String
  public let message: String
}
```

Phase 状态机（不变）：notInstalled / installing / installed /
booting / running / stopping / stopped / stopBlocked / error。
Lifecycle 调用串行化：第二个在途调用抛 `ish_busy`。
Lifecycle 方法可从任意队列调用（dispatchLifecycle 先弹回主队列
再判 busy）；工作在后台队列跑，continuation 在主队列恰好恢复一次。

硬规则（ISHKernel.h，原文照搬）：PID 1 是永不退出的 supervisor；
stopGuest 只杀 pid >= 2，永不杀 pid 1、永不调 halt_system/_exit；
boot 单向，第二次 bootWithRootPath: 是返回 0 的 no-op；boot 前必须
先装 crash handler（否则 kernel 以 -3 拒绝），performBoot 自己装。

### ISHSession — 一个本地 PTY 会话（新写）

```swift
public final class ISHSession {
  public let id: String            // UUID，内核按此路由
  public private(set) var pid: Int32?
  public private(set) var isClosed: Bool
  public var onOutput: ((Data) -> Void)?   // 主队列，每批该会话的 PTY 字节；start() 之前设好
  public var onExit: ((Int) -> Void)?      // 主队列，guest 退出时的解码退出码
  public static var maxSessions: Int        // 8（ISHPtyMaxSessions）
  public static var liveSessionCount: Int

  public init()
  public func start(command: [String] = ["/bin/bash"], cols: Int = 80, rows: Int = 24) throws
  public func sendInput(_ data: Data)
  public func sendInput(_ string: String)
  public func resize(cols: Int, rows: Int)  // 发 SIGWINCH
  public func drainOutput() -> Data         // 无 handler 时才用；与 onOutput 二选一
  public func exitCode() -> Int?            // 未退出时 nil
  public func close()                       // 幂等；只杀本会话的 guest 进程组，永不碰 pid 1
}

/// executeCommand 返回码的映射：-1 未 boot、-2 空命令、-3 启动超时、
// -4 创建失败、-5 到达 8 会话上限；另有 .alreadyStarted。
public enum ISHSessionError: Error, LocalizedError { ... }
```

会话单次使用：close() 后开新会话用新的 ISHSession；deinit 会
close()。`start()` 建议在主队列调（退出通知在主队列投递；
onExit 是便利，`exitCode()` 轮询永远可用）。

### 最短用法

```swift
Task { @MainActor in
  let runtime = ISHRuntime.shared
  runtime.onStatusChange = { status in print("ish phase:", status["phase"] ?? "?") }
  do {
    try await runtime.boot()
  } catch {
    print("boot failed:", error)
    return
  }

  let session = ISHSession()
  session.onOutput = { data in
    // 接到 SwiftTerm 视图（与远程 SSH 终端同一个终端页）
    print(String(decoding: data, as: UTF8.self), terminator: "")
  }
  session.onExit = { code in print("shell exited:", code) }
  do {
    try session.start()  // /bin/bash，80x24
  } catch {
    print("start failed:", error)
    return
  }

  session.resize(cols: 120, rows: 40)      // 按 SwiftTerm 视图的实际尺寸
  session.sendInput("echo hello from iSH\n")
  session.sendInput("ls\n")

  // 终端页消失时：
  // session.close()
  // try await runtime.stop()
}
```

## 构建产物：AOT 库和 rootfs zip 怎么来

**不入库**：`alpine-rootfs.zip`（约 167MB）和 `libish_aot.a`
（约 47MB）是构建产物，不要复制进仓库；CI 每次编出来（或下载
后校验）。

### libish_aot.a —— 两种路子

1. **下载（推荐，复用已验过的）**：`third_party/ish/build-aot.sh`
   的下载模式，按 `aot-manifest.json` 的 download 块取：
   `https://github.com/CN00K/dsh-go/releases/download/aot-minimal-1f3bb5a0/libish_aot.a`，
   验 SHA256 `950fe2c46be148d45fa024833ca722652ef139e221dd1cecd032efee7e387648`
  （47,947,640 字节），放进 `IShArtifacts/lib/`。
   ```bash
   shasum -a 256 IShArtifacts/lib/libish_aot.a
   # 必须等于 950fe2c46be148d45fa024833ca722652ef139e221dd1cecd032efee7e387648
   ```
   清单里的 6 张镜像（busybox、libcrypto、libssl、musl、pcre2、zlib，
   abi `1f3bb5a0`）与 dsh-go 构建 56 同一份。
2. **重编**：`third_party/ish/record-aot.sh` 重录镜像（耗时，
   需先 boot 成功的 guest + 训练负载），再跑 `build-aot.sh`
   组装。只在要换镜像/升 Alpine 时走这条。

### alpine-rootfs.zip —— 打包

```bash
ISH_ARTIFACTS_DIR="$PWD/<App>/IShArtifacts" third_party/ish/prepare-rootfs.sh
# 产出 IShArtifacts/alpine-rootfs.zip + IShArtifacts/rootfs-manifest.json
```

脚本从 pin 的 iSH tarball 建 fakefs 树、装
`rootfs-packages.txt` 的包（bash、git、python3、node 等）、
写 meta.db，最后 zip。幂等（manifest 匹配时跳过）。
把 `alpine-rootfs.zip` 加进 App target 的 bundle 资源
（`RootfsManager.resolveZipURL` 按 `Bundle.main.url(forResource:
"alpine-rootfs", withExtension: "zip")` 找它；找不到抛
`ish_rootfs_missing`）。

### IShArtifacts（静态库 + 头文件）

```bash
ISH_ARTIFACTS_DIR="$PWD/<App>/IShArtifacts" third_party/ish/build-ish.sh
# 产出 IShArtifacts/lib/{libish.a,libish_emu.a,libfakefs.a}
#       IShArtifacts/include/ish/...（内核/emu/fs 头文件）
#       IShArtifacts/vdso/arm64/libvdso.so.elf
#       IShArtifacts/ish-manifest.json
```

前置（macOS runner）：Xcode 16 + brew 的 llvm、ninja、
libarchive、meson + python3。**只要真机 arm64，不编模拟器**
（iSH 设计如此；build-ish.sh 对 --simulator 是硬错误）。
iOS 部署目标 15.0（与 dsh-go 的 Runner 一致）。

## Xcode 构建设置（抄自 dsh-go Runner 的 pbxproj，路径按新 App 改）

把 `Sources/` 里的全部 `.swift` 与 `.h`/`.m` 加进 App target；
`alpine-rootfs.zip` 加进 bundle 资源；`IShArtifacts/` 放在
`<App>/IShArtifacts/`（与 `ISH_ARTIFACTS_DIR` 一致）。

| 设置 | 值 |
|---|---|
| `SWIFT_OBJC_BRIDGING_HEADER` | `ish/ISHBridgingHeader.h`（相对工程的路径） |
| `HEADER_SEARCH_PATHS` | `$(inherited)`、`$(SRCROOT)/<App>/IShArtifacts/include`、`$(SRCROOT)/<App>/IShArtifacts/include/ish`（第二条必需：内核头文件互相 include 用仓根相对路径，如 `#include "fs/tty.h"`） |
| `LIBRARY_SEARCH_PATHS` | `$(inherited)`、`$(SRCROOT)/<App>/IShArtifacts/lib` |
| `GCC_PREPROCESSOR_DEFINITIONS` | `$(inherited)`、`GUEST_ARM64=1`、`ISH_INTERNAL=1`（缺后者时 `fs/fake.h` 编译报 `#error "for internal use only"`） |
| `OTHER_LDFLAGS` | `$(inherited)`、`-lish_emu`、`-lish`、`-lfakefs`、`-lsqlite3`、`-lz`、`-lresolv`，外加 `-force_load "$(SRCROOT)/<App>/IShArtifacts/lib/libish_aot.a"`（AOT 镜像靠 constructor 自注册，不 force_load 会被链接器整个丢掉） |
| `CLANG_ENABLE_OBJC_ARC` | `YES`（ISHKernel.m 要求；无 ARC 时 autoreleased 静态量会悬空） |
| `IPHONEOS_DEPLOYMENT_TARGET` | `15.0` |
| 链接的系统库 | `libsqlite3.tbd`（bridging header 里的 `<sqlite3.h>` 需要）、`libz.tbd`（ISHZip 用 libz） |

Swift 版本：5.0+（`switch` 表达式写法需 Swift 5.9+ / Xcode 15+）。

## 排除了什么及原因

- **`IShLoopbackService.swift`**（dsh-go 的 Node 引擎 HTTP/WS 桥，
  `/ish/pty`、`/ish/exec`）：新 App 没有 Node 引擎，终端直连
  ISHKernel 的 session API；loopback 的 per-session 路由由
  ISHSession 接替，log ring 仍由 ISHRuntime 的 outputCallback 供。
- **其他 Runner 插件**（EngineChannel、FilesPlugin、Browser*、
  IOSPhone* 等）：都是 dsh-go/Flutter 专属，与 iSH 无关。
- **任何 Dart 代码**：新 App 是纯 SwiftUI。
- **已编好的 rootfs zip / libish_aot.a**：构建产物，见"构建产物"。
- **ISHShellExecutor 的 worker API**（`ISHShellExecutor (Worker)`、
  `ISHWorkerShell`）：文件已复制（ISHKernel.m 依赖它），但新 App
  v1 用不到——本地终端只走 ISHSession 的 PTY 会话；agent 式的一
  次性命令以后再接。

## 复核（这台 VM 上已做，无 Swift 工具链）

- **逐文件 diff**：`ISHRuntime.swift` 与原文的 diff 共 610 行，
  逐项核对，全部是上文"删了什么"列出的改动，无其他逻辑改动；
  `RootfsManager.swift` 与原文 `cmp` 逐字节相同；
  12 个 ObjC 文件与原文的 diff 只有上述 4 行注释；
  4 个 `.sh` 与原文的 diff 只有 `ISH_ARTIFACTS_DIR` 覆盖块；
  其余 `third_party/ish` 文件（`.py`、`.txt`、`.json`、`.diff`）
  全部 `cmp` 逐字节相同。
- **Flutter 残留 grep**：`grep -rn "Flutter\|MethodChannel\|FlutterResult\|FlutterError\|registrar" Sources/ third_party/ ish/ISHBridgingHeader.h`
  → 零命中（本 README 的解释文字除外）。`IShLoopbackService` 在
  Swift 代码中零引用；ObjC 文件里只剩 3 处历史注释提及。
- **符号核对**：新 Swift 代码用到的每个符号都在复制的头文件/
  Swift 文件里存在：ISHKernel 的全部 session/lifecycle API
  （`executeCommand:pid:sessionId:fsContext:cols:rows:`、
  `setPtyOutputHandler:forSession:`、`sendInput:sessionId:`、
  `setTerminalSize:rows:sessionId:`、`drainOutputForSession:`、
  `closePtySession:`、`ptySessionCount`、`exitCodeForGuestPid:`、
  `getGuestProcessCount:anonBytes:`、`resourceGovernorStatus`、
  `bindMountPath:toHostPath:readOnly:`、`bootWithRootPath:`、
  `stopGuest`、`resetRootfsWhileBooted`、`isBooted`、
  `outputCallback`、`shared`）、`ISHGuestExitedNotification`、
  `ISHDecodeWaitStatus`、`ISHPtyMaxSessions`、
  `ish_crash_handler_install`、`ish_fakefs_meta_register_subtree`/
  `path_exists`/`prune_dead_paths`、`ish_zip_inflate_raw`、
  RootfsManager 的全部被调 API 与 RootfsError 的 5 个 case。
- **finish 恰好一次审计**：新 ISHRuntime 里 19 处 `finish` 调用，
  沿 performBoot/performStop/performRestart/performReset 的每条
  路径走了一遍——每条路径恰好命中一次 finish（失败分支 return
  前调、成功分支末尾调；performRestart 未 boot 时转调 performBoot，
  只调一次）；dispatchLifecycle 的 `ish_busy` 路径直接调
  completion，不经过 finish。
- **未核对**：没有编译（本 VM `which swift` 为空）；脚本没有跑过
  （要 macOS + Xcode + brew 依赖）；没有真机验证。

## CI 验证清单（macOS runner + 真机）

```bash
# 0. 前置：Xcode 16；brew install llvm ninja libarchive meson
# 1. 产出 IShArtifacts（三个脚本；IShArtifacts 落在 App target 旁）
export ISH_ARTIFACTS_DIR="$PWD/<App>/IShArtifacts"
third_party/ish/build-ish.sh
third_party/ish/build-aot.sh          # 或下载 libish_aot.a 后验 SHA256（见上）
third_party/ish/prepare-rootfs.sh
ls IShArtifacts/lib/                  # libish.a libish_emu.a libfakefs.a libish_aot.a
ls IShArtifacts/alpine-rootfs.zip
# 2. 编 App（未签名，只验编译 + 链接；<App> 是未来仓库的工程名）
xcodebuild -project <App>.xcodeproj -scheme <App> \
  -destination 'generic/platform=iOS' -configuration Release \
  CODE_SIGNING_ALLOWED=NO build
```

通过标准：`xcodebuild` 退出 0，无 error（warning 先记下，
与 iSH 无关的以后再清）。注意：未签名编过 ≠ 能装能跑，
签名/安装/设备能力只能真机证明。

真机测试（ESign/AltStore 侧载后，iPhone 真机，arm64）：

1. 打开 App → 本地终端页：phase 应走
   notInstalled → installing → booting → running；`status` 里
   `kernelVersion` 为 `0fd17a13`，`rootfsReady` 为 true。
2. 开 bash：应出现提示符；跑 `echo hello`、`ls`、`uname -a`
   （应为 aarch64 Linux）、`pwd`。
3. 发输入、改尺寸（转屏或调终端大小后跑 `stty size`，
   应与视图尺寸一致）。
4. 再开一个会话：两个会话同时活着（上限 8）。
5. `stop()` → phase stopped；不重启 App 再开会话，应能直接用。
6. `restart()` 后会话能重开。
7. `reset(keepUserData: true)` → 下次 boot 后 /root 内容还在；
   `reset(keepUserData: false)` → 全新 rootfs。
8. 从多任务杀掉 App 再进：boot 应走已安装路径直接 running。
9. `getLogs` 能看到启动日志；`status` 的 `guestProcessCount` /
   `guestMemoryBytes` 有数。
