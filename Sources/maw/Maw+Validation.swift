import ArgumentParser
import MawCore

extension Maw {
    /// Turns the parsed flags into a single `Action`, or explains why the combination is invalid.
    func resolveAction() throws -> Action {
        let requests = self.requests
        if requests.count > 1 {
            throw ValidationError(
                "\(requests[0].displayName) cannot be combined with \(requests[1].displayName).")
        }
        let request = requests.first
        try validateListModifiers(for: request)
        try validateSessionOptions(for: request)
        if managing.name != nil,
            !(request.map { if case .install = $0 { true } else { false } } ?? false)
        {
            throw ValidationError(
                "\(CLIOption.name.displayName) can only be used with \(CLIOption.install.displayName)."
            )
        }
        if managing.format != nil,
            !(request.map { if case .export = $0 { true } else { false } } ?? false)
        {
            throw ValidationError(
                "\(CLIOption.format.displayName) can only be used with "
                    + "\(CLIOption.export.displayName).")
        }
        for (option, value) in [
            (CLIOption.setInterop, managing.setInterop), (.setRosetta, managing.setRosetta),
        ]
        where value != nil
            && !(request.map {
                switch $0 {
                case .manage, .importDistro: true
                default: false
                }
            } ?? false)
        {
            throw ValidationError(
                "\(option.displayName) can only be used with "
                    + "\(CLIOption.manage.displayName) or \(CLIOption.import.displayName).")
        }
        if managing.yes,
            !(request.map { if case .unregister = $0 { true } else { false } } ?? false)
        {
            throw ValidationError(
                "\(CLIOption.yes.displayName) can only be used with "
                    + "\(CLIOption.unregister.displayName).")
        }

        if managing.force,
            !(request.map {
                switch $0 {
                case .terminate, .shutdown: true
                default: false
                }
            } ?? false)
        {
            throw ValidationError(
                "\(CLIOption.force.displayName) can only be used with "
                    + "\(CLIOption.terminate.displayName) or \(CLIOption.shutdown.displayName).")
        }

        let session = Session(
            distro: running.distribution, user: running.user, directory: running.directory)

        switch request {
        case nil:
            if let operand {
                // Unreachable through `main`: the normalizer turns a bare operand into a command.
                throw ValidationError(
                    "Unexpected argument '\(operand)'. To run a command, put it after --.")
            }
            return .shell(session)
        case .command(let command):
            try expectNoOperands(after: "a command")
            return .run(command, session)
        case .exec(let command):
            try expectNoOperands(after: CLIOption.exec.displayName)
            if command.isEmpty {
                throw ValidationError(
                    "\(CLIOption.exec.displayName) needs a command to run: "
                        + "maw -e <command> [<argument>...].")
            }
            return .exec(command, session)
        case .install:
            return .install(
                InstallOptions(distro: try installTarget(), name: managing.name, user: running.user)
            )
        case .list:
            try expectNoOperands(after: CLIOption.list.displayName)
            if managing.online {
                return .list(.online)
            }
            return .list(
                .installed(
                    ListOptions(
                        verbose: managing.verbose, running: managing.running,
                        quiet: managing.quiet)))
        case .setDefault(let name):
            try expectNoOperands(after: CLIOption.setDefault.displayName)
            return .setDefault(name)
        case .terminate(let name):
            try expectNoOperands(after: CLIOption.terminate.displayName)
            return .terminate(name, force: managing.force)
        case .manage(let name):
            try expectNoOperands(after: CLIOption.manage.displayName)
            switch (try switchValue(.setInterop), try switchValue(.setRosetta)) {
            case (let enabled?, nil):
                return .setInterop(name, enabled: enabled)
            case (nil, let enabled?):
                return .setRosetta(name, enabled: enabled)
            case (nil, nil):
                throw ValidationError(
                    "\(CLIOption.manage.displayName) needs what to change: "
                        + "maw --manage <distro> --set-interop <true|false>, or "
                        + "--set-rosetta <true|false>.")
            case (_?, _?):
                throw ValidationError(
                    "\(CLIOption.manage.displayName) changes one setting at a time: give "
                        + "\(CLIOption.setInterop.displayName) or "
                        + "\(CLIOption.setRosetta.displayName), and run it again for the other.")
            }
        case .shutdown:
            try expectNoOperands(after: CLIOption.shutdown.displayName)
            return .shutdown(force: managing.force)
        case .export(let name):
            let file = try fileOperand(for: CLIOption.export, purpose: "write")
            return .export(
                name, file: file, format: ArchiveFormat.format(given: managing.format, file: file))
        case .importDistro(let name):
            return .importDistro(
                name, file: try fileOperand(for: CLIOption.import, purpose: "read"),
                user: running.user, interop: try switchValue(.setInterop),
                rosetta: try switchValue(.setRosetta))
        case .unregister(let name):
            try expectNoOperands(after: CLIOption.unregister.displayName)
            return .unregister(name, yes: managing.yes)
        case .status:
            try expectNoOperands(after: CLIOption.status.displayName)
            return .status
        case .version:
            try expectNoOperands(after: CLIOption.version.displayName)
            return .version
        }
    }

    /// The value of `--set-interop` or `--set-rosetta`: `true` or `false`, as `wsl --manage`
    /// takes them, or `nil` when it is not given.
    private func switchValue(_ option: CLIOption) throws -> Bool? {
        let given = option == .setRosetta ? managing.setRosetta : managing.setInterop
        guard let value = given else { return nil }
        switch value {
        case "true": return true
        case "false": return false
        default:
            throw ValidationError("\(option.displayName) takes true or false, not '\(value)'.")
        }
    }

