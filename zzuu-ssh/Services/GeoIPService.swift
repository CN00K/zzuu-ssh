//  zzuu-ssh — IP 来源地识别（v2）：优先离线库，不把 IP 发给第三方
//
//  策略（按 v1 Server.swift 预留注释）：
//  1. 离线库优先：db-ip 免费 country 库（dbip-country-lite，CSV，三列
//     startIP,endIP,countryCode），每月一版，文件名带年月
//     （https://download.db-ip.com/free/dbip-country-lite-YYYY-MM.csv.gz，
//     不用注册就能下）。本工程 Resources/dbip-country-lite.csv 就是 2026-11 版
//     （732,796 行，IPv4 362,998 + IPv6 369,798 段，实测已排好序、无重叠，
//     可二分查找）。更新时重新下载、解压、替换同名文件即可，代码不用改。
//     离线库只到国家级：region / city 没有离线数据，留空。
//  2. 在线备选：ip-api.com 免费档（http://ip-api.com/json/{ip}?fields=...，不用 key，
//     能给到国家/地区/城市）。只有离线库没文件、或离线查不到时才走这一步。
//     注意：免费档只支持 http，ATS 默认会拦——v3 CI 需在 Info.plist 给
//     ip-api.com 加 NSExceptionDomains 例外（或确认 ATS 配置），否则在线备选
//     永远走不通；离线库不受影响。
//  3. host 可能是域名：先在后台线程 DNS 解析成 IP 再查（getaddrinfo）。
//     IP 字面量跳过 DNS。
//  4. 归属地缓存 30 天：locationUpdatedAt 在 30 天内不重复查；确实查不到
//     （离线、在线都报无数据）时也把 locationUpdatedAt 记成现在，避免每次
//     打开列表都重试。DNS 解析失败不算“确实查不到”（第 10 轮 M04）：
//     断网/DNS 瞬时故障时封存 30 天，等于一次抖动一个月没归属地。
//
//  线程：解析 / 查库 / 联网全在后台线程（URLSession 与 getaddrinfo 本来就不占
//  主线程；CSV 首次加载也在后台懒加载一次）。lookupIfStale 只读传入的值、
//  只返回结果，不碰 SwiftData 对象；写回由调用方在主线程做（见 ServerRowView）。
//  列表滚动不卡：行出现时才触发（.task），同一台服务器同时只查一次（inFlight）。

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 结果

/// 一次归属地查询的结果。displayString 是行上显示的串（国家 地区 城市，缺的跳过）。
struct GeoIPResult {
    /// ISO alpha-2 国家码，如 "CN"；离线查不到 / 在线失败时为 nil。
    var countryCode: String?
    /// 国家中文名（Locale 查 regionCode 得到；离线库只有国家码，名字现算）。
    var country: String?
    /// 地区（如省/州），只有在线备选能给，离线时为 nil。
    var region: String?
    /// 城市，只有在线备选能给，离线时为 nil。
    var city: String?

