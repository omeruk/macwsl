#if os(macOS)
    import Foundation
    import MawCore
    import Virtualization

    extension VMConfiguration.Limits {
        /// The limits Virtualization.framework reports for this Mac.
        public static var host: VMConfiguration.Limits {
            VMConfiguration.Limits(
                cpuCount: VZVirtualMachineConfiguration
                    .minimumAllowedCPUCount...VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                memorySize: ByteSize(
                    bytes: VZVirtualMachineConfiguration.minimumAllowedMemorySize)...ByteSize(
                        bytes: VZVirtualMachineConfiguration.maximumAllowedMemorySize)
            )
        }
    }

    extension VMConfiguration {
        /// Builds the Virtualization.framework configuration: direct Linux boot, a virtio console
        /// (hvc0) on `consoleAttachment`, a virtio entropy device, a traditional memory balloon, a
        /// virtio socket device, one virtio block device per disk, a virtio network device with
        /// NAT if `network` is set, and one virtio file system device per directory share.
        ///
        /// CPU count and memory size are clamped to `Limits.host`. With `validate`, the
        /// configuration is checked with `validate()`, and its errors are mapped to
        /// `MawError`. Tests pass `false` to inspect a configuration in an unsigned process.
        func makeVirtualizationConfiguration(
            consoleAttachment: VZSerialPortAttachment,
            validate: Bool = true
        ) throws(MawError) -> VZVirtualMachineConfiguration {
            for url in [kernelURL, initramfsURL]
            where !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                throw .kernelNotFound(path: url.path(percentEncoded: false))
            }
            let settings = clamped(to: .host)

            let bootLoader = VZLinuxBootLoader(kernelURL: kernelURL)
            bootLoader.initialRamdiskURL = initramfsURL
            bootLoader.commandLine = commandLine

            let console = VZVirtioConsoleDeviceSerialPortConfiguration()
            console.attachment = consoleAttachment

            let configuration = VZVirtualMachineConfiguration()
            configuration.bootLoader = bootLoader
            configuration.cpuCount = settings.cpuCount
            configuration.memorySize = settings.memorySize.bytes
            configuration.serialPorts = [console]
            configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
            configuration.memoryBalloonDevices = [
                VZVirtioTraditionalMemoryBalloonDeviceConfiguration()
            ]
            configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
            configuration.storageDevices = try disks.map { disk throws(MawError) in
                try Self.blockDevice(for: disk)
            }
            if let network {
                configuration.networkDevices = [try Self.networkDevice(for: network)]
            }
            configuration.directorySharingDevices = try directoryShares.map {
                share throws(MawError) in try Self.fileSystemDevice(for: share)
            }
            if let rosettaShareTag {
                configuration.directorySharingDevices.append(
                    try Self.rosettaDevice(tag: rosettaShareTag))
            }

            if validate {
                do {
                    try configuration.validate()
                } catch {
                    throw VirtualizationErrors.map(error, during: .configure)
                }
            }
            return configuration
        }

        /// Caching is left to Virtualization.framework (`.automatic`); synchronization follows
        /// `Disk.synchronization`. docs/decisions/0013-systemd-and-the-agent.md records why.
        private static func blockDevice(
            for disk: Disk
        ) throws(MawError) -> VZVirtioBlockDeviceConfiguration {
            let path = disk.url.path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: path) else {
                throw .diskImageNotFound(path: path)
            }
            do {
                let attachment = try VZDiskImageStorageDeviceAttachment(
                    url: disk.url, readOnly: disk.isReadOnly, cachingMode: .automatic,
                    synchronizationMode: disk.synchronization == .full ? .full : .fsync)
                return VZVirtioBlockDeviceConfiguration(attachment: attachment)
            } catch {
                throw VirtualizationErrors.map(error, during: .configure)
            }
        }

        /// A virtiofs device that shares one directory, whole, under its tag.
        private static func fileSystemDevice(
            for share: DirectoryShare
        ) throws(MawError) -> VZVirtioFileSystemDeviceConfiguration {
            do {
                try VZVirtioFileSystemDeviceConfiguration.validateTag(share.tag)
            } catch {
                throw .invalidVMConfiguration(reason: "'\(share.tag)' is not a virtiofs tag")
            }
            let device = VZVirtioFileSystemDeviceConfiguration(tag: share.tag)
            guard let folders = share.folders else {
                device.share = VZSingleDirectoryShare(
                    directory: VZSharedDirectory(url: share.url, readOnly: share.isReadOnly))
                return device
            }
            var directories: [String: VZSharedDirectory] = [:]
            for name in folders {
                // Checked here, just before the share is built: an invalid name would end the
                // process with an exception, and a link would share its target.
                let folder = share.url.appending(path: name, directoryHint: .notDirectory)
                if let problem = folderProblem(name, at: folder) {
                    throw .invalidVMConfiguration(reason: problem)
                }
                if let error = folderAccessError(at: folder) { throw error }
                directories[name] = VZSharedDirectory(url: folder, readOnly: share.isReadOnly)
            }
            device.share = VZMultipleDirectoryShare(directories: directories)
            return device
        }

        /// Whether `name` is a valid folder name for `VZMultipleDirectoryShare`.
        public static func isValidFolderName(_ name: String) -> Bool {
            (try? VZMultipleDirectoryShare.validateName(name)) != nil
        }

        /// Whether `mawd` may read the folder at `url`, which it opens and never lists: macOS's
        /// privacy protection decides for the process, so a folder denied here is denied to the
        /// share as well, which the framework would report only as an invalid configuration.
        /// Opening a protected folder that macOS has not decided on makes it ask, as the
        /// share's start would.
        public static func folderAccessError(at url: URL) -> MawError? {
            var path = url.path(percentEncoded: false)
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor < 0 else {
                close(descriptor)
                return nil
            }
            return folderAccessError(errno: errno, path: path)
        }

        /// The error for an `open` of the folder at `path` that failed with `errno`: `EPERM` is
        /// macOS's privacy protection, `EACCES` the folder's permissions; `nil` for any other,
        /// which the framework then reports.
        public static func folderAccessError(errno: Int32, path: String) -> MawError? {
            switch errno {
            case EPERM: .macShareFolderNotReadable(path: path, deniedByMacOS: true)
            case EACCES: .macShareFolderNotReadable(path: path, deniedByMacOS: false)
            default: nil
            }
        }

        /// Why the folder `name`, at `url`, cannot be shared, or `nil`. A symbolic link is
        /// refused without being followed: the path loses any trailing slash, with which
        /// `lstat` would follow it.
        public static func folderProblem(_ name: String, at url: URL) -> String? {
            guard !name.contains("/"), isValidFolderName(name) else {
                return "\(name) is not a folder name that can be shared"
            }
            var path = url.path(percentEncoded: false)
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            var status = stat()
            guard lstat(path, &status) == 0 else { return "\(path) does not exist" }
            switch status.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFLNK: return "\(path) is a symbolic link; maw shares only folders"
            default: return "\(path) is not a folder"
            }
            // On a volume that ignores case, the name must be the folder's own, as every later
            // comparison with a resolved path uses it.
            guard let resolved = realpath(path, nil) else { return "\(path) cannot be resolved" }
            defer { free(resolved) }
            let actual = URL(filePath: String(cString: resolved)).lastPathComponent
            guard actual == name else {
                return "\(path) is written \(name), but the folder is named \(actual)"
            }
            return nil
        }

        /// A virtiofs device with Rosetta's share, without caching options
        /// (docs/decisions/0028-rosetta.md, decision 8).
        private static func rosettaDevice(
            tag: String
        ) throws(MawError) -> VZVirtioFileSystemDeviceConfiguration {
            do {
                try VZVirtioFileSystemDeviceConfiguration.validateTag(tag)
            } catch {
                throw .invalidVMConfiguration(reason: "'\(tag)' is not a virtiofs tag")
            }
            let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
            do {
                device.share = try VZLinuxRosettaDirectoryShare()
            } catch {
                throw .invalidVMConfiguration(
                    reason: "Rosetta's share cannot be created: \(error.localizedDescription)")
            }
            return device
        }

        private static func networkDevice(
            for network: Network
        ) throws(MawError) -> VZVirtioNetworkDeviceConfiguration {
            switch network {
            case .nat(let text):
                guard let address = VZMACAddress(string: text) else {
                    throw .invalidVMConfiguration(reason: "'\(text)' is not a MAC address")
                }
                let device = VZVirtioNetworkDeviceConfiguration()
                device.attachment = VZNATNetworkDeviceAttachment()
                device.macAddress = address
                return device
            }
        }
    }
#endif
