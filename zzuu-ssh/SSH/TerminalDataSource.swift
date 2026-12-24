//  zzuu-ssh — 统一终端数据源协议（远程 SSH 与本地 iSH 都实现它，终端页只认这个协议）

import Foundation

/// 终端页唯一依赖的数据源：远程 SSH shell 与本地 iSH shell 都实现它。
///
/// 流畅性约定（见各实现）：
/// - `output` 按“批”交付：SSH 是 NIO `channelRead` 收到的一批字节原样 yield，
///   iSH 是内核按批投递的 PTY 字节原样 yield；引擎层不逐字节拆、不做合并，
///   按帧合并是视图层的事。
/// - `output` 是单次迭代的流：`AsyncStream` 只能被迭代一次，终端页只订阅一次。
public protocol TerminalDataSource: AnyObject {

    /// 终端页标题栏显示的名字（远程是服务器名，本地固定 "本地 · iSH"）。
    var title: String { get }

    /// 远端 / 本地输出的字节流（单次迭代）。
    var output: AsyncStream<Data> { get }

    /// shell 退出 / 连接断开时回调（exit code，拿不到时为 nil；
    /// 断开原因中文文案，正常退出且无异常时为 nil）。
    /// 原因必须随回调一起给：以前只传退出码，认证后通道被关、shell
    /// 秒退、网络中断全被终端页显示成光秃秃的「已断开」，无从诊断。
    /// (第 3 轮 H01) 终局结果必须保存：会话先结束、handler 后注册时，
    /// 注册当下要在主线程重放一次终局结果，不能因为注册晚了就永远
    /// 收不到断开通知（页面会一直显示“已连接”）。同一 handler 只收
    /// 一次；设 nil 后再注册新 handler 会对新 handler 再重放一次。
    var onExit: ((Int?, String?) -> Void)? { get set }

    /// 向 shell 的 stdin 写原始字节（按键、粘贴等都走这里）。
    func send(_ data: Data)

    /// 终端尺寸变化时通知远端 / 本地 PTY。
    func resize(cols: Int, rows: Int)

    /// 关闭会话：发 EOF、关通道、关连接（本地会话则只关 PTY，不停 iSH 内核）。
    /// 幂等，可反复调用。
    func close()
}