    var displayString: String? {
        let parts = [country, region, city].compactMap { $0 }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Provider 协议

/// 归属地数据源：离线库与在线接口都实现它，GeoIPService 按顺序试。
/// v3 要换库（例如放进 GeoLite2 .mmdb 文件）时，再加一个实现本协议的
/// provider 插到 providers 列表前面即可，不用改调用方。
protocol GeoIPProvider {
    /// 按 IP 字面量查；查不到返回 .notFound，让调用方试下一个 provider。
    /// (第 8 轮 L-09) 返回三态，不再是 Optional：限流 / 断网这类暂时的失败
    /// 是 .transientFailure，调用方不能把它当“真没数据”记 30 天不再试，
    /// 否则一次 transient 限流就封存一个月。
    func lookup(ip: String) async -> GeoIPProviderResult
}

/// provider 的查找结果：查到 / 确实没数据 / 暂时的失败（限流、断网）。
enum GeoIPProviderResult {
    case found(GeoIPResult)
    case notFound
    case transientFailure
}

// MARK: - 离线 provider：db-ip country-lite CSV，二分查找

/// IPv6 地址（两个 UInt64）：Swift 标准库没有 UInt128，用高低两段拼，
/// 自己实现 Comparable，排序与二分查找都靠它。
private struct IPv6Address: Comparable {
    var high: UInt64
    var low: UInt64

    static func < (a: IPv6Address, b: IPv6Address) -> Bool {
        if a.high != b.high { return a.high < b.high }
        return a.low < b.low
    }
}

private struct IPv4Range {
    var start: UInt32
    var end: UInt32
    var countryCode: String
}

private struct IPv6Range {
    var start: IPv6Address
    var end: IPv6Address
    var countryCode: String
}

/// db-ip country-lite CSV：每行 `startIP,endIP,CC`，文件已按 start 排好序。
/// 首次查询时在后台线程一次性读进内存（约 73 万段），之后常驻、只查不写。
/// 文件缺失（例如协调人还没把 Resources 加进 target）时静默返回 nil，
/// 调用方自动降级到在线备选。
final class OfflineGeoIPProvider: GeoIPProvider {
    static let shared = OfflineGeoIPProvider()

    private let lock = NSLock()
    private var v4Ranges: [IPv4Range]?
    private var v6Ranges: [IPv6Range]?
    private var loadFailed = false
    /// 正在跑的首次加载任务：并发进来的查询等同一个任务，不各解析一份 CSV。
    private var loadTask: Task<Bool, Never>?

    private init() {}

    func lookup(ip: String) async -> GeoIPProviderResult {
        let loaded = await loadIfNeeded()
        guard loaded else { return .notFound }
        if let v4 = parseIPv4(ip) {
            return lookupIPv4(v4).map { .found($0) } ?? .notFound
        }
        if let v6 = parseIPv6(ip) {
            return lookupIPv6(v6).map { .found($0) } ?? .notFound
        }
        return .notFound
    }

    // MARK: 加载（后台线程，只做一次）

    private func loadIfNeeded() async -> Bool {
        lock.lock()
        if v4Ranges != nil { lock.unlock(); return true }
        if loadFailed { lock.unlock(); return false }
        if let inFlight = loadTask {
            // 已有加载在跑：等同一个任务，不再各解析一份 32MB CSV
            //（第 2 轮审计 #10a；旧写法只锁了最后赋值，并发首次查询各解析一次）。
            lock.unlock()
            return await inFlight.value
        }
        // 文件 IO + 73 万行解析放后台线程，不占主线程。
        // 解析完在任务内就把结果写好（loadTask 完成时 v4Ranges 已就绪），
        // 等同一个任务的调用方拿到 true 后直接能用，不用再等赋值。
        let task = Task.detached(priority: .utility) { [weak self] () -> Bool in
            guard let self else { return false }
            guard let url = Bundle.main.url(forResource: "dbip-country-lite", withExtension: "csv"),
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                self.lock.lock()
                self.loadFailed = true
                self.lock.unlock()
                return false
            }
            var v4: [IPv4Range] = []
            var v6: [IPv6Range] = []
            v4.reserveCapacity(370_000)
            v6.reserveCapacity(370_000)
            for line in text.split(separator: "\n") {
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count == 3 else { continue }
                let code = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard code.count == 2, code != "ZZ" else { continue }
                if let start = Self.parseIPv4(String(fields[0])),
                   let end = Self.parseIPv4(String(fields[1])) {
                    v4.append(IPv4Range(start: start, end: end, countryCode: code))
                } else if let start = Self.parseIPv6(String(fields[0])),
                          let end = Self.parseIPv6(String(fields[1])) {
                    v6.append(IPv6Range(start: start, end: end, countryCode: code))
                }
            }
            self.lock.lock()
            self.v4Ranges = v4
            self.v6Ranges = v6
            self.lock.unlock()
            return true
        }
        loadTask = task
        lock.unlock()
        let ok = await task.value
        lock.lock()
        loadTask = nil
        lock.unlock()
        return ok
    }

    // MARK: 查询（二分查找：找 start <= ip 的最后一段，再验 ip <= end）

    private func lookupIPv4(_ ip: UInt32) -> GeoIPResult? {
        guard let ranges = v4Ranges, !ranges.isEmpty else { return nil }
        var lo = 0
        var hi = ranges.count - 1
        var found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if ranges[mid].start <= ip {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard found >= 0, ip <= ranges[found].end else { return nil }
        return GeoIPResult(countryCode: ranges[found].countryCode,
                           country: Self.countryName(for: ranges[found].countryCode))
    }

    private func lookupIPv6(_ ip: IPv6Address) -> GeoIPResult? {
        guard let ranges = v6Ranges, !ranges.isEmpty else { return nil }
        var lo = 0
        var hi = ranges.count - 1
        var found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if ranges[mid].start <= ip {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard found >= 0, ip <= ranges[found].end else { return nil }
        return GeoIPResult(countryCode: ranges[found].countryCode,
                           country: Self.countryName(for: ranges[found].countryCode))
    }

    // MARK: 解析

    static func parseIPv4(_ string: String) -> UInt32? {
        let parts = string.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            // 严格校验：只认 ASCII 十进制数字（UInt32 本身会接受前导 "+"，
            // 须先拦掉）；前导 0 不接受——"010" 按 inet 语义是八进制 8，
            // 不是十进制 10（旧写法 UInt32("010") 得 10，第 2 轮审计 #18）。
            // "0" 本身合法。
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let byte = UInt32(part), byte <= 255 else { return nil }
            value = (value << 8) | byte
        }
        return value
    }

    /// 支持 "::" 压缩与完整 8 组两种写法；不支持 IPv4 映射（::ffff:1.2.3.4）
    /// 这种边缘写法，遇到返回 nil（走在线备选）。
    fileprivate static func parseIPv6(_ string: String) -> IPv6Address? {
        let s = string.lowercased()
        guard s.contains(":") else { return nil }
        // "::" 最多出现一次；先按它切成前后两段。
        let halves = s.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func groups(_ part: String) -> [UInt16]? {
            if part.isEmpty { return [] }
            var out: [UInt16] = []
            // 不省略空段：":2"、"1:"、":::" 这类写法会产出空段，必须拒绝
            //（旧写法 split 默认丢空段，"1:::2" 被当成 "1::2"，
            // ":::" 被当成 "::"，第 2 轮审计 #18）。
            // 每段只认 ASCII 十六进制数字（UInt16 本身会接受前导 "+"，须先拦掉）。
            for piece in part.split(separator: ":", omittingEmptySubsequences: false) {
                guard !piece.isEmpty,
                      piece.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      let value = UInt16(piece, radix: 16) else { return nil }
                out.append(value)
            }
            return out
        }
        // 头段解析失败不能静默当空（旧写法 `?? []` 会把 "gggg::1" 当成 "::1"）。
        guard let head = groups(halves[0]) else { return nil }
        var tail: [UInt16] = []
        if halves.count == 2 {
            guard let t = groups(halves[1]) else { return nil }
            tail = t
        }
        let missing = 8 - head.count - tail.count
        guard missing >= 0, halves.count == 2 || missing == 0 else { return nil }
        let all = head + [UInt16](repeating: 0, count: missing) + tail
        guard all.count == 8 else { return nil }
        var high: UInt64 = 0
        var low: UInt64 = 0
        for i in 0..<4 { high = (high << 16) | UInt64(all[i]) }
        for i in 4..<8 { low = (low << 16) | UInt64(all[i]) }
        return IPv6Address(high: high, low: low)
    }

    /// 国家码 → 中文国家名（系统 Locale 自带，不用自己维护 249 行对照表）。
    static func countryName(for code: String) -> String? {
        Locale(identifier: "zh_CN").localizedString(forRegionCode: code)
    }

    private func parseIPv4(_ string: String) -> UInt32? { Self.parseIPv4(string) }
    private func parseIPv6(_ string: String) -> IPv6Address? { Self.parseIPv6(string) }
}

// MARK: - 在线备选：ip-api.com 免费档（不用 key）

/// 免费档只支持 http（https 要付费），见文件头 ATS 提醒。
/// 限流约 45 次/分钟：列表只有缓存过期才查，正常用打不到上限。
final class IPApiGeoIPProvider: GeoIPProvider {
    static let shared = IPApiGeoIPProvider()

    private struct Response: Decodable {
        var status: String
        var country: String?
        var countryCode: String?
        var regionName: String?
        var city: String?
    }

    private init() {}

    func lookup(ip: String) async -> GeoIPProviderResult {
        guard let url = URL(string: "http://ip-api.com/json/\(ip)?fields=status,country,countryCode,regionName,city") else {
            return .notFound
        }
        do {
            // 状态码要验：429（限流）/ 403 时 body 是 HTML 错误页，
            // 不验就直接拿去 JSON 解码、失败按“查不到”处理，分不清是限流
            // 还是真没数据（第 2 轮审计 #10d）。
            // (第 8 轮 L-09) 非 200（429 限流在内）与网络错误是暂时的失败，
            // 不是“真没数据”：返回 .transientFailure，调用方不记 30 天封存。
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return .transientFailure
            }
            let decoded: Response
            do {
                decoded = try JSONDecoder().decode(Response.self, from: data)
            } catch {
                return .transientFailure
            }
            // ip-api 自己报 fail（私有 IP、无数据等）才是“真没数据”。
            guard decoded.status == "success" else { return .notFound }
            // 国家名优先用系统 Locale 的中文名；ip-api 给的是英文名，只作兜底。
            let country = decoded.countryCode.flatMap(OfflineGeoIPProvider.countryName) ?? decoded.country
            return .found(GeoIPResult(countryCode: decoded.countryCode,
                               country: country,
                               region: decoded.regionName,
                               city: decoded.city))
        } catch {
            return .transientFailure
        }
    }
}

/// lookupIfStale 的返回：查到了 / 缓存还有效不用查 / 过期了但两路都查不到。
/// (第 8 轮 L-09) transientFailure：两路都没查到，但至少一路是暂时的失败
///（限流、断网），调用方不记尝试时间——下次行出现时再试，别封存 30 天。
enum GeoIPLookupOutcome {
    case upToDate
    case found(GeoIPResult)
    case notFound
    case transientFailure
}

// MARK: - 对外入口

/// 单例。调用方（ServerRowView）只调 lookupIfStale，拿回结果后在主线程写回
/// Server 并落盘；本类不持有 Server、不碰 ModelContext。
final class GeoIPService {
    static let shared = GeoIPService()

