import Darwin
import MizanuCore
import Foundation
import Testing

struct MockResolver: DestinationResolving {
    let originFactory: @Sendable (ProcessWriteSample) -> ProcessOrigin
    let destinationFactory: @Sendable (ProcessWriteSample) -> WriteDestination

    func resolve(
        sample: ProcessWriteSample,
        observedWritePaths: Set<String>,
        observedFileSizes: [String: UInt64],
        previousOrigin: ProcessOrigin?,
        sessionStart: Date,
        now: Date
    ) -> ResolvedWriteContext {
        let dest = destinationFactory(sample)
        return ResolvedWriteContext(
            origin: originFactory(sample),
            destination: dest,
            confirmedWritePaths: dest.primaryPath.isEmpty ? [] : [dest.primaryPath],
            observedFileSizes: observedFileSizes
        )
    }
}

@Suite("MizanuCore Unit & Integration Tests")
struct MizanuCoreTests {
    @Test("Sub-100MB writes do not trigger an alert")
    func subThresholdWritesStaySilent() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/Downloads/small.bin",
                    directoryPath: "/Users/test/Downloads",
                    displayPath: "~/Downloads/small.bin",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            trackerStartDate: start
        )

        let key = ProcessKey(pid: 500, startTimeSec: 1_699_999_000, startAbsTime: 10)
        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 5_000_000_000, physicalWrites: 5_000_000_000, name: "Chrome", executablePath: "/Applications/Chrome.app/Contents/MacOS/Chrome", parentPid: 1)],
            at: start
        ).isEmpty)

        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 5_040_000_000, physicalWrites: 5_040_000_000, name: "Chrome", executablePath: "/Applications/Chrome.app/Contents/MacOS/Chrome", parentPid: 1)],
            at: start.addingTimeInterval(1)
        ).isEmpty)
        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 5_080_000_000, physicalWrites: 5_080_000_000, name: "Chrome", executablePath: "/Applications/Chrome.app/Contents/MacOS/Chrome", parentPid: 1)],
            at: start.addingTimeInterval(2)
        ).isEmpty)
        #expect(tracker.activeAlerts.isEmpty)
    }

    @Test("Buffered 60MB write followed by delayed 60MB physical flush does NOT double-count to 120MB")
    func bufferedWritePlusDelayedFlushDoesNotDoubleCount() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/Downloads/sixty.bin",
                    directoryPath: "/Users/test/Downloads",
                    displayPath: "~/Downloads/sixty.bin",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            trackerStartDate: start
        )

        let key = ProcessKey(pid: 777, startTimeSec: 1_699_999_000, startAbsTime: 100)
        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 0, physicalWrites: 0, name: "writer", executablePath: "/usr/bin/writer", parentPid: 1)],
            at: start
        ).isEmpty)

        // Tick 1: buffered 60 MB write (logical +60M, physical 0).
        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 60_000_000, physicalWrites: 0, name: "writer", executablePath: "/usr/bin/writer", parentPid: 1)],
            at: start.addingTimeInterval(1)
        ).isEmpty)

        // Tick 2: kernel page cache flushes those same 60 MB to NVMe (logical unchanged, physical +60M).
        let events = tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 60_000_000, physicalWrites: 60_000_000, name: "writer", executablePath: "/usr/bin/writer", parentPid: 1)],
            at: start.addingTimeInterval(3)
        )
        #expect(events.isEmpty)
        #expect(tracker.activeAlerts.isEmpty)
    }

    @Test("Crossing 100MB fires one started event, updates live without duplicates, and completes on idle")
    func crossingThresholdLifecycle() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: {
                ProcessOrigin(
                    key: $0.key,
                    name: "curl",
                    executablePath: "/usr/bin/curl",
                    parentChain: ["Ghostty", "zsh"],
                    sourceURL: "https://example.com/archive.tar.gz"
                )
            },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/Downloads/archive.tar.gz",
                    directoryPath: "/Users/test/Downloads",
                    displayPath: "~/Downloads/archive.tar.gz",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            idleTimeoutSeconds: 5.0,
            trackerStartDate: start
        )

        let key = ProcessKey(pid: 901, startTimeSec: 1_699_999_900, startAbsTime: 900)
        let makeSample: (UInt64) -> ProcessWriteSample = { bytes in
            ProcessWriteSample(key: key, logicalWrites: bytes, physicalWrites: bytes, name: "curl", executablePath: "/usr/bin/curl", parentPid: 100)
        }

        #expect(tracker.ingest(samples: [makeSample(0)], at: start).isEmpty)
        #expect(tracker.ingest(samples: [makeSample(60_000_000)], at: start.addingTimeInterval(1)).isEmpty)

        let events2 = tracker.ingest(samples: [makeSample(125_000_000)], at: start.addingTimeInterval(2))
        #expect(events2.count == 1)
        guard case .started(let startedAlert) = events2[0] else {
            Issue.record("Expected .started event, got \(events2)")
            return
        }
        #expect(startedAlert.bytesWritten == 125_000_000)
        #expect(startedAlert.origin.lineageSummary == "Ghostty → zsh")
        #expect(startedAlert.origin.sourceURL == "https://example.com/archive.tar.gz")

        let events3 = tracker.ingest(samples: [makeSample(175_000_000)], at: start.addingTimeInterval(3))
        #expect(events3.count == 1)
        guard case .updated(let updatedAlert) = events3[0] else {
            Issue.record("Expected .updated event, got \(events3)")
            return
        }
        #expect(updatedAlert.id == startedAlert.id)
        #expect(updatedAlert.bytesWritten == 175_000_000)

        let events4 = tracker.ingest(samples: [makeSample(175_000_000)], at: start.addingTimeInterval(9))
        #expect(events4.count == 1)
        guard case .completed(let completedAlert) = events4[0] else {
            Issue.record("Expected .completed event, got \(events4)")
            return
        }
        #expect(completedAlert.id == startedAlert.id)
        #expect(tracker.activeAlerts.isEmpty)
        #expect(tracker.recentHistory.count == 1)
    }

    @Test("Slow <256KB/s sustained writes accumulate and dips do not prematurely complete active alerts")
    func slowWritesAccumulateAndDipsSurvive() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/Downloads/slow.bin",
                    directoryPath: "/Users/test/Downloads",
                    displayPath: "~/Downloads/slow.bin",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 1_000_000),
            resolver: resolver,
            idleTimeoutSeconds: 5.0,
            trackerStartDate: start
        )

        let key = ProcessKey(pid: 888, startTimeSec: 1_699_999_000, startAbsTime: 88)
        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: key, logicalWrites: 0, physicalWrites: 0, name: "dl", executablePath: "/usr/bin/dl", parentPid: 1)],
            at: start
        ).isEmpty)

        // Write 150 KB/s for 7 seconds (1.05 MB total -> must cross 1 MB threshold).
        var startedCount = 0
        var total: UInt64 = 0
        for sec in 1...7 {
            total += 150_000
            let evs = tracker.ingest(
                samples: [ProcessWriteSample(key: key, logicalWrites: total, physicalWrites: total, name: "dl", executablePath: "/usr/bin/dl", parentPid: 1)],
                at: start.addingTimeInterval(Double(sec))
            )
            for ev in evs {
                if case .started = ev { startedCount += 1 }
            }
        }
        #expect(startedCount == 1)
        #expect(tracker.activeAlerts.count == 1)

        // Dip to 50 KB/s for 7 seconds (> 5s idleTimeout): session must stay active (NOT complete).
        for sec in 8...14 {
            total += 50_000
            let evs = tracker.ingest(
                samples: [ProcessWriteSample(key: key, logicalWrites: total, physicalWrites: total, name: "dl", executablePath: "/usr/bin/dl", parentPid: 1)],
                at: start.addingTimeInterval(Double(sec))
            )
            for ev in evs {
                if case .completed = ev {
                    Issue.record("Session prematurely completed during slow sustained write")
                }
            }
        }
        #expect(tracker.activeAlerts.count == 1)
    }

    @Test("Pause beyond idle timeout then Resume does not immediately expire active session")
    func pauseAndResumeRefreshesIdleTimer() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/out.bin",
                    directoryPath: "/Users/test",
                    displayPath: "~/out.bin",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            idleTimeoutSeconds: 5.0,
            trackerStartDate: start
        )

        let key = ProcessKey(pid: 303, startTimeSec: 1_699_999_000, startAbsTime: 303)
        let sample = ProcessWriteSample(key: key, logicalWrites: 120_000_000, physicalWrites: 120_000_000, name: "dd", executablePath: "/bin/dd", parentPid: 1)
        #expect(tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 0, physicalWrites: 0, name: "dd", executablePath: "/bin/dd", parentPid: 1)], at: start).isEmpty)
        let evs = tracker.ingest(samples: [sample], at: start.addingTimeInterval(1))
        #expect(evs.count == 1)

        // Pause at t+2, sit paused for 20s (> 5s timeout), resume at t+22.
        _ = tracker.markProcessPaused(key, paused: true, at: start.addingTimeInterval(2))
        #expect(tracker.ingest(samples: [sample], at: start.addingTimeInterval(20)).isEmpty)
        _ = tracker.markProcessPaused(key, paused: false, at: start.addingTimeInterval(22))

        // Next tick at t+23 (only 1s after resume) must NOT expire!
        let postResume = tracker.ingest(samples: [sample], at: start.addingTimeInterval(23))
        for ev in postResume {
            if case .completed = ev {
                Issue.record("Session expired immediately after resume")
            }
        }
        #expect(tracker.activeAlerts.count == 1)
    }

    @Test("Dismissing an active alert suppresses repeat alerts while the same write continues")
    func dismissSuppressesRepeatSpam() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/big.iso",
                    directoryPath: "/Users/test",
                    displayPath: "~/big.iso",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            trackerStartDate: start
        )
        let key = ProcessKey(pid: 404, startTimeSec: 1_699_999_000, startAbsTime: 404)
        #expect(tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 0, physicalWrites: 0, name: "cp", executablePath: "/bin/cp", parentPid: 1)], at: start).isEmpty)

        let ev1 = tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 120_000_000, physicalWrites: 120_000_000, name: "cp", executablePath: "/bin/cp", parentPid: 1)], at: start.addingTimeInterval(1))
        guard case .started(let alert) = ev1.first else {
            Issue.record("Expected .started")
            return
        }

        _ = tracker.dismissActiveAlert(id: alert.id)
        #expect(tracker.activeAlerts.isEmpty)

        // Continues writing another 300 MB -> must NOT fire another alert during the same session.
        let ev2 = tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 250_000_000, physicalWrites: 250_000_000, name: "cp", executablePath: "/bin/cp", parentPid: 1)], at: start.addingTimeInterval(2))
        let ev3 = tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 420_000_000, physicalWrites: 420_000_000, name: "cp", executablePath: "/bin/cp", parentPid: 1)], at: start.addingTimeInterval(3))
        #expect(ev2.isEmpty)
        #expect(ev3.isEmpty)
    }

    @Test("Fast newly spawned burst is caught, but hours-old post-launch process is baselined without false positive")
    func freshBurstCaughtButHoursOldReappearanceBaselined() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/copy.iso",
                    directoryPath: "/Users/test",
                    displayPath: "~/copy.iso",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            trackerStartDate: start
        )
        #expect(tracker.ingest(samples: [], at: start).isEmpty)

        // Brand-new `cp` spawned 1s ago writes 130 MB -> MUST catch.
        let freshKey = ProcessKey(pid: 4242, startTimeSec: 1_700_000_002, startAbsTime: 4242)
        let evFresh = tracker.ingest(
            samples: [ProcessWriteSample(key: freshKey, logicalWrites: 130_000_000, physicalWrites: 130_000_000, name: "cp", executablePath: "/bin/cp", parentPid: 100)],
            at: start.addingTimeInterval(3)
        )
        #expect(evFresh.count == 1)

        // Post-launch process that started 2 hours earlier appears without baseline and 5 GB lifetime writes -> MUST NOT false-alert.
        let oldKey = ProcessKey(pid: 5151, startTimeSec: 1_700_000_010, startAbsTime: 5151)
        let evOld = tracker.ingest(
            samples: [ProcessWriteSample(key: oldKey, logicalWrites: 5_000_000_000, physicalWrites: 5_000_000_000, name: "Docker", executablePath: "/Applications/Docker.app/Contents/MacOS/Docker", parentPid: 1)],
            at: start.addingTimeInterval(7_200)
        )
        // Only the earlier cp (4242) completing should appear; Docker (5151) must produce zero started/updated events.
        let dockerEvents = evOld.filter { event in
            switch event {
            case .started(let a), .updated(let a), .completed(let a): return a.sessionKey == oldKey
            case .dismissed: return false
            }
        }
        #expect(dockerEvents.isEmpty)
        #expect(tracker.activeAlerts.isEmpty)
    }

    @Test("Small threshold (<1MB) still resolves destination and respects ignore/mute rules")
    func subOneMBThresholdStillResolves() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: $0.name, executablePath: $0.executablePath) },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/test/Work/out.dat",
                    directoryPath: "/Users/test/Work",
                    displayPath: "~/Work/out.dat",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 500_000),
            resolver: resolver,
            trackerStartDate: start
        )
        let key = ProcessKey(pid: 601, startTimeSec: 1_699_999_000, startAbsTime: 601)
        #expect(tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 0, physicalWrites: 0, name: "tool", executablePath: "/usr/bin/tool", parentPid: 1)], at: start).isEmpty)

        let evs = tracker.ingest(samples: [ProcessWriteSample(key: key, logicalWrites: 600_000, physicalWrites: 600_000, name: "tool", executablePath: "/usr/bin/tool", parentPid: 1)], at: start.addingTimeInterval(1))
        guard case .started(let alert) = evs.first else {
            Issue.record("Expected .started for 600 KB write with 500 KB threshold")
            return
        }
        #expect(alert.destination.primaryPath == "/Users/test/Work/out.dat")
    }

    @Test("Multi-file collapse handles project folder cleanly and refuses to collapse to home directory ~")
    func multiFileDestinationCollapseGuardsBroadDirs() {
        let narrow = [
            "/Users/tom/project/node_modules/a/index.js",
            "/Users/tom/project/node_modules/b/index.js",
            "/Users/tom/project/node_modules/c/lib/util.js"
        ]
        let narrowDest = LiveDestinationResolver.buildDestination(
            preferredPrimaryPath: narrow[0],
            allPaths: narrow,
            volumeMonitor: VolumeSpaceMonitor()
        )
        #expect(narrowDest.fileCount == 3)
        #expect(narrowDest.directoryPath == "/Users/tom/project/node_modules")
        #expect(narrowDest.displayPath.contains("node_modules (3 files)"))

        // Paths spanning unrelated subtrees of $HOME must NOT collapse directoryPath to $HOME.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let broad = [
            "\(home)/Downloads/file.dmg",
            "\(home)/Library/Caches/app/cache.db",
            "\(home)/Desktop/notes.txt"
        ]
        let broadDest = LiveDestinationResolver.buildDestination(
            preferredPrimaryPath: broad[0],
            allPaths: broad,
            volumeMonitor: VolumeSpaceMonitor()
        )
        #expect(broadDest.directoryPath == "\(home)/Downloads")
        #expect(broadDest.directoryPath != home)
    }

    @Test("FSEventsTracker ignores zero-growth metadata re-events on existing huge files")
    func fsEventsZeroGrowthIgnored() {
        let tracker = FSEventsTracker()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // First observation records the file size (10 GB).
        let first = tracker.recordObservedFileSize(path: "/Users/test/vm.img", size: 10_000_000_000, at: t0)
        #expect(first?.growthBytes == 10_000_000_000)

        // Second event at the exact same size (e.g., Spotlight xattr/mtime touch) must return nil (0 growth).
        let unchanged = tracker.recordObservedFileSize(path: "/Users/test/vm.img", size: 10_000_000_000, at: t0.addingTimeInterval(2))
        #expect(unchanged == nil)

        // Third event with actual +2 MB growth reports exactly 2 MB.
        let grew = tracker.recordObservedFileSize(path: "/Users/test/vm.img", size: 10_002_000_000, at: t0.addingTimeInterval(3))
        #expect(grew?.growthBytes == 2_000_000)
    }

    @Test("MizanuSettings.isIgnored handles tilde, root, whitespace, and case-insensitive APFS paths")
    func ignoredPathMatchingEdgeCases() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let settings = MizanuSettings(ignoredPathPrefixes: ["  ~/Downloads ", "/Volumes/Scratch"])
        #expect(settings.isIgnored(path: "\(home)/downloads/file.dmg"))
        #expect(settings.isIgnored(path: "\(home)/Downloads/sub/file.dmg"))
        #expect(settings.isIgnored(path: "/volumes/scratch/temp.bin"))
        #expect(!settings.isIgnored(path: "\(home)/Documents/file.dmg"))

        let rootIgnore = MizanuSettings(ignoredPathPrefixes: ["/"])
        #expect(rootIgnore.isIgnored(path: "/Users/anything/file.bin"))
    }

    @Test("LibProcInspector.sampleAllProcesses finds both current PID and parent PID (verifies proc_listallpids count)")
    func sampleAllProcessesIncludesSelfAndParent() {
        let inspector = LibProcInspector()
        let samples = inspector.sampleAllProcesses()
        let pids = Set(samples.map(\.key.pid))
        #expect(pids.contains(getpid()))
        #expect(pids.contains(getppid()))
        #expect(samples.count >= 5)

        // Outermost .app bundle resolution (Helper.app -> parent Chrome.app)
        let helperExec = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/130/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        #expect(inspector.appBundleDisplayName(fromExecutablePath: helperExec) == "Google Chrome")

        // Protected process check
        #expect(inspector.isProtectedProcess(name: "Finder", executablePath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"))
        #expect(!inspector.isProtectedProcess(name: "curl", executablePath: "/usr/bin/curl"))
    }

    @Test("Live macOS integration: detects real 105MB write with exact origin source, WhereFroms URL & destination paths")
    func liveMacOSReal105MBWriteAttribution() throws {
        let scratchRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/mizanu-live-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchRoot) }

        let srcURL = scratchRoot.appendingPathComponent("origin-source.bin")
        let dstURL = scratchRoot.appendingPathComponent("destination-output.bin")

        let oneMB = Data(repeating: 0x5A, count: 1_000_000)
        FileManager.default.createFile(atPath: srcURL.path, contents: oneMB + oneMB)

        let inspector = LibProcInspector()
        let volumeMonitor = VolumeSpaceMonitor()
        let resolver = LiveDestinationResolver(inspector: inspector, volumeMonitor: volumeMonitor)
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            isProcessAlive: { inspector.isProcessAlive(pid: $0) }
        )

        let myPid = getpid()
        let t0 = Date()
        let baselineSample = try #require(inspector.sampleProcess(pid: myPid))
        #expect(tracker.ingest(samples: [baselineSample], at: t0).isEmpty)

        let rdFd = open(srcURL.path, O_RDONLY)
        let wrFd = open(dstURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        #expect(rdFd >= 0)
        #expect(wrFd >= 0)
        defer {
            if rdFd >= 0 { close(rdFd) }
            if wrFd >= 0 { close(wrFd) }
        }

        // Attach a synthetic kMDItemWhereFroms xattr on dstURL to verify download provenance parsing.
        let whereFromPlist = try PropertyListSerialization.data(
            fromPropertyList: ["https://example.org/models/test.bin"],
            format: .binary,
            options: 0
        )
        whereFromPlist.withUnsafeBytes { buf in
            _ = setxattr(dstURL.path, "com.apple.metadata:kMDItemWhereFroms", buf.baseAddress, buf.count, 0, 0)
        }

        func writeAll(_ fd: Int32, data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var written = 0
                while written < raw.count {
                    let n = write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                    if n <= 0 { return false }
                    written += n
                }
                return true
            }
        }

        for _ in 0..<30 {
            #expect(writeAll(wrFd, data: oneMB))
        }
        let sample1 = try #require(inspector.sampleProcess(pid: myPid))
        #expect(tracker.ingest(samples: [sample1], at: t0.addingTimeInterval(1)).isEmpty)

        for _ in 0..<75 {
            #expect(writeAll(wrFd, data: oneMB))
        }
        let sample2 = try #require(inspector.sampleProcess(pid: myPid))
        let events = tracker.ingest(samples: [sample2], at: t0.addingTimeInterval(2))

        #expect(events.count == 1)
        guard case .started(let alert) = events[0] else {
            Issue.record("Expected .started event after writing 105 MB, got \(events)")
            return
        }

        #expect(alert.bytesWritten >= 100_000_000)
        #expect(alert.origin.key.pid == myPid)
        #expect(alert.destination.primaryPath.hasSuffix("destination-output.bin"))
        #expect(alert.origin.sourcePath?.hasSuffix("origin-source.bin") == true)
        #expect(alert.origin.sourceURL == "https://example.org/models/test.bin")
        #expect(!alert.destination.volumeName.isEmpty)
    }

    @Test("VolumeSpaceMonitor returns at least the root macOS volume with sane capacities")
    func volumeMonitorReturnsRootVolume() {
        let monitor = VolumeSpaceMonitor()
        let volumes = monitor.snapshotVolumes()
        #expect(!volumes.isEmpty)
        let root = volumes.first(where: { $0.mountPoint == "/" })
        #expect(root != nil)
        if let root {
            #expect(root.totalBytes > 0)
            #expect(root.freeNonPurgeableBytes > 0)
            #expect(root.availableImportantBytes >= root.freeNonPurgeableBytes)
            #expect(root.availableImportantBytes <= root.totalBytes)
            #expect(root.freeNonPurgeableBytes <= root.totalBytes)
        }
    }

    @Test("Pure bulk deletion (>=100MB freed) emits a .deletion alert with deleted folder attribution")
    func pureBulkDeletionEmitsDeletionAlert() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let fsEvents = FSEventsTracker()
        let resolver = LiveDestinationResolver(fsEvents: fsEvents)
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            idleTimeoutSeconds: 4.0,
            trackerStartDate: start
        )

        // Baseline: 100 GB free.
        #expect(tracker.ingest(samples: [], volumeFreeBytes: ["/": 100_000_000_000], at: start).isEmpty)

        // Inject FSEvents removals inside ~/.codex/packages/old-release and jump free space by +411 MB.
        let t1 = start.addingTimeInterval(1)
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "/Users/tom/.codex/packages/old/bin/codex", timestamp: t1))
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "/Users/tom/.codex/packages/old/lib/helper.dylib", timestamp: t1))

        let events = tracker.ingest(samples: [], volumeFreeBytes: ["/": 100_411_000_000], at: t1)
        #expect(events.count == 1)
        guard case .started(let alert) = events[0] else {
            Issue.record("Expected .started deletion alert, got \(events)")
            return
        }
        #expect(alert.kind == .deletion)
        #expect(alert.bytesFreed == 411_000_000)
        #expect(alert.bytesWritten == 0)
        #expect(alert.destination.displayPath.contains(".codex/packages/old (2 items)"))

        // Idle completion moves it to recentHistory with kind == .deletion.
        let doneEvents = tracker.ingest(samples: [], volumeFreeBytes: ["/": 100_411_000_000], at: start.addingTimeInterval(7))
        #expect(doneEvents.count == 1)
        guard case .completed(let completed) = doneEvents[0] else {
            Issue.record("Expected .completed deletion alert")
            return
        }
        #expect(completed.kind == .deletion)
    }

    @Test("Space-reclaiming rewrite/compaction (like strip or VACUUM) classifies as .deletion without duplicate alert")
    func spaceReclaimingCompactionClassifiesAsDeletion() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let resolver = MockResolver(
            originFactory: { ProcessOrigin(key: $0.key, name: "python3", executablePath: "/usr/bin/python3") },
            destinationFactory: { _ in
                WriteDestination(
                    primaryPath: "/Users/tom/.codex/sessions/rollout.jsonl",
                    directoryPath: "/Users/tom/.codex/sessions",
                    displayPath: "~/.codex/sessions/rollout.jsonl",
                    volumeName: "Macintosh HD"
                )
            }
        )
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            trackerStartDate: start
        )

        let key = ProcessKey(pid: 9191, startTimeSec: 1_699_999_000, startAbsTime: 9191)
        let baseSample = ProcessWriteSample(key: key, logicalWrites: 0, physicalWrites: 0, name: "python3", executablePath: "/usr/bin/python3", parentPid: 1)
        #expect(tracker.ingest(samples: [baseSample], volumeFreeBytes: ["/": 100_000_000_000], at: start).isEmpty)

        // python3 rewrites 200 MB while net free space jumps by +1.5 GB (stripping 1.7 GB -> 200 MB).
        let compactSample = ProcessWriteSample(key: key, logicalWrites: 200_000_000, physicalWrites: 200_000_000, name: "python3", executablePath: "/usr/bin/python3", parentPid: 1)
        let events = tracker.ingest(samples: [compactSample], volumeFreeBytes: ["/": 101_500_000_000], at: start.addingTimeInterval(2))

        // Must emit exactly ONE alert (no duplicate volume-level deletion alert) styled as .deletion.
        #expect(events.count == 1)
        guard case .started(let alert) = events[0] else {
            Issue.record("Expected single .started compaction deletion alert, got \(events)")
            return
        }
        #expect(alert.kind == .deletion)
        #expect(alert.bytesFreed == 1_500_000_000)
        #expect(alert.bytesWritten == 200_000_000)
        #expect(alert.origin.name == "python3")
    }

    @Test("Deletions inside ~/.Trash attribute Finder / Trash as origin")
    func trashDeletionAttributesFinderTrash() {
        let now = Date(timeIntervalSince1970: 1_700_000_010)
        let fsEvents = FSEventsTracker()
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "/Users/tom/.Trash/huge-video.mov", timestamp: now))
        let resolver = LiveDestinationResolver(fsEvents: fsEvents)
        let ctx = resolver.resolveDeletion(volumeMountPoint: "/", since: now.addingTimeInterval(-2), now: now)
        #expect(ctx.origin.name == "Finder / Trash")
        #expect(ctx.destination.displayPath.contains(".Trash/huge-video.mov"))

        // External volume /.Trashes/<uid>/ also attributes Finder / Trash.
        let extEvents = FSEventsTracker()
        extEvents.injectRemovalForTesting(RecentRemovalEvent(path: "/Volumes/Archive/.Trashes/501/old.mov", timestamp: now))
        let extResolver = LiveDestinationResolver(fsEvents: extEvents)
        let extCtx = extResolver.resolveDeletion(volumeMountPoint: "/Volumes/Archive", since: now.addingTimeInterval(-2), now: now)
        #expect(extCtx.origin.name == "Finder / Trash")
    }

    @Test("Background 64KB writers do NOT hijack unrelated bulk deletions on /")
    func smallBackgroundWritersDoNotHijackDeletions() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let fsEvents = FSEventsTracker()
        let resolver = LiveDestinationResolver(fsEvents: fsEvents)
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: resolver,
            trackerStartDate: start
        )

        let bg1 = ProcessKey(pid: 1111, startTimeSec: 1_699_999_000, startAbsTime: 1111)
        let bg2 = ProcessKey(pid: 1112, startTimeSec: 1_699_999_000, startAbsTime: 1112)
        #expect(tracker.ingest(
            samples: [
                ProcessWriteSample(key: bg1, logicalWrites: 0, physicalWrites: 0, name: "bgd1", executablePath: "/usr/bin/bgd1", parentPid: 1),
                ProcessWriteSample(key: bg2, logicalWrites: 0, physicalWrites: 0, name: "bgd2", executablePath: "/usr/bin/bgd2", parentPid: 1)
            ],
            volumeFreeBytes: ["/": 100_000_000_000],
            at: start
        ).isEmpty)

        // Two background processes each write 100 KB while an unrelated 200 MB deletion happens on /.
        let t1 = start.addingTimeInterval(1)
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "/Users/tom/Downloads/old.iso", timestamp: t1))
        let events = tracker.ingest(
            samples: [
                ProcessWriteSample(key: bg1, logicalWrites: 100_000, physicalWrites: 100_000, name: "bgd1", executablePath: "/usr/bin/bgd1", parentPid: 1),
                ProcessWriteSample(key: bg2, logicalWrites: 100_000, physicalWrites: 100_000, name: "bgd2", executablePath: "/usr/bin/bgd2", parentPid: 1)
            ],
            volumeFreeBytes: ["/": 100_200_000_000],
            at: t1
        )

        // Exactly ONE pure deletion alert must fire (neither background writer may hijack it).
        #expect(events.count == 1)
        guard case .started(let alert) = events[0] else {
            Issue.record("Expected single pure deletion alert, got \(events)")
            return
        }
        #expect(alert.kind == .deletion)
        #expect(alert.origin.key.pid == -1)
        #expect(alert.bytesFreed == 200_000_000)
    }

    @Test("Concurrent active download + unrelated rm -rf stays .write and emits separate .deletion")
    func concurrentWriteAndUnrelatedDeletionStaySeparate() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        struct DisjointResolver: DestinationResolving {
            func resolve(
                sample: ProcessWriteSample,
                observedWritePaths: Set<String>,
                observedFileSizes: [String: UInt64],
                previousOrigin: ProcessOrigin?,
                sessionStart: Date,
                now: Date
            ) -> ResolvedWriteContext {
                ResolvedWriteContext(
                    origin: ProcessOrigin(key: sample.key, name: "Google Chrome", executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
                    destination: WriteDestination(
                        primaryPath: "/Users/tom/Downloads/movie.mp4",
                        directoryPath: "/Users/tom/Downloads",
                        displayPath: "~/Downloads/movie.mp4",
                        volumeName: "Macintosh HD"
                    ),
                    confirmedWritePaths: ["/Users/tom/Downloads/movie.mp4"]
                )
            }
            func recentRemovalPaths(volumeMountPoint: String, since: Date) -> [String] {
                ["/Users/tom/Projects/old-archive/data.bin"]
            }
            func resolveDeletion(volumeMountPoint: String, since: Date, now: Date) -> ResolvedWriteContext {
                ResolvedWriteContext(
                    origin: ProcessOrigin(key: ProcessKey(pid: -1, startTimeSec: 0), name: "Filesystem Cleanup", executablePath: ""),
                    destination: WriteDestination(
                        primaryPath: "/Users/tom/Projects/old-archive",
                        directoryPath: "/Users/tom/Projects/old-archive",
                        displayPath: "~/Projects/old-archive/data.bin",
                        volumeName: "Macintosh HD",
                        fileCount: 1
                    )
                )
            }
        }

        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: DisjointResolver(),
            trackerStartDate: start
        )
        let chromeKey = ProcessKey(pid: 2222, startTimeSec: 1_699_999_000, startAbsTime: 2222)
        #expect(tracker.ingest(
            samples: [ProcessWriteSample(key: chromeKey, logicalWrites: 0, physicalWrites: 0, name: "Chrome", executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", parentPid: 1)],
            volumeFreeBytes: ["/": 100_000_000_000],
            at: start
        ).isEmpty)

        // Chrome writes 120 MB to ~/Downloads while an unrelated rm -rf frees 150 MB in ~/Projects/old-archive.
        let events = tracker.ingest(
            samples: [ProcessWriteSample(key: chromeKey, logicalWrites: 120_000_000, physicalWrites: 120_000_000, name: "Chrome", executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", parentPid: 1)],
            volumeFreeBytes: ["/": 100_150_000_000],
            at: start.addingTimeInterval(1)
        )

        #expect(events.count == 2)
        let startedAlerts: [WriteAlert] = events.compactMap {
            if case .started(let a) = $0 { return a }
            return nil
        }
        let chromeAlert = startedAlerts.first(where: { $0.sessionKey == chromeKey })
        let delAlert = startedAlerts.first(where: { $0.sessionKey.pid == -1 })
        #expect(chromeAlert?.kind == .write)
        #expect(delAlert?.kind == .deletion)
        #expect(delAlert?.bytesFreed == 150_000_000)
    }

    @Test("Free-space oscillation (+20MB/-20MB temp churn) does NOT trigger a 100MB deletion alert")
    func freeSpaceOscillationDoesNotTriggerDeletion() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: LiveDestinationResolver(),
            trackerStartDate: start
        )
        #expect(tracker.ingest(samples: [], volumeFreeBytes: ["/": 100_000_000_000], at: start).isEmpty)

        // Oscillate +20 MB / -20 MB six times (120 MB sum of positive ticks, 0 net bytes freed).
        for step in 1...12 {
            let free: UInt64 = (step % 2 == 1) ? 100_020_000_000 : 100_000_000_000
            let evs = tracker.ingest(samples: [], volumeFreeBytes: ["/": free], at: start.addingTimeInterval(Double(step)))
            #expect(evs.isEmpty)
        }
        #expect(tracker.activeAlerts.isEmpty)
    }

    @Test("Volume unmount/remount and post-sleep gaps do NOT fire spurious deletion alerts")
    func unmountRemountAndSleepGapDoNotAlert() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let tracker = WriteSessionTracker(
            settings: MizanuSettings(thresholdBytes: 100_000_000),
            resolver: LiveDestinationResolver(),
            trackerStartDate: start
        )
        #expect(tracker.ingest(
            samples: [],
            volumeFreeBytes: ["/": 100_000_000_000, "/Volumes/USB": 10_000_000_000],
            at: start
        ).isEmpty)

        // USB unmounts at t+1, then a different larger USB mounts at t+2 with 500 GB free.
        #expect(tracker.ingest(samples: [], volumeFreeBytes: ["/": 100_000_000_000], at: start.addingTimeInterval(1)).isEmpty)
        #expect(tracker.ingest(
            samples: [],
            volumeFreeBytes: ["/": 100_000_000_000, "/Volumes/USB": 500_000_000_000],
            at: start.addingTimeInterval(2)
        ).isEmpty)

        // System sleeps for 120 seconds (>15s gap) while macOS frees 4 GB of sleepimage/snapshots.
        #expect(tracker.ingest(
            samples: [],
            volumeFreeBytes: ["/": 104_000_000_000, "/Volumes/USB": 500_000_000_000],
            at: start.addingTimeInterval(122)
        ).isEmpty)
    }

    @Test("Deleted folder + child files resolve to the deleted folder rather than collapsing to home ~")
    func deletedFolderAndChildrenResolveCleanly() {
        let now = Date(timeIntervalSince1970: 1_700_000_010)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fsEvents = FSEventsTracker()
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "\(home)/old-project", timestamp: now))
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "\(home)/old-project/a.bin", timestamp: now))
        fsEvents.injectRemovalForTesting(RecentRemovalEvent(path: "\(home)/old-project/b.bin", timestamp: now))

        let resolver = LiveDestinationResolver(fsEvents: fsEvents)
        let ctx = resolver.resolveDeletion(volumeMountPoint: "/", since: now.addingTimeInterval(-2), now: now)
        #expect(ctx.destination.directoryPath == "\(home)/old-project")
        #expect(ctx.destination.directoryPath != home)
        #expect(ctx.destination.displayPath.contains("old-project (2 items)"))
    }

    @Test("WriteAlert.primaryBytes, APFS container prefix, and Mizanu self-protection")
    func primaryBytesAPFSContainerAndSelfProtection() {
        let compaction = WriteAlert(
            sessionKey: ProcessKey(pid: 100, startTimeSec: 1),
            kind: .deletion,
            origin: ProcessOrigin(key: ProcessKey(pid: 100, startTimeSec: 1), name: "sqlite3", executablePath: "/usr/bin/sqlite3"),
            destination: .unknown,
            bytesWritten: 200_000_000,
            bytesFreed: 60_000_000,
            bytesPerSecond: 0,
            startedAt: Date(),
            lastUpdatedAt: Date(),
            state: .completed
        )
        #expect(compaction.primaryBytes == 60_000_000)

        #expect(VolumeSpaceMonitor.apfsContainerPrefix(fromDevice: "/dev/disk3s5") == "/dev/disk3")
        #expect(VolumeSpaceMonitor.apfsContainerPrefix(fromDevice: "/dev/disk3s1s1") == "/dev/disk3")
        #expect(VolumeSpaceMonitor.apfsContainerPrefix(fromDevice: "devfs") == nil)

        #expect(LibProcInspector().isProtectedProcess(name: "Mizanu", executablePath: "/Applications/Mizanu.app/Contents/MacOS/Mizanu"))
    }
}
