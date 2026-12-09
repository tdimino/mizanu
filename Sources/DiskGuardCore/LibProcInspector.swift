import Darwin
import Foundation

public struct ProcessWriteSample: Sendable, Equatable {
    public let key: ProcessKey
    public let logicalWrites: UInt64
    public let physicalWrites: UInt64
    public let name: String
    public let executablePath: String
    public let parentPid: Int32

    public init(
        key: ProcessKey,
        logicalWrites: UInt64,
        physicalWrites: UInt64,
        name: String,
        executablePath: String,
        parentPid: Int32
    ) {
        self.key = key
        self.logicalWrites = logicalWrites
        self.physicalWrites = physicalWrites
        self.name = name
        self.executablePath = executablePath
        self.parentPid = parentPid
    }
}

public struct OpenVnodeInfo: Sendable, Equatable {
    public let fd: Int32
    public let path: String
    public let size: UInt64
    public let isWritable: Bool
    public let isReadOnly: Bool
    public let isRegularFile: Bool

    public init(
        fd: Int32,
        path: String,
        size: UInt64,
        isWritable: Bool,
        isReadOnly: Bool,
        isRegularFile: Bool
    ) {
        self.fd = fd
        self.path = path
        self.size = size
        self.isWritable = isWritable
        self.isReadOnly = isReadOnly
        self.isRegularFile = isRegularFile
    }
}

public enum ProcessControlResult: Sendable, Equatable {
    case success
    case protectedProcess(String)
    case processMismatchOrExited
    case permissionDenied
    case failed(Int32)
}

public final class LibProcInspector: @unchecked Sendable {
    // Empirically verified on macOS 15.6.1: vnode_fdinfowithpath.pfi.fi_openflags uses XNU FREAD/FWRITE bits,
    // NOT POSIX O_RDONLY(0)/O_WRONLY(1).
    private static let xnuFRead: UInt32 = 0x0001
    private static let xnuFWrite: UInt32 = 0x0002

    /// Critical macOS UI / session processes that must never be SIGSTOPped (freezing them wedges the desktop).
    private static let protectedProcessNames: Set<String> = [
        "launchd", "windowserver", "loginwindow", "dock", "finder",
        "systemuiserver", "controlcenter", "cfprefsd", "distnoted",
        "usernotificationcenter", "notificationcenter", "securityagent",
        "coreauthd", "lsd", "mds", "trustd", "diskguard"
    ]

    private struct CachedProcessMeta {
        let startAbsTime: UInt64
        let startTimeSec: UInt64
        let name: String
        let executablePath: String
        let parentPid: Int32
    }

    private let cacheLock = NSLock()
    private var metaCache: [Int32: CachedProcessMeta] = [:]

    public init() {}

    /// Enumerates all processes accessible to the current user and reads write counters.
    public func sampleAllProcesses() -> [ProcessWriteSample] {
        // proc_listallpids(buffer, byteSize) takes byte size and RETURNS PID COUNT (not bytes).
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }

        var capacity = Int(estimatedCount) + 128
        var pids: [pid_t] = []
        var actualCount: Int32 = 0

        for _ in 0..<3 {
            pids = [pid_t](repeating: 0, count: capacity)
            let byteCapacity = Int32(min(capacity * MemoryLayout<pid_t>.stride, Int(Int32.max)))
            actualCount = pids.withUnsafeMutableBufferPointer { buf in
                proc_listallpids(buf.baseAddress, byteCapacity)
            }
            if actualCount <= 0 { return [] }
            if Int(actualCount) < capacity {
                break
            }
            capacity *= 2
        }

