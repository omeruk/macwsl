import ArgumentParser
import MawCommandLine
import MawCore
import MawXPC
import Testing

@testable import maw

/// The text and exit status of every form of `maw --list` without `--online`.
@Suite struct InstalledListTests {
    static func name(_ text: String) -> DistroName {
        try! DistroName(text)
    }

    /// Two distributions, the first the default and running, as the plan's examples show them.
    static let two = DistributionList(
        distributions: [
            DistributionEntry(name: name("Ubuntu-24.04"), state: .running),
            DistributionEntry(
                name: name("maw-test-work"), state: .stopped, interop: false, rosetta: false),
        ],
        defaultDistribution: name("Ubuntu-24.04"))

    /// One distribution in each state, with a default that is stopped.
    static let everyState = DistributionList(
        distributions: [
            DistributionEntry(name: name("a-running"), state: .running),
            DistributionEntry(name: name("b-starting"), state: .starting),
            DistributionEntry(name: name("c-stopped"), state: .stopped),
            DistributionEntry(name: name("d-stopping"), state: .stopping),
        ],
        defaultDistribution: name("c-stopped"))

    static let noneRunning = DistributionList(
        distributions: [
            DistributionEntry(name: name("Ubuntu-24.04"), state: .stopped),
            DistributionEntry(name: name("maw-test-work"), state: .stopped),
        ],
        defaultDistribution: name("Ubuntu-24.04"))

    static let nothing = DistributionList(distributions: [], defaultDistribution: nil)

    /// What `maw` prints for `list` and `options`, and the exit status it ends with.
    private func run(_ list: DistributionList, _ options: ListOptions) -> (
        output: String, status: Int32
    ) {
        do {
            return (try Reports.installed(list, options), 0)
        } catch {
            let failure = Maw.failure(for: error)
            return (failure?.output ?? "", failure?.exitCode.rawValue ?? 0)
        }
    }

    private func expectWithinEightyColumns(
        _ text: String, columns: Int = 80, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for line in text.split(separator: "\n") {
            #expect(line.count <= columns, "\(line.count): \(line)", sourceLocation: sourceLocation)
        }
    }

    // MARK: With distributions installed

