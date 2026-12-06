#if os(macOS)
    import Foundation
    import MawCore
    import Virtualization

    /// What the Mac says about Rosetta for Linux (docs/decisions/0028-rosetta.md, decision 2):
    /// asked at each start of a distribution's machine and at each status request, never from a
    /// cached answer. Tests give fakes.
    public protocol RosettaPlatform: Sendable {
        /// `VZLinuxRosettaDirectoryShare.availability`.
        func availability() -> Rosetta.Availability
        /// Whether Intel binary translation is part of macOS (macOS 27 and later), so that there
        /// is nothing to install.
        var translationIsPartOfMacOS: Bool { get }
    }

    /// The Mac's own answer.
    public struct SystemRosettaPlatform: RosettaPlatform {
        public init() {}

        public func availability() -> Rosetta.Availability {
            switch VZLinuxRosettaDirectoryShare.availability {
            case .installed: .installed
            case .notInstalled: .notInstalled
            case .notSupported: .notSupported
            @unknown default: .notSupported
            }
        }

        public var translationIsPartOfMacOS: Bool {
            ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        }
    }

    /// For `mawd serve --rosetta-not-installed`: the Mac's answer about macOS, and `notInstalled`
    /// about Rosetta, so that the integration tests reach that path on any Mac.
    public struct NotInstalledRosettaPlatform: RosettaPlatform {
        let base: any RosettaPlatform

        public init(base: any RosettaPlatform) {
            self.base = base
        }

        public func availability() -> Rosetta.Availability { .notInstalled }

        public var translationIsPartOfMacOS: Bool { base.translationIsPartOfMacOS }
    }
#endif