    /// 归属地缓存有效期：30 天。
    static let cacheLifetime: TimeInterval = 30 * 24 * 3600

    private let providers: [any GeoIPProvider] = [
        OfflineGeoIPProvider.shared,
        IPApiGeoIPProvider.shared,
    ]

    private let lock = NSLock()
    /// 正在查的服务器 id：同一台同时只查一次，列表滚动反复触发 .task 也不重复查。
    private var inFlight = Set<UUID>()

    /// 瞬时失败的短记忆（第 9 轮 L-05）：限流/断网不记 30 天长缓存，
    /// 但同一台 5 分钟内不再重复 DNS + 走两路 provider；与 30 天
    /// 长缓存分开记。
    private var transientFailedAt: [UUID: Date] = [:]
    /// 瞬时失败短记忆的有效期（秒）。
    private static let transientFailureMemory: TimeInterval = 5 * 60

    private init() {}

    /// 缓存过期（或从未查过）时查一次；缓存有效返回 .upToDate，正在查也按
    /// .upToDate 处理（等那一次查完写回）；两路都查不到返回 .notFound，
    /// 调用方此时应只记一次尝试时间（ServerStore.markLocationAttempt），
    /// 30 天内不再重试，而不是每次打开列表都重新 DNS + 联网。
    /// 参数都按值传，不直接读 SwiftData 对象，避免跨线程碰 @Model。
    func lookupIfStale(
        host: String,
        serverID: UUID,
        location: String?,
        countryCode: String?,
        locationUpdatedAt: Date?
    ) async -> GeoIPLookupOutcome {
        if let updated = locationUpdatedAt,
           Date().timeIntervalSince(updated) < Self.cacheLifetime {
            return .upToDate
        }
        lock.lock()
        if inFlight.contains(serverID) {
            lock.unlock()
            return .upToDate
        }
        // (第 9 轮 L-05) 5 分钟内刚瞬时失败过：直接返回，不再 DNS + 联网。
        if let failedAt = transientFailedAt[serverID],
           Date().timeIntervalSince(failedAt) < Self.transientFailureMemory {
            lock.unlock()
            return .transientFailure
        }
        inFlight.insert(serverID)
        lock.unlock()
        defer {
            lock.lock()
            inFlight.remove(serverID)
            lock.unlock()
        }
        // (第 10 轮 M04) DNS 解析失败按瞬时失败处理，不返回 .notFound：
        // resolve 分不清 NXDOMAIN 与断网/DNS 抖动/5 秒超时，旧写法一律
        // .notFound，调用方记尝试时间封存 30 天。代价：域名打错的服务器
        // 会按 5 分钟短记忆节奏在行出现时重试（inFlight + 短记忆限流，
        // 不会刷爆），宁可多试几次也不误封一个月。
        guard let ip = await Self.resolve(host: host) else {
            lock.lock()
            transientFailedAt[serverID] = Date()
            lock.unlock()
            return .transientFailure
        }
        // (第 8 轮 L-09) 两路都没查到时分清“真没数据”与“暂时失败”：
        // 只有真没数据才返回 .notFound（调用方记 30 天不再试）；限流/
        // 断网返回 .transientFailure，调用方不记尝试时间。
        var sawTransientFailure = false
        for provider in providers {
            switch await provider.lookup(ip: ip) {
            case .found(let result):
                // 查到了就把短记忆清掉（第 9 轮 L-05）：下次缓存过期后
                // 重新查时不受旧的失败记录影响。
                lock.lock()
                transientFailedAt.removeValue(forKey: serverID)
                lock.unlock()
                return .found(result)
            case .notFound:
                continue
            case .transientFailure:
                sawTransientFailure = true
            }
        }
        // (第 9 轮 L-05) 瞬时失败记一笔短记忆：调用方不记 30 天尝试时间，
        // 但 5 分钟内不再重复查。
        if sawTransientFailure {
            lock.lock()
            transientFailedAt[serverID] = Date()
            lock.unlock()
        }
        return sawTransientFailure ? .transientFailure : .notFound
    }

