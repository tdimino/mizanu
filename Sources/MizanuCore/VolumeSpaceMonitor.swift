import Darwin
import Foundation

public struct VolumeSpaceMonitor: Sendable {
    public init() {}

    public func snapshotVolumes() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey
        ]

        // Cross-check local mounts via non-blocking getfsstat so hung network mounts (SMB/NFS)
        // never reach statfs().
        let localMountsFromKernel = Set(localMountPointURLsFromGetFSStat().map(\.path))

        var candidateURLs = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        if candidateURLs.isEmpty {
            candidateURLs = localMountPointURLsFromGetFSStat()
        }
        if !candidateURLs.contains(where: { $0.path == "/" }) {
            candidateURLs.insert(URL(fileURLWithPath: "/"), at: 0)
        }

        var results: [VolumeInfo] = []
        var seenMountPoints = Set<String>()

        for url in candidateURLs {
            let mountPoint = url.path
            guard !seenMountPoints.contains(mountPoint) else { continue }
            seenMountPoints.insert(mountPoint)

            // Skip internal APFS helper mounts other than root "/".
            if mountPoint.hasPrefix("/System/Volumes/") || mountPoint.hasPrefix("/private/") || mountPoint == "/dev" {
                continue
            }

            // Require positive confirmation that the mount is local before calling statfs().
            let isKernelLocal = localMountsFromKernel.isEmpty || localMountsFromKernel.contains(mountPoint)
            guard mountPoint == "/" || isKernelLocal else { continue }

            let values = try? url.resourceValues(forKeys: Set(keys))
            if mountPoint != "/" && values?.volumeIsLocal != true && !localMountsFromKernel.contains(mountPoint) {
                continue
            }
            if values?.volumeIsLocal == false {
                continue
            }

            let statInfo = statfsInfo(for: mountPoint)
            let totalFromURL = UInt64(max(0, values?.volumeTotalCapacity ?? 0))
            let total = totalFromURL > 0 ? totalFromURL : (statInfo?.totalBytes ?? 0)
            guard total > 0 else { continue }

            let strictlyFree = min(
                statInfo?.freeBytes ?? UInt64(max(0, values?.volumeAvailableCapacity ?? 0)),
                total
            )

            // Guard against CacheDelete returning 0 when unavailable: available capacity
            // for important usage can never be lower than strictly free blocks.
            let importantRaw = UInt64(max(0, values?.volumeAvailableCapacityForImportantUsage ?? 0))
            let availableRaw = UInt64(max(0, values?.volumeAvailableCapacity ?? 0))
            let availableImportant = min(max(importantRaw, availableRaw, strictlyFree), total)

            let defaultName = mountPoint == "/" ? "Macintosh HD" : url.lastPathComponent
            let name = (values?.volumeName?.isEmpty == false) ? values!.volumeName! : defaultName

            let info = VolumeInfo(
                name: name,
                mountPoint: mountPoint,
                totalBytes: total,
                availableImportantBytes: availableImportant,
                freeNonPurgeableBytes: strictlyFree,
                isInternal: values?.volumeIsInternal ?? (mountPoint == "/"),
                isRemovable: values?.volumeIsRemovable ?? false
            )
            results.append(info)
        }

        return results.sorted { lhs, rhs in
            if lhs.mountPoint == "/" { return true }
            if rhs.mountPoint == "/" { return false }
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Lightweight POSIX statfs snapshot of strictly free bytes per local APFS container / mount point.
    /// - Deduplicates sibling APFS volumes sharing the same synthesized container (preventing duplicate deletion alerts).
    /// - Adds `/System/Volumes/VM` swapfile/sleepimage bytes to root `"/"` so macOS swap/sleep churn is delta-invariant.
    public func quickFreeBytesByMountPoint() -> [String: UInt64] {
        let entries = localMountEntriesFromGetFSStat()
        var result: [String: UInt64] = [:]
        var seenAPFSContainers = Set<String>()

        // Evaluate root "/" first so it always claims its APFS container over any sibling volume.
        let ordered = entries.sorted { lhs, rhs in
            if lhs.mountPoint == "/" { return true }
            if rhs.mountPoint == "/" { return false }
            return lhs.mountPoint < rhs.mountPoint
        }

        for entry in ordered {
            if let container = entry.apfsContainer {
                if seenAPFSContainers.contains(container) {
                    continue
                }
                seenAPFSContainers.insert(container)
            }
            if let info = statfsInfo(for: entry.mountPoint) {
                var adjustedFree = info.freeBytes
                if entry.mountPoint == "/" {
                    adjustedFree &+= vmSwapAndSleepBytes()
                }
                result[entry.mountPoint] = adjustedFree
            }
        }

        if result["/"] == nil, let rootInfo = statfsInfo(for: "/") {
            result["/"] = rootInfo.freeBytes &+ vmSwapAndSleepBytes()
        }
        return result
    }

    /// Returns total bytes currently occupied by macOS swapfiles and sleepimage in `/System/Volumes/VM`.
    /// Adding this to root's free bytes makes free-space deltas invariant to VM swap/sleepimage growth and release.
    private func vmSwapAndSleepBytes() -> UInt64 {
        let vmPath = "/System/Volumes/VM"
        guard let dir = opendir(vmPath) else { return 0 }
        defer { closedir(dir) }

        var total: UInt64 = 0
        while let entryPtr = readdir(dir) {
            var nameTuple = entryPtr.pointee.d_name
            let name = withUnsafeBytes(of: &nameTuple) { raw -> String in
                let len = raw.firstIndex(of: 0) ?? raw.count
                return String(decoding: raw.prefix(len), as: UTF8.self)
            }
            if name.hasPrefix("swapfile") || name == "sleepimage" {
                var st = Darwin.stat()
                if lstat("\(vmPath)/\(name)", &st) == 0 {
                    total &+= UInt64(max(0, st.st_size))
                }
            }
        }
        return total
    }

    public func volumeName(forPath path: String) -> String {
        guard !path.isEmpty else { return "Macintosh HD" }
        var current = URL(fileURLWithPath: path)
        for _ in 0..<8 {
            if let vals = try? current.resourceValues(forKeys: [.volumeNameKey]),
               let name = vals.volumeName, !name.isEmpty {
                return name
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return "Macintosh HD"
    }

    private func statfsInfo(for path: String) -> (totalBytes: UInt64, freeBytes: UInt64)? {
        var st = Darwin.statfs()
        guard statfs(path, &st) == 0 else { return nil }
        let blockSize = UInt64(st.f_bsize)
        return (
            totalBytes: UInt64(st.f_blocks) &* blockSize,
            freeBytes: UInt64(st.f_bavail) &* blockSize
        )
    }

    private struct KernelMountEntry {
        let mountPoint: String
        let apfsContainer: String?
    }

    private func localMountPointURLsFromGetFSStat() -> [URL] {
        localMountEntriesFromGetFSStat().map { URL(fileURLWithPath: $0.mountPoint) }
    }

    private func localMountEntriesFromGetFSStat() -> [KernelMountEntry] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var stats = Array<Darwin.statfs>(repeating: Darwin.statfs(), count: Int(count) + 4)
        let actual = stats.withUnsafeMutableBufferPointer { buf in
            getfsstat(buf.baseAddress, Int32(buf.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        }
        guard actual > 0 else { return [] }

        let limit = min(Int(actual), stats.count)
        let mntLocalMask = UInt32(bitPattern: MNT_LOCAL)
        var entries: [KernelMountEntry] = []
        for i in 0..<limit {
            let st = stats[i]
            // Use unsigned bitmask so bit 31 (MNT_STRICTATIME = 0x80000000) never traps on Int32 conversion.
            guard (st.f_flags & mntLocalMask) != 0 else { continue }
            var mntName = st.f_mntonname
            let mountPath = withUnsafeBytes(of: &mntName) { raw -> String in
                let len = raw.firstIndex(of: 0) ?? raw.count
                return String(decoding: raw.prefix(len), as: UTF8.self)
            }
            guard mountPath == "/" || mountPath.hasPrefix("/Volumes/") else { continue }

            var fsTypeTuple = st.f_fstypename
            let fsType = withUnsafeBytes(of: &fsTypeTuple) { raw -> String in
                let len = raw.firstIndex(of: 0) ?? raw.count
                return String(decoding: raw.prefix(len), as: UTF8.self)
            }
            var mntFromTuple = st.f_mntfromname
            let mntFrom = withUnsafeBytes(of: &mntFromTuple) { raw -> String in
                let len = raw.firstIndex(of: 0) ?? raw.count
                return String(decoding: raw.prefix(len), as: UTF8.self)
            }

            let container: String? = (fsType == "apfs") ? Self.apfsContainerPrefix(fromDevice: mntFrom) : nil
            entries.append(KernelMountEntry(mountPoint: mountPath, apfsContainer: container))
        }
        return entries
    }

    /// Extracts `/dev/diskN` from an APFS volume device like `/dev/disk3s5` or `/dev/disk3s1s1`.
    public static func apfsContainerPrefix(fromDevice device: String) -> String? {
        guard device.hasPrefix("/dev/disk") else { return nil }
        let suffix = device.dropFirst("/dev/disk".count)
        let digits = suffix.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return "/dev/disk\(digits)"
    }
}