    /// While the settings have errors, the verbose list says so under the table.
    @Test func notesSettingsWithErrorsInTheVerboseList() {
        var list = Self.noneRunning
        list.invalidSettings = "~/.mawconfig"
        let verbose = run(list, ListOptions(verbose: true)).output
        #expect(
            verbose.hasSuffix(
                "\n\n~/.mawconfig is not valid, so no distribution can start; maw --status says "
                    + "why.\nINTEROP and ROSETTA show the defaults, or a distribution's own "
                    + "switch.\n"))
        expectWithinEightyColumns(verbose)
        #expect(run(list, ListOptions()).output == run(Self.noneRunning, ListOptions()).output)
    }

    @Test func listsTheNamesWithTheDefaultMarked() {
        let result = run(Self.two, ListOptions())
        #expect(
            result.output == """
                The installed distributions. * marks the default, which maw opens without -d.

                    NAME
                  * Ubuntu-24.04
                    maw-test-work

                """)
        #expect(result.status == 0)
        expectWithinEightyColumns(result.output)
    }

    @Test func addsTheStateWhenVerbose() {
        let result = run(Self.two, ListOptions(verbose: true))
        #expect(
            result.output == """
                The installed distributions. * marks the default, which maw opens without -d.

                    NAME           STATE    INTEROP  ROSETTA
                  * Ubuntu-24.04   Running  on       on
                    maw-test-work  Stopped  off      off

                """)
        #expect(result.status == 0)
        expectWithinEightyColumns(result.output)
    }

    @Test func namesWhatTheDistributionTurnedOffItself() {
        var list = Self.two
        list.distributions[0].offInGuest = [.automount, .interop, .browser]
        #expect(
            run(list, ListOptions(verbose: true)).output == """
                The installed distributions. * marks the default, which maw opens without -d.

                    NAME           STATE    INTEROP                    ROSETTA
                  * Ubuntu-24.04   Running  on (off in /etc/maw.conf)  on
                    maw-test-work  Stopped  off                        off

                Ubuntu-24.04: its /etc/maw.conf turns off /mnt/mac and BROWSER.

                """)
        // The Mac's switch is what counts where it is off.
        list.distributions[0].interop = false
        #expect(run(list, ListOptions(verbose: true)).output.contains("Running  off      on\n"))
        #expect(run(list, ListOptions()).output == run(Self.two, ListOptions()).output)
    }

    @Test func namesEveryState() {
        #expect(
            run(Self.everyState, ListOptions(verbose: true)).output == """
                The installed distributions. * marks the default, which maw opens without -d.

                    NAME        STATE     INTEROP  ROSETTA
                    a-running   Running   on       on
                    b-starting  Starting  on       on
                  * c-stopped   Stopped   on       on
                    d-stopping  Stopping  on       on

                """)
    }

    @Test func listsEveryMachineThatIsNotStoppedAsRunning() {
        #expect(
            run(Self.everyState, ListOptions(running: true)) == (
                """
                The running distributions. * marks the default, which maw opens without -d.

                    NAME
                    a-running
                    b-starting
                    d-stopping

                """, 0
            ))
        #expect(
            run(Self.two, ListOptions(verbose: true, running: true)) == (
                """
                The running distributions. * marks the default, which maw opens without -d.

                    NAME          STATE    INTEROP  ROSETTA
                  * Ubuntu-24.04  Running  on       on

                """, 0
            ))
    }

    @Test func printsNamesOnlyWhenQuiet() {
        #expect(run(Self.two, ListOptions(quiet: true)) == ("Ubuntu-24.04\nmaw-test-work\n", 0))
        #expect(
            run(Self.everyState, ListOptions(running: true, quiet: true))
                == ("a-running\nb-starting\nd-stopping\n", 0))
    }

    @Test func keepsTheOrderOfTheReply() {
        let list = DistributionList(
            distributions: [
                DistributionEntry(name: Self.name("Alpha"), state: .stopped),
                DistributionEntry(name: Self.name("beta"), state: .stopped),
            ],
            defaultDistribution: nil)
        #expect(run(list, ListOptions(quiet: true)).output == "Alpha\nbeta\n")
        // Without a default, no row is marked; the header still explains the marker.
        #expect(!run(list, ListOptions()).output.contains("  * "))
    }

    /// The longest name that maw accepts still fits in 80 columns without `--verbose`. With
    /// it, the state and both switches fit in 80 columns for names of up to 46 characters,
    /// and the longest name takes 96 (docs/known-limitations.md).
    @Test func fitsTheLongestNameInEightyColumns() {
        let longest = Self.name(String(repeating: "n", count: DistroName.maximumLength))
        let list = DistributionList(
            distributions: [DistributionEntry(name: longest, state: .stopping)],
            defaultDistribution: longest)
        for options in [ListOptions(), ListOptions(running: true)] {
            expectWithinEightyColumns(run(list, options).output)
        }
        expectWithinEightyColumns(run(list, ListOptions(verbose: true)).output, columns: 96)
        let long = Self.name(String(repeating: "n", count: 46))
        expectWithinEightyColumns(
            run(
                DistributionList(
                    distributions: [DistributionEntry(name: long, state: .stopping)],
                    defaultDistribution: long), ListOptions(verbose: true)
            ).output)
    }

    // MARK: With none running

    @Test(arguments: [ListOptions(running: true), ListOptions(verbose: true, running: true)])
    func saysThatNoneIsRunning(_ options: ListOptions) {
        #expect(run(Self.noneRunning, options) == ("No distribution is running.\n", 0))
    }

    @Test func printsNothingWhenQuietAndNoneIsRunning() {
        #expect(run(Self.noneRunning, ListOptions(running: true, quiet: true)) == ("", 0))
    }

    @Test(arguments: [ListOptions(), ListOptions(verbose: true), ListOptions(quiet: true)])
    func listsStoppedDistributionsWithoutRunning(_ options: ListOptions) {
        let result = run(Self.noneRunning, options)
        #expect(result.status == 0)
        #expect(result.output.contains("maw-test-work"))
    }

    // MARK: With nothing installed

    @Test(arguments: [
        ListOptions(), ListOptions(verbose: true), ListOptions(running: true),
        ListOptions(verbose: true, running: true),
    ])
    func reportsThatNothingIsInstalled(_ options: ListOptions) {
        #expect(
            run(Self.nothing, options) == (
                """
                maw: No Linux distribution is installed.
                Install Ubuntu with maw --install.

                """, 1
            ))
    }

    @Test(arguments: [ListOptions(quiet: true), ListOptions(running: true, quiet: true)])
    func printsNothingWhenQuietAndNothingIsInstalled(_ options: ListOptions) {
        #expect(run(Self.nothing, options) == ("", 0))
    }
}