    // MARK: DNS 解析（后台线程）

    /// host 是 IP 字面量时直接返回；域名用 getaddrinfo 解析，取第一个地址。
    /// 失败返回 nil（不抛错，调用方按“查不到”处理）。
    /// 注意：getaddrinfo 的 C 指针用法与 sockaddr 解析细节未经真机编译核对，
    /// v3 CI 编译时核对（见文件头说明）；行为约定：只取第一个结果。
    /// (第 8 轮 L-09) DNS 解析 5 秒超时：getaddrinfo 在 DNS 异常时可能阻塞
    /// 很久，行消失取消 .task 后 detached 任务仍在跑。超时用 continuation +
    /// 一次性恢复门实现——TaskGroup 等结构化等待拦不住一个不响应取消的
    /// getaddrinfo（group 退出时会等它跑完）。超时后调用方先走，detached
    /// 的解析任务自己跑完、结果丢弃（一次解析一个任务，不累积，不是泄漏）。
    static func resolve(host: String) async -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // (第 19 轮 N02) 字面量判断前先剥括号、去 zone id：SSH 配置导入等入口
        // 可能带进 `[2001:db8::1]` 或 `fe80::1%eth0`，parseIPv6 认不出 `[` 与 `%`，
        // 不剥就走 DNS 分支、查不到归属地还按 .notFound 封存 30 天。DNS 分支仍用
        // 未剥的 trimmed（getaddrinfo 本来就接受 `%scope`，括号字面量走不到那一步）。
        var literal = trimmed
        if literal.hasPrefix("[") && literal.hasSuffix("]") && literal.count >= 2 {
            literal = String(literal.dropFirst().dropLast())
        }
        if let percentIndex = literal.firstIndex(of: "%") {
            literal = String(literal[..<percentIndex])
        }
        // IP 字面量不用 DNS。
        if OfflineGeoIPProvider.parseIPv4(literal) != nil { return literal }
        if OfflineGeoIPProvider.parseIPv6(literal) != nil { return literal }
        return await withCheckedContinuation { continuation in
            let gate = ResolveGate()
            Task.detached(priority: .utility) {
                let result = Self.resolveViaGetaddrinfo(trimmed)
                if gate.claim() { continuation.resume(returning: result) }
            }
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 5 * 1_000_000_000)
                if gate.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    /// getaddrinfo 的同步解析本体（从 resolve 里抽出来，供超时包装调用）。
    private static func resolveViaGetaddrinfo(_ host: String) -> String? {
        #if canImport(Darwin)
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0,
              let first = result,
              let addr = first.pointee.ai_addr else {
            return nil
        }
        defer { freeaddrinfo(result) }
        // 注意：withMemoryRebound 的指针只在闭包内有效，inet_ntop 必须在闭包里做完。
        if first.pointee.ai_family == AF_INET {
            return addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var inAddr = sin.pointee.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &inAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                return String(cString: buffer)
            }
        }
        if first.pointee.ai_family == AF_INET6 {
            return addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                var in6Addr = sin6.pointee.sin6_addr
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &in6Addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                    return nil
                }
                return String(cString: buffer)
            }
        }
        return nil
        #else
        return nil
        #endif
    }
}

/// 一次性恢复门：DNS 解析与超时两个 detached 任务抢恢复 continuation，
/// 只让先到的那一个恢复（第 8 轮 L-09）。
private final class ResolveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    /// 抢到恢复权返回 true，晚到的返回 false（直接丢弃结果）。
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }
}