        let count = min(Int(actualCount), pids.count)
        var samples: [ProcessWriteSample] = []
        samples.reserveCapacity(count)
        var seenPids = Set<Int32>(minimumCapacity: count)

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            seenPids.insert(pid)
            if let sample = sampleProcess(pid: pid) {
                samples.append(sample)
            }
        }

        // Prune exited PIDs from the metadata cache.
        cacheLock.lock()
        if metaCache.count > seenPids.count + 128 {
            metaCache = metaCache.filter { seenPids.contains($0.key) }
        }
        cacheLock.unlock()

        return samples
    }

    public func sampleProcess(pid: pid_t) -> ProcessWriteSample? {
        var rusage = rusage_info_v6()
        let rusageResult = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V6, rebound)
            }
        }
        guard rusageResult == 0 else { return nil }

        let startAbs = rusage.ri_proc_start_abstime

        // Fast path: reuse cached immutable process metadata if (pid, startAbsTime) matches.
        cacheLock.lock()
        let cached = metaCache[pid]
        cacheLock.unlock()

        if let cached, cached.startAbsTime == startAbs {
            let key = ProcessKey(pid: pid, startTimeSec: cached.startTimeSec, startAbsTime: startAbs)
            return ProcessWriteSample(
                key: key,
                logicalWrites: rusage.ri_logical_writes,
                physicalWrites: rusage.ri_diskio_byteswritten,
                name: cached.name,
                executablePath: cached.executablePath,
                parentPid: cached.parentPid
            )
        }

        var bsd = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bsdResult = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize)
        guard bsdResult == bsdSize else { return nil }

        let execPath = executablePath(for: pid) ?? ""
        let commName = extractCString(from: &bsd.pbi_name)
        let fallbackName = extractCString(from: &bsd.pbi_comm)
        let displayName: String
        if !execPath.isEmpty {
            displayName = (execPath as NSString).lastPathComponent
        } else if !commName.isEmpty {
            displayName = commName
        } else if !fallbackName.isEmpty {
            displayName = fallbackName
        } else {
            displayName = "PID \(pid)"
        }

        let meta = CachedProcessMeta(
            startAbsTime: startAbs,
            startTimeSec: bsd.pbi_start_tvsec,
            name: displayName,
            executablePath: execPath,
            parentPid: Int32(bsd.pbi_ppid)
        )
        cacheLock.lock()
        metaCache[pid] = meta
        cacheLock.unlock()

        let key = ProcessKey(pid: pid, startTimeSec: bsd.pbi_start_tvsec, startAbsTime: startAbs)
        return ProcessWriteSample(
            key: key,
            logicalWrites: rusage.ri_logical_writes,
            physicalWrites: rusage.ri_diskio_byteswritten,
            name: displayName,
            executablePath: execPath,
            parentPid: Int32(bsd.pbi_ppid)
        )
    }

    public func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            String(decoding: raw.prefix(Int(len)), as: UTF8.self)
        }
    }

    /// Walks up to `maxDepth` ancestor processes (excluding launchd PID 1) to build origin lineage.
    public func parentChain(startingFromParentPid ppid: Int32, maxDepth: Int = 4) -> [String] {
        var chain: [String] = []
        var current = ppid
        var visited = Set<Int32>()

        for _ in 0..<maxDepth {
            guard current > 1, !visited.contains(current) else { break }
            visited.insert(current)

            var bsd = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else {
                break
            }

            let exec = executablePath(for: current) ?? ""
            let name: String
            if let bundleName = appBundleDisplayName(fromExecutablePath: exec) {
                name = bundleName
            } else if !exec.isEmpty {
                name = (exec as NSString).lastPathComponent
            } else {
                name = extractCString(from: &bsd.pbi_comm)
            }

            if !name.isEmpty && name != "launchd" {
                chain.append(name)
            }
            current = Int32(bsd.pbi_ppid)
        }

        return chain.reversed()
    }

    /// Returns the outermost enclosing `.app` bundle path (so Helper.app processes resolve to their parent app).
    public func appBundlePath(fromExecutablePath path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let components = (path as NSString).pathComponents
        for idx in 0..<components.count {
            if components[idx].hasSuffix(".app") {
                return NSString.path(withComponents: Array(components[0...idx]))
            }
        }
        return nil
    }

    public func appBundleDisplayName(fromExecutablePath path: String) -> String? {
        guard let bundlePath = appBundlePath(fromExecutablePath: path) else { return nil }
        let last = (bundlePath as NSString).lastPathComponent
        return last.hasSuffix(".app") ? String(last.dropLast(4)) : last
    }

    /// Lists open vnode (file/directory) file descriptors for a given PID.
    public func openVnodes(for pid: pid_t) -> [OpenVnodeInfo] {
        let requiredSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard requiredSize > 0 else { return [] }

        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(requiredSize) / fdStride + 16
        var fdInfos = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let actualSize = fdInfos.withUnsafeMutableBufferPointer { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count * fdStride))
        }
        guard actualSize > 0 else { return [] }

        let actualCount = min(Int(actualSize) / fdStride, fdInfos.count)
        var results: [OpenVnodeInfo] = []
        results.reserveCapacity(min(actualCount, 128))

        let vnodeInfoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
        for i in 0..<actualCount {
            let fd = fdInfos[i]
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { continue }

            var vnode = vnode_fdinfowithpath()
            let ret = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, vnodeInfoSize)
            guard ret == vnodeInfoSize else { continue }

            let path = extractCString(from: &vnode.pvip.vip_path)
            guard !path.isEmpty else { continue }

            let flags = vnode.pfi.fi_openflags
            let isWritable = (flags & Self.xnuFWrite) != 0
            let isReadOnly = (flags & (Self.xnuFRead | Self.xnuFWrite)) == Self.xnuFRead
            let mode = vnode.pvip.vip_vi.vi_stat.vst_mode
            let isRegularFile = (mode & UInt16(S_IFMT)) == UInt16(S_IFREG)
            let size = UInt64(max(0, vnode.pvip.vip_vi.vi_stat.vst_size))

            results.append(OpenVnodeInfo(
                fd: fd.proc_fd,
                path: path,
                size: size,
                isWritable: isWritable,
                isReadOnly: isReadOnly,
                isRegularFile: isRegularFile
            ))
        }

        return results
    }

    /// Reads `com.apple.metadata:kMDItemWhereFroms` extended attribute if present on a downloaded file.
    public func whereFromURL(forPath path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let attrName = "com.apple.metadata:kMDItemWhereFroms"
        let size = getxattr(path, attrName, nil, 0, 0, 0)
        guard size > 0 && size < 65_536 else { return nil }

        var data = Data(count: size)
        let readBytes = data.withUnsafeMutableBytes { buf in
            getxattr(path, attrName, buf.baseAddress, size, 0, 0)
        }
        guard readBytes > 0 && readBytes <= size else { return nil }
        let slice = readBytes == size ? data : data.prefix(readBytes)

        guard let plist = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil),
              let urls = plist as? [String] else {
            return nil
        }
        return urls.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    public func isProtectedProcess(name: String, executablePath: String) -> Bool {
        let lowerName = name.lowercased()
        let lowerExecName = (executablePath as NSString).lastPathComponent.lowercased()
        return Self.protectedProcessNames.contains(lowerName)
            || Self.protectedProcessNames.contains(lowerExecName)
    }

    /// Suspends (`SIGSTOP`) a writer process after verifying exact ProcessKey identity and protection rules.
    public func pauseProcess(key: ProcessKey) -> ProcessControlResult {
        guard key.pid > 1 && key.pid != getpid() else { return .protectedProcess("system") }
        guard let current = verifyLiveProcess(matching: key) else {
            return .processMismatchOrExited
        }
        if isProtectedProcess(name: current.name, executablePath: current.executablePath) {
            return .protectedProcess(current.name)
        }
        if kill(key.pid, SIGSTOP) == 0 {
            return .success
        }
        return errno == EPERM ? .permissionDenied : .failed(errno)
    }

    /// Resumes (`SIGCONT`) a previously paused process after verifying exact ProcessKey identity.
    public func resumeProcess(key: ProcessKey) -> ProcessControlResult {
        guard key.pid > 1 && key.pid != getpid() else { return .processMismatchOrExited }
        guard verifyLiveProcess(matching: key) != nil else {
            return .processMismatchOrExited
        }
        if kill(key.pid, SIGCONT) == 0 {
            return .success
        }
        return errno == EPERM ? .permissionDenied : .failed(errno)
    }

    public func isProcessPaused(key: ProcessKey) -> Bool {
        guard verifyLiveProcess(matching: key) != nil else { return false }
        var bsd = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(key.pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else {
            return false
        }
        return bsd.pbi_status == UInt32(SSTOP)
    }

    public func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func verifyLiveProcess(matching key: ProcessKey) -> ProcessWriteSample? {
        guard let sample = sampleProcess(pid: key.pid) else { return nil }
        if key.startAbsTime > 0 {
            guard sample.key.startAbsTime == key.startAbsTime else { return nil }
        } else {
            guard sample.key.startTimeSec == key.startTimeSec else { return nil }
        }
        return sample
    }

    private func extractCString<T>(from tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { raw in
            let len = raw.firstIndex(of: 0) ?? raw.count
            return String(decoding: raw.prefix(len), as: UTF8.self)
        }
    }
}
