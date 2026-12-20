import Testing

@testable import mawd

/// `mawd install` and `mawd uninstall` (docs/decisions/0031-stopping-a-busy-guest.md,
/// decision 10).
@Suite struct DaemonCommandOptionsTests {
    @Test func takesForce() throws {
        #expect((try Mawd.parseAsRoot(["install"]) as? Install)?.force == false)
        #expect((try Mawd.parseAsRoot(["install", "--force"]) as? Install)?.force == true)
        #expect((try Mawd.parseAsRoot(["uninstall"]) as? Uninstall)?.force == false)
        #expect((try Mawd.parseAsRoot(["uninstall", "--force"]) as? Uninstall)?.force == true)
    }

    @Test(arguments: ["install", "uninstall"])
    func explainsForce(_ command: String) {
        let help = Mawd.helpMessage(for: command == "install" ? Install.self : Uninstall.self)
        #expect(help.contains("--force"))
        #expect(help.contains("can leave packages half-installed"))
    }
}
