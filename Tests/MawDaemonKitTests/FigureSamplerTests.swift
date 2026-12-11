import Darwin
import Foundation
import MawCore
import MawProtocol
import MawVirtualization
import MawXPC
import Testing
import os

@testable import MawDaemonKit

/// The sampler, with fake machines, a fake process table, and the test clock.
@Suite(.timeLimit(.minutes(2))) struct FigureSamplerTests {
    /// A registry whose state changes reach a sampler, as `mawd serve` connects them, with
    /// installed distributions whose disk images exist.
    final class Sampling: Sendable {
        let clock = TestClock()
        let factory: FakeFactory
        let registry: MachineRegistry<TestClock>
        let sampler: FigureSampler<TestClock>
        let distros: TemporaryStore
        let processes = FakeProcessTable([])
        let lines = LogLines()
        private let follower: Task<Void, Never>

        init(
            _ names: [String] = ["Ubuntu-24.04"], factory: FakeFactory = FakeFactory(),
            idleTimeout: Duration = .seconds(600)
        ) throws {
            self.factory = factory
            distros = try TemporaryStore()
            let (changes, continuation) = AsyncStream.makeStream(of: Void.self)
            registry = MachineRegistry(
                clock: clock, idleTimeout: idleTimeout, log: lines.log, factory: factory.factory,
                stateChanged: { continuation.yield() })
            sampler = FigureSampler(
                clock: clock, registry: registry, store: distros.store, processes: processes,
                log: lines.log)
            follower = Task { [sampler] in
                for await _ in changes {
                    await sampler.machinesChanged()
                }
            }
            for (index, name) in names.enumerated() {
                try distros.install(name)
                let disk = distros.store.paths.diskImage(for: try DistroName(name))
                try Data(repeating: 1, count: 4096).write(to: disk)
                let identity = try #require(FileIdentity(path: disk.path(percentEncoded: false)))
                processes.replace(
                    .init(
                        id: pid_t(500 + index), path: MachineProcessFinder.executablePath,
                        user: getuid(), files: [identity]))
            }
        }

        deinit {
            follower.cancel()
        }

        func machine(_ name: String) -> MachineID {
            .distribution(try! DistroName(name))
        }

        /// The newest fake machine of `name`.
        func fake(_ name: String) -> FakeMachine? {
            factory.machines.last { $0.machine == machine(name) }
        }

        func start(_ name: String) async throws {
            try await registry.start(machine(name))
        }

        /// Waits until no sample is in progress and `count` tasks sleep on the clock: one idle
        /// timer per running machine, and the sampler's timer.
        func settle(sleepers count: Int) async throws {
            try await eventually("\(count) sleepers and no sample") {
                await !sampler.isBusy && clock.sleeperCount == count
            }
        }

        /// The figures of `name` in the newest snapshot.
        func figures(_ name: String) async -> DistributionFigures? {
            await sampler.snapshot(after: 0)?.distributions.first {
                $0.name.rawValue == name
            }
        }
    }

    @Test func doesNothingWithoutAWatcher() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        await Task.megaYield()
        sampling.clock.advance(by: .seconds(15))
        await Task.megaYield()
        #expect(sampling.fake("Ubuntu-24.04")?.sampleCalls == 0)
        #expect(await !sampling.sampler.hasTimer)
        // A machine that runs while nothing watches is never looked up.
        #expect(sampling.processes.openFilesRead.isEmpty)
    }

    @Test func holdsNoTimerWhileNothingRuns() async throws {
        let sampling = try Sampling()
        await sampling.sampler.addWatcher()
        #expect(await !sampling.sampler.hasTimer)
        #expect(sampling.clock.sleeperCount == 0)
        // Watching starts no machine.
        #expect(sampling.factory.machines.isEmpty)
    }

    @Test func samplesAtOnceWhenWatchingStartsThenEveryInterval() async throws {
        let sampling = try Sampling(["Alpha", "Ubuntu-24.04"])
        try await sampling.start("Alpha")
        try await sampling.start("Ubuntu-24.04")
        await sampling.sampler.addWatcher()
        try await eventually("both machines sampled") {
            sampling.fake("Alpha")?.sampleCalls == 1
                && sampling.fake("Ubuntu-24.04")?.sampleCalls == 1
        }
        #expect(await sampling.sampler.hasTimer)
        try await sampling.settle(sleepers: 3)
        sampling.clock.advance(by: .milliseconds(1_499))
        await Task.megaYield()
        #expect(sampling.fake("Alpha")?.sampleCalls == 1)
        sampling.clock.advance(by: .milliseconds(1))
        try await eventually("the second sample") {
            sampling.fake("Alpha")?.sampleCalls == 2
                && sampling.fake("Ubuntu-24.04")?.sampleCalls == 2
        }
        let figures = try #require(await sampling.figures("Ubuntu-24.04"))
        #expect(figures.memoryUsedBytes == 412 << 20)
        #expect(figures.ipv4Address == "192.168.64.3")
        #expect(figures.hostMemoryBytes == 5_010_000)
    }

    /// A tick that runs after the last watcher has left, because the timer had woken before
    /// its cancellation, does not take the place of the next watch's immediate sample.
    @Test func samplesAtOnceAfterALateTick() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        let fake = try #require(sampling.fake("Ubuntu-24.04"))
        await sampling.sampler.addWatcher()
        try await eventually { fake.sampleCalls == 1 }
        try await sampling.settle(sleepers: 2)
        await sampling.sampler.removeWatcher()
        await sampling.sampler.tick()
        try await sampling.settle(sleepers: 1)
        let calls = fake.sampleCalls
        await sampling.sampler.addWatcher()
        try await eventually("the next watch's immediate sample") {
            fake.sampleCalls == calls + 1
        }
        try await eventually {
            await sampling.figures("Ubuntu-24.04")?.memoryUsedBytes != nil
        }
    }

    @Test func samplesAMachineThatStartsWhileWatchedAtOnce() async throws {
        let sampling = try Sampling()
        await sampling.sampler.addWatcher()
        try await sampling.start("Ubuntu-24.04")
        try await eventually("the first sample") {
            sampling.fake("Ubuntu-24.04")?.sampleCalls == 1
        }
        #expect(await sampling.sampler.hasTimer)
    }

    @Test func endsTheTimerWhenTheLastMachineStopsAndResumesIt() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        await sampling.sampler.addWatcher()
        try await eventually { await sampling.sampler.hasTimer }
        _ = await sampling.registry.terminate(sampling.machine("Ubuntu-24.04"), reason: "test")
        try await eventually("the timer's end") { await !sampling.sampler.hasTimer }
        try await sampling.start("Ubuntu-24.04")
        try await eventually("an immediate sample of the new run") {
            sampling.fake("Ubuntu-24.04")?.sampleCalls == 1
        }
        #expect(sampling.factory.machines.count == 2)
        #expect(await sampling.sampler.hasTimer)
    }

    @Test func samplesOncePerIntervalForSeveralWatchers() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        for _ in 0..<3 {
            await sampling.sampler.addWatcher()
        }
        try await eventually { sampling.fake("Ubuntu-24.04")?.sampleCalls == 1 }
        try await sampling.settle(sleepers: 2)
        sampling.clock.advance(by: .milliseconds(1_500))
        try await eventually { sampling.fake("Ubuntu-24.04")?.sampleCalls == 2 }
        await Task.megaYield()
        #expect(sampling.fake("Ubuntu-24.04")?.sampleCalls == 2)
        // A snapshot with the figures, which a later watch must not receive.
        try await eventually {
            await sampling.figures("Ubuntu-24.04")?.memoryUsedBytes != nil
        }
        // Watching stops with the last watcher only.
        await sampling.sampler.removeWatcher()
        await sampling.sampler.removeWatcher()
        #expect(await sampling.sampler.hasTimer)
        await sampling.sampler.removeWatcher()
        #expect(await !sampling.sampler.hasTimer)
        // The next watch starts without the figures of the last one.
        let figures = await sampling.figures("Ubuntu-24.04")
        #expect(figures?.state == .running && figures?.memoryUsedBytes == nil)
        #expect(figures?.hostMemoryBytes == nil && figures?.cpuPercent == nil)
    }

    @Test func doesNotSampleAMachineThatStartsOrStops() async throws {
        let sampling = try Sampling(
            factory: FakeFactory(holdsStop: true) { _ in (nil, true) })
        await sampling.sampler.addWatcher()
        let starting = Task { try await sampling.start("Ubuntu-24.04") }
        try await eventually { sampling.fake("Ubuntu-24.04")?.isWaitingToStart == true }
        sampling.clock.advance(by: .seconds(3))
        await Task.megaYield()
        let fake = try #require(sampling.fake("Ubuntu-24.04"))
        #expect(fake.sampleCalls == 0)
        #expect(await !sampling.sampler.hasTimer)
        fake.finishStart()
        try await starting.value
        try await eventually { fake.sampleCalls == 1 }
        let stopping = Task {
            await sampling.registry.terminate(sampling.machine("Ubuntu-24.04"), reason: "test")
        }
        try await eventually { fake.isWaitingToStop }
        try await eventually("the timer's end") { await !sampling.sampler.hasTimer }
        sampling.clock.advance(by: .seconds(3))
        await Task.megaYield()
        #expect(fake.sampleCalls == 1)
        fake.finishStop()
        _ = await stopping.value
    }

    /// Watching takes no lease: a machine with no session stops after the idle timeout.
    @Test func doesNotKeepAMachineRunning() async throws {
        let sampling = try Sampling(idleTimeout: .seconds(3))
        try await sampling.start("Ubuntu-24.04")
        await sampling.sampler.addWatcher()
        try await eventually { sampling.fake("Ubuntu-24.04")?.sampleCalls == 1 }
        #expect(await sampling.registry.status().first?.sessionCount == 0)
        sampling.clock.advance(by: .seconds(3))
        try await eventually("the idle stop") {
            await sampling.registry.status().isEmpty
        }
        #expect(sampling.fake("Ubuntu-24.04")?.stopCalls == 1)
        try await eventually("the timer's end") { await !sampling.sampler.hasTimer }
        // Nothing starts it again.
        sampling.clock.advance(by: .seconds(15))
        await Task.megaYield()
        #expect(sampling.factory.machines.count == 1)
    }

    /// A guest that does not answer within a second leaves MEMORY empty for that sample, and
    /// is not asked again until its request ends.
    @Test func boundsTheGuestsAnswerAndKeepsOneRequestInFlight() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        let fake = try #require(sampling.fake("Ubuntu-24.04"))
        fake.holdSamples()
        await sampling.sampler.addWatcher()
        try await eventually { fake.sampleCalls == 1 }
        // The idle timer, the sampler's timer, and the guest request's timeout.
        try await eventually { sampling.clock.sleeperCount == 3 }
        sampling.clock.advance(by: .seconds(1))
        try await eventually("the sample without the guest's figures") {
            let figures = await sampling.figures("Ubuntu-24.04")
            return figures?.hostMemoryBytes != nil && figures?.memoryUsedBytes == nil
        }
        sampling.clock.advance(by: .milliseconds(500))
        try await eventually("the second sample") {
            await sampling.figures("Ubuntu-24.04")?.cpuPercent != nil
        }
        #expect(fake.sampleCalls == 1)
        fake.releaseSamples()
        try await sampling.settle(sleepers: 2)
        sampling.clock.advance(by: .milliseconds(1_500))
        try await eventually("a sample with the guest's figures") {
            await sampling.figures("Ubuntu-24.04")?.memoryUsedBytes == 412 << 20
        }
        #expect(fake.sampleCalls == 2)
    }

    /// When the guest answers, the guest task must report the answer before it cancels the
    /// timeout task. The cancelled sleep throws, and the timeout task then reports no answer,
    /// which would discard the answer if it came first. The test clock holds the guest task in
    /// the cancellation for up to 2 seconds, while the sampler publishes the figures: they
    /// arrive only if the answer was reported before the cancellation.
    @Test func reportsTheGuestsAnswerBeforeCancellingItsTimeout() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        let fake = try #require(sampling.fake("Ubuntu-24.04"))
        fake.holdSamples()
        await sampling.sampler.addWatcher()
        try await eventually { fake.sampleCalls == 1 }
        // The idle timer, the sampler's timer, and the guest request's timeout.
        try await eventually { sampling.clock.sleeperCount == 3 }
        let start = try #require(await sampling.sampler.snapshot(after: 0)).sequence
        let published = OSAllocatedUnfairLock(initialState: false)
        let watcher = Task { [sampler = sampling.sampler] in
            var after = start
            while let snapshot = await sampler.snapshot(after: after) {
                if snapshot.distributions.first?.memoryUsedBytes == 412 << 20 {
                    published.withLock { $0 = true }
                    return
                }
                after = snapshot.sequence
            }
        }
        defer { watcher.cancel() }
        let publishedWhenCancelled = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        sampling.clock.whenCancelling = {
            let deadline = ContinuousClock.now + .seconds(2)
            while !published.withLock({ $0 }), ContinuousClock.now < deadline {
                usleep(1_000)
            }
            publishedWhenCancelled.withLock { $0 = published.withLock { $0 } }
        }
        fake.releaseSamples()
        try await eventually { publishedWhenCancelled.withLock { $0 } != nil }
        #expect(
            publishedWhenCancelled.withLock { $0 } == true,
            "the timeout was cancelled before the answer was reported")
        #expect(fake.sampleCalls == 1)
    }

    /// `sampleFailed`, and a malformed `sampled`, which the client reports as
    /// `guestAgentFailed`, leave MEMORY empty, and the machine runs on.
    @Test func reportsAFailedSampleAsEmptyMemory() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        let fake = try #require(sampling.fake("Ubuntu-24.04"))
        await sampling.sampler.addWatcher()
        try await eventually {
            await sampling.figures("Ubuntu-24.04")?.memoryUsedBytes == 412 << 20
        }
        let failures: [Result<GuestSample, MawError>] = [
            .failure(.guestAgentFailed(reason: "sample: /proc/meminfo has no MemAvailable")),
            .failure(.guestAgentFailed(reason: "sample: the frame could not be decoded")),
            // More available than total, which the decoder rejects, is not subtracted.
            .success(
                GuestSample(
                    memoryTotalBytes: 1, memoryAvailableBytes: 2, ipv4Address: "10.0.0.2",
                    defaultUser: "ayse")),
        ]
        for failure in failures {
            fake.sampleResult.withLock { $0 = failure }
            try await sampling.settle(sleepers: 2)
            sampling.clock.advance(by: .milliseconds(1_500))
            try await eventually("an empty MEMORY") {
                let figures = await sampling.figures("Ubuntu-24.04")
                return figures?.memoryUsedBytes == nil && figures?.ipv4Address == nil
                    && figures?.hostMemoryBytes != nil
            }
            #expect(await sampling.figures("Ubuntu-24.04")?.state == .running)
            fake.sampleResult.withLock { $0 = .success(FakeMachine.defaultSample) }
            try await sampling.settle(sleepers: 2)
            sampling.clock.advance(by: .milliseconds(1_500))
            try await eventually("MEMORY again") {
                await sampling.figures("Ubuntu-24.04")?.memoryUsedBytes == 412 << 20
            }
        }
        #expect(fake.stopCalls == 0)
        #expect(!sampling.lines.all.contains { $0.contains("MemAvailable") })
    }

    /// Every published sample counts, a failed one too, so that the app's chart keeps one
    /// slot per sample; a new watch and a new run count from 1 again.
    @Test func numbersEverySampleOfARunAndWatch() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        let fake = try #require(sampling.fake("Ubuntu-24.04"))
        // Before the first sample of a watch, the snapshot has no number.
        #expect(await sampling.figures("Ubuntu-24.04")?.sampleNumber == nil)
        await sampling.sampler.addWatcher()
        try await eventually("the first sample") {
            await sampling.figures("Ubuntu-24.04")?.sampleNumber == 1
        }
        fake.sampleResult.withLock {
            $0 = .failure(.guestAgentFailed(reason: "sample: /proc/meminfo has no MemAvailable"))
        }
        try await sampling.settle(sleepers: 2)
        sampling.clock.advance(by: .milliseconds(1_500))
        try await eventually("a failed sample counts") {
            let figures = await sampling.figures("Ubuntu-24.04")
            return figures?.sampleNumber == 2 && figures?.memoryUsedBytes == nil
        }
        fake.sampleResult.withLock { $0 = .success(FakeMachine.defaultSample) }
        try await sampling.settle(sleepers: 2)
        sampling.clock.advance(by: .milliseconds(1_500))
        try await eventually("the third sample") {
            await sampling.figures("Ubuntu-24.04")?.sampleNumber == 3
        }
        let first = try #require(await sampling.figures("Ubuntu-24.04")?.run)
        // A watch that ends and starts again in the same run counts from 1.
        await sampling.sampler.removeWatcher()
        #expect(await sampling.figures("Ubuntu-24.04")?.sampleNumber == nil)
        await sampling.sampler.addWatcher()
        try await eventually("the first sample of the next watch") {
            let figures = await sampling.figures("Ubuntu-24.04")
            return figures?.sampleNumber == 1 && figures?.run == first
        }
        // A new run counts from 1.
        _ = await sampling.registry.terminate(sampling.machine("Ubuntu-24.04"), reason: "test")
        try await sampling.start("Ubuntu-24.04")
        try await eventually("the first sample of the next run") {
            let figures = await sampling.figures("Ubuntu-24.04")
            return figures?.sampleNumber == 1 && figures?.run != first && figures?.run != nil
        }
    }

    @Test func computesCPUFromTwoReadings() async throws {
        let sampling = try Sampling()
        try await sampling.start("Ubuntu-24.04")
        await sampling.sampler.addWatcher()
        try await eventually {
            await sampling.figures("Ubuntu-24.04")?.hostMemoryBytes != nil
        }
        #expect(await sampling.figures("Ubuntu-24.04")?.cpuPercent == nil)
        let disk = sampling.distros.store.paths.diskImage(for: try DistroName("Ubuntu-24.04"))
        let identity = try #require(FileIdentity(path: disk.path(percentEncoded: false)))
        // 750 ms of CPU time over 1.5 s is half a core.
        sampling.processes.replace(
            .init(
                id: 500, path: MachineProcessFinder.executablePath, user: getuid(),
                files: [identity], cpuNanoseconds: 500_000 + 750_000_000))
        try await sampling.settle(sleepers: 2)
        sampling.clock.advance(by: .milliseconds(1_500))
        try await eventually("the CPU figure") {
            await sampling.figures("Ubuntu-24.04")?.cpuPercent == 50
        }
    }

    /// The lookup runs at the first sample of a run, then at each sample while it finds
    /// nothing, at most 10 more times; it is logged once, and runs again for the next run.
    @Test func looksUpTheProcessAtMostElevenTimesPerRun() async throws {
        let sampling = try Sampling()
        // The machine's process has another file open, so that the lookup finds nothing.
        sampling.processes.replace(
            .init(
                id: 500, path: MachineProcessFinder.executablePath, user: getuid(),
                files: [FileIdentity(device: 1, inode: 1)]))
        try await sampling.start("Ubuntu-24.04")
        #expect(sampling.processes.openFilesRead.isEmpty)
        await sampling.sampler.addWatcher()
        for samples in 1...15 {
            try await eventually("sample \(samples)") {
                sampling.fake("Ubuntu-24.04")?.sampleCalls == samples
            }
            try await sampling.settle(sleepers: 2)
            sampling.clock.advance(by: .milliseconds(1_500))
        }
        #expect(sampling.processes.openFilesRead.count == 11)
        #expect(
            sampling.lines.count(
                containing: "Ubuntu-24.04: its virtual machine process was not found; "
                    + "CPU and host memory stay empty until it restarts") == 1)
        #expect(await sampling.figures("Ubuntu-24.04")?.cpuPercent == nil)
        let firstRun = await sampling.figures("Ubuntu-24.04")?.run
        _ = await sampling.registry.terminate(sampling.machine("Ubuntu-24.04"), reason: "test")
        try await sampling.start("Ubuntu-24.04")
        try await eventually("the next run's lookup") {
            sampling.processes.openFilesRead.count == 12
        }
        let secondRun = await sampling.figures("Ubuntu-24.04")?.run
        #expect(firstRun != nil && secondRun != nil && firstRun != secondRun)
    }

    @Test func reportsEveryDistributionInItsState() async throws {
        let sampling = try Sampling(["Alpha", "Ubuntu-24.04"])
        let kernel = sampling.distros.store.paths.kernelDirectory
        try FileManager.default.createDirectory(at: kernel, withIntermediateDirectories: true)
        for file in ["Image", "initramfs.cpio.gz"] {
            try Data().write(to: kernel.appending(path: file))
        }
        try Data(
            #"{"guestVersion":"x","gitCommit":"y","kernel":{"release":"6.18.99-next"}}"#.utf8
        ).write(to: kernel.appending(path: "manifest.json"))
        try await sampling.start("Ubuntu-24.04")
        await sampling.sampler.addWatcher()
        try await eventually {
            await sampling.figures("Ubuntu-24.04")?.memoryUsedBytes != nil
        }
        let snapshot = try #require(await sampling.sampler.snapshot(after: 0))
        #expect(snapshot.defaultDistribution?.rawValue == "Alpha")
        let alpha = try #require(snapshot.distributions.first)
        let disk = sampling.distros.store.paths.diskImage(for: alpha.name)
        var expected = DistributionFigures(
            name: alpha.name, state: .stopped, defaultUser: "ayse",
            diskImagePath: disk.path(percentEncoded: false))
        expected.diskAllocatedBytes = DiskImage.usage(disk)?.allocatedBytes
        expected.diskSizeBytes = 4096
        expected.kernelRelease = "6.18.99-next"
        #expect(alpha == expected)
        let ubuntu = try #require(snapshot.distributions.last)
        #expect(ubuntu.state == .running && ubuntu.kernelRelease == "6.18.57-maw")
        #expect(ubuntu.bootMilliseconds == 271 && ubuntu.memoryLimitBytes == 1 << 30)
        #expect(ubuntu.uptimeMilliseconds == 0 && ubuntu.run != nil)
        // The guest's own answer, which the test machine gives, over distro.json's.
        #expect(ubuntu.defaultUser == "fatma")
        #expect(ubuntu.diskSizeBytes == 4096)
    }

    /// The share that the guest reported mounted at the start, only while the machine runs.
    @Test func reportsTheMacShareOfARunningDistribution() async throws {
        let share = SharedDirectory(macPath: "/Users/ayse", linuxPath: "/mnt/mac")
        let sampling = try Sampling(["Ubuntu-24.04"], factory: FakeFactory(macShare: share))
        #expect(
            try #require(await sampling.sampler.snapshot(after: 0)).distributions.first?.macShare
                == nil)
        try await sampling.start("Ubuntu-24.04")
        await sampling.sampler.addWatcher()
        try await eventually { await sampling.figures("Ubuntu-24.04")?.state == .running }
        #expect(await sampling.figures("Ubuntu-24.04")?.macShare == share)
        _ = await sampling.registry.terminate(sampling.machine("Ubuntu-24.04"), reason: "test")
        try await eventually { await sampling.figures("Ubuntu-24.04")?.state == .stopped }
        #expect(await sampling.figures("Ubuntu-24.04")?.macShare == nil)
    }

    @Test func answersAtOnceOrWithTheNextChange() async throws {
        let sampling = try Sampling()
        let first = try #require(await sampling.sampler.snapshot(after: 0))
        #expect(first.distributions.map(\.state) == [.stopped])
        let next = Task { await sampling.sampler.snapshot(after: first.sequence) }
        await Task.megaYield()
        try await sampling.start("Ubuntu-24.04")
        let changed = try #require(await next.value)
        #expect(changed.sequence > first.sequence)
        #expect(changed.distributions.map(\.state) != [.stopped])
        // A cancelled wait ends without a snapshot.
        try await eventually { await sampling.figures("Ubuntu-24.04")?.state == .running }
        await Task.megaYield()
        let latest = try #require(await sampling.sampler.snapshot(after: 0))
        let cancelled = Task { await sampling.sampler.snapshot(after: latest.sequence) }
        await Task.megaYield()
        cancelled.cancel()
        #expect(await cancelled.value == nil)
    }
}

extension Task where Success == Never, Failure == Never {
    /// Lets other tasks run for a while, for checks that something does not happen.
    static func megaYield() async {
        for _ in 0..<50 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
}
