#if os(macOS)
    import Foundation
    import MawCore

    /// What a maw virtual machine consists of, independent of Virtualization.framework.
    ///
    /// `VirtualMachine` turns this value into a `VZVirtualMachineConfiguration` when it starts.
    /// Keeping framework types out of this interface lets callers build, compare, and pass
    /// configurations across actors freely.
    public struct VMConfiguration: Sendable, Equatable {
        /// A disk image attached as a virtio block device (`/dev/vda`, `/dev/vdb`, ...), in order.
        public struct Disk: Sendable, Equatable {
            /// How the guest's flushes reach the Mac's storage.
            public enum Synchronization: Sendable, Equatable {
                /// `F_FULLFSYNC`: a flush returns once the data is on the drive's permanent
                /// storage, so that it survives a crash or power loss of the Mac.
                case full
                /// `fsync`: a flush returns once the drive has the data, which may still be in
                /// its volatile cache.
                case fsync
            }

            public var url: URL
            public var isReadOnly: Bool
            public var synchronization: Synchronization

            public init(
                url: URL, isReadOnly: Bool = false, synchronization: Synchronization = .full
            ) {
                self.url = url
                self.isReadOnly = isReadOnly
                self.synchronization = synchronization
            }
        }

        /// A virtio network device.
        public enum Network: Sendable, Equatable {
            /// Outbound connections through the Mac, with NAT; the guest configures itself with
            /// DHCP. `macAddress` is fixed per distribution, so that its address stays the same.
            case nat(macAddress: String)
        }

        /// A directory of the Mac shared with the guest through virtiofs, which the guest mounts
        /// by its tag (docs/decisions/0021-mac-share.md).
        public struct DirectoryShare: Sendable, Equatable {
            public var url: URL
            public var tag: String
            public var isReadOnly: Bool
            /// Only these folders directly in `url`, each under its name, or `nil` for the
            /// whole directory (`macShare = folders`, docs/decisions/0029-settings.md).
            public var folders: [String]?

            public init(url: URL, tag: String, isReadOnly: Bool = false, folders: [String]? = nil) {
                self.url = url
                self.tag = tag
                self.isReadOnly = isReadOnly
                self.folders = folders
            }
        }

        /// The CPU counts and memory sizes a virtual machine may have.
        public struct Limits: Sendable, Equatable {
            public var cpuCount: ClosedRange<Int>
            public var memorySize: ClosedRange<ByteSize>

            public init(cpuCount: ClosedRange<Int>, memorySize: ClosedRange<ByteSize>) {
                self.cpuCount = cpuCount
                self.memorySize = memorySize
            }
        }

        /// The kernel command line every VM starts with: the console is the virtio console.
        public static let baseCommandLine = "console=hvc0"
        public static let defaultMemorySize = ByteSize.gibibytes(2)

        /// `min(4, hostCPUCount)`, and at least 1.
        public static func defaultCPUCount(
            hostCPUCount: Int = ProcessInfo.processInfo.processorCount
        ) -> Int {
            max(1, min(4, hostCPUCount))
        }

        public var cpuCount: Int
        public var memorySize: ByteSize
        public var kernelURL: URL
        public var initramfsURL: URL
        public var commandLine: String
        public var disks: [Disk]
        public var network: Network?
        /// Directories of the Mac that the guest can mount, each as a virtiofs device. Only a
        /// distribution's machine has one; the provisioning machine never does.
        public var directoryShares: [DirectoryShare]
        /// Where the guest's console output is written. See `VirtualMachine`.
        public var consoleLogURL: URL
        /// The virtiofs tag of Rosetta's share (docs/decisions/0028-rosetta.md), or `nil` for no
        /// share. Only a distribution's machine has one.
        public var rosettaShareTag: String? = nil

        public init(
            kernelURL: URL,
            initramfsURL: URL,
            consoleLogURL: URL,
            cpuCount: Int = VMConfiguration.defaultCPUCount(),
            memorySize: ByteSize = VMConfiguration.defaultMemorySize,
            commandLine: String = VMConfiguration.baseCommandLine,
            disks: [Disk] = [],
            network: Network? = nil,
            directoryShares: [DirectoryShare] = []
        ) {
            self.kernelURL = kernelURL
            self.initramfsURL = initramfsURL
            self.consoleLogURL = consoleLogURL
            self.cpuCount = cpuCount
            self.memorySize = memorySize
            self.commandLine = commandLine
            self.disks = disks
            self.network = network
            self.directoryShares = directoryShares
        }

        /// The resources of a distribution's machine until phase 12 makes them configurable:
        /// every CPU of the Mac and half of its memory, as WSL gives its virtual machine.
        public static func distributionResources(
            hostCPUCount: Int = ProcessInfo.processInfo.processorCount,
            hostMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
        ) -> (cpuCount: Int, memorySize: ByteSize) {
            (max(1, hostCPUCount), ByteSize(bytes: hostMemory / 2).roundedDownToMebibytes)
        }

        /// `console=hvc0`, followed by `extra` if it contains anything but whitespace.
        public static func commandLine(appending extra: String?) -> String {
            let extra = extra?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
            return extra.isEmpty ? baseCommandLine : "\(baseCommandLine) \(extra)"
        }

        /// A copy whose CPU count and memory size lie within `limits`. Memory is also rounded
        /// down to whole mebibytes, which Virtualization.framework requires.
        public func clamped(to limits: Limits) -> VMConfiguration {
            var copy = self
            copy.cpuCount = cpuCount.clamped(to: limits.cpuCount)
            copy.memorySize = memorySize.clamped(to: limits.memorySize).roundedDownToMebibytes
            if copy.memorySize < limits.memorySize.lowerBound {
                copy.memorySize = limits.memorySize.lowerBound
            }
            return copy
        }
    }

    extension Comparable {
        fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
            min(max(self, range.lowerBound), range.upperBound)
        }
    }
#endif
