# zzuu-ssh

自己开发的 iOS SSH 客户端（替代已下架的 SSH Term Pro）：远程 SSH + 本地 iSH 终端二合一。Swift + SwiftUI，iOS-only，全部功能免费，没有内购。

> 许可证：GPLv3。App 里带了 iSH（GPLv3），按要求整个 App 开源。

## 目录

- `ish/` — 纯 Swift 的 iSH 模块（dsh-go 移植）：内核 0fd17a13 + Alpine 3.21 + AOT 6 张镜像；详见 `ish/README.md`
- `.github/workflows/ish-compile.yml` — GitHub Actions：推代码就在 macOS runner 上编 iSH 模块（编库 + Swift typecheck + ObjC 编译 + 链接检查）

## 用户要做的唯一一步

在 GitHub 上新建仓库 **`CN00K/zzuu-ssh`**，**公开**（GPLv3 开源），建好后告诉小弟一声。

推代码两种路（仓库建好后）：

1. **GitHub App**：在 App 安装里加上新仓库，然后走 push-files 推。
2. **PAT Contents API**：现有的 PAT 只授权了 `CN00K/dsh-go` 一个仓库，得重新授权（给新仓库 Contents 读写）才能用——不要拿旧 token 硬推。

## 状态

- iSH 纯 Swift 转换已完成（`ish/`，还没编译过——等 CI 在 macOS 上编 + 真机验）。
- 还没有 Xcode 工程 / App target：现在 CI 只证明模块能编、能链接，不是完整 App。
- 不上架、软件自己用：代码放 GitHub 公开仓库，ESign 侧载自用，不花 $99/年开发者账号，不用备案，不推广，不用 TestFlight。