    /// Every action the user asked for, in a fixed order. More than one is an error.
    private var requests: [Request] {
        var requests: [Request] = []
        if managing.install { requests.append(.install) }
        if managing.list { requests.append(.list) }
        if let name = managing.setDefault { requests.append(.setDefault(name)) }
        if let name = managing.terminate { requests.append(.terminate(name)) }
        if let name = managing.manage { requests.append(.manage(name)) }
        if managing.shutdown { requests.append(.shutdown) }
        if let name = managing.export { requests.append(.export(name)) }
        if let name = managing.import { requests.append(.importDistro(name)) }
        if let name = managing.unregister { requests.append(.unregister(name)) }
        if general.status { requests.append(.status) }
        if general.version { requests.append(.version) }
        if running.exec {
            requests.append(.exec(command))
        } else if !command.isEmpty {
            requests.append(.command(command))
        }
        return requests
    }

    /// `--running` and `--quiet` combine with each other; `--verbose` combines with
    /// `--running` but not with `--quiet`; none of them combines with `--online`. All four need
    /// `--list`.
    private func validateListModifiers(for request: Request?) throws {
        let given: [(option: CLIOption, isSet: Bool)] = [
            (.verbose, managing.verbose), (.running, managing.running),
            (.quiet, managing.quiet), (.online, managing.online),
        ]
        func isSet(_ option: CLIOption) -> Bool {
            given.contains { $0.option == option && $0.isSet }
        }
        let conflicts: [(CLIOption, CLIOption)] = [
            (.verbose, .online), (.running, .online), (.quiet, .online), (.quiet, .verbose),
        ]
        for (first, second) in conflicts where isSet(first) && isSet(second) {
            throw ValidationError(
                "\(first.displayName) cannot be combined with \(second.displayName).")
        }
        guard case .list = request else {
            for (option, isSet) in given where isSet {
                throw ValidationError(
                    "\(option.displayName) can only be used with \(CLIOption.list.displayName).")
            }
            return
        }
    }

    private func validateSessionOptions(for request: Request?) throws {
        guard let request else { return }
        let given: [(option: CLIOption, isSet: Bool)] = [
            (.distribution, running.distribution != nil),
            (.user, running.user != nil),
            (.cd, running.directory != nil),
        ]
        for (option, isSet) in given where isSet {
            let accepted =
                switch option {
                case .distribution: request.acceptsDistribution
                case .user: request.acceptsUser
                default: request.acceptsSession
                }
            if !accepted {
                throw ValidationError(
                    "\(request.displayName) cannot be combined with \(option.displayName).")
            }
        }
    }

    /// The distribution named after `--install` or with `-d`, or `nil` for the recommended one.
    private func installTarget() throws -> DistroName? {
        guard let operand else {
            return running.distribution
        }
        if running.distribution != nil {
            throw ValidationError(
                "Name the distribution to install either after \(CLIOption.install.displayName) "
                    + "or with \(CLIOption.distribution.displayName), not both.")
        }
        do {
            return try DistroName(operand)
        } catch {
            throw ValidationError(
                [error.errorDescription, error.recoverySuggestion].compactMap { $0 }
                    .joined(separator: " "))
        }
    }

    private func fileOperand(for option: CLIOption, purpose: String) throws -> String {
        guard let operand else {
            throw ValidationError(
                "\(option.displayName) needs a file to \(purpose): "
                    + "maw --\(option.long) <distro> <file>.")
        }
        return operand
    }

    private func expectNoOperands(after name: String) throws {
        if let operand {
            throw ValidationError("Unexpected argument '\(operand)' after \(name).")
        }
    }
}

/// An action as requested on the command line, before its operands are checked.
private enum Request {
    case install
    case list
    case setDefault(DistroName)
    case terminate(DistroName)
    case manage(DistroName)
    case shutdown
    case export(DistroName)
    case importDistro(DistroName)
    case unregister(DistroName)
    case status
    case version
    case exec([String])
    case command([String])

    var displayName: String {
        switch self {
        case .install: CLIOption.install.displayName
        case .list: CLIOption.list.displayName
        case .setDefault: CLIOption.setDefault.displayName
        case .terminate: CLIOption.terminate.displayName
        case .manage: CLIOption.manage.displayName
        case .shutdown: CLIOption.shutdown.displayName
        case .export: CLIOption.export.displayName
        case .importDistro: CLIOption.import.displayName
        case .unregister: CLIOption.unregister.displayName
        case .status: CLIOption.status.displayName
        case .version: CLIOption.version.displayName
        case .exec: CLIOption.exec.displayName
        case .command: "a command"
        }
    }

    /// Whether `-d` applies. `--install -d <distro>` names the distribution to install.
    var acceptsDistribution: Bool {
        switch self {
        case .install, .exec, .command: true
        default: false
        }
    }

    /// Whether `-u` applies. `--install -u <user>` names the account to create, and
    /// `--import -u <user>` the default user, which must exist in the archive.
    var acceptsUser: Bool {
        switch self {
        case .install, .importDistro, .exec, .command: true
        default: false
        }
    }

    /// Whether `--cd` applies.
    var acceptsSession: Bool {
        switch self {
        case .exec, .command: true
        default: false
        }
    }
}
