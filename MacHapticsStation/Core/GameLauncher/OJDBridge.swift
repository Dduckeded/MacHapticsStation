// The SDL launch environment is adapted from OpenJoystickDriver's SDLLaunchEnvironment.swift.
// Copyright (c) 2026 OpenJoystickDriver contributors. MIT; see Vendor/OJD/LICENSE-MIT.
import Foundation

/// Uses the signed OJD host's read-only CLI commands. The CLI talks to the service on its
/// Unix RPC socket; the service (not this app) owns virtual HID and the optional Xbox USB dext.
enum OJDBridge {
    static let sourceVersion = "0.9.3"
    private static let appURL = URL(fileURLWithPath: "/Applications/OpenJoystickDriver.app")
    private static let dextID = "com.openjoystickdriver.XboxUSBDevice"

    struct Installation: Sendable {
        let version: String?
        let executable: URL?
        let extensionVersion: String?
        let extensionBuild: String?
        let bundledExtensionBuild: String?

        var compatible: Bool {
            guard let version, executable != nil else { return false }
            // Only use the stable 0.9 CLI family covered by this port's command contract.
            let components = version.split(separator: ".", omittingEmptySubsequences: false)
            let baseline = OJDBridge.sourceVersion.split(separator: ".")
            return components.count == 3 && components.prefix(2).elementsEqual(baseline.prefix(2))
                && Int(components[2]) != nil
                && version.compare(OJDBridge.sourceVersion, options: .numeric) != .orderedAscending
        }

        var status: String {
            guard let version else { return "未找到 OpenJoystickDriver；可正常启动游戏" }
            let driver = extensionVersion.map { "Xbox USB 扩展 \($0)" } ?? "Xbox USB 扩展未启用或无法读取"
            if !compatible {
                return "OpenJoystickDriver \(version)（\(driver)）；此版本未接入虚拟手柄，仍可启动游戏"
            }
            if let extensionBuild, let bundledExtensionBuild, extensionBuild != bundledExtensionBuild {
                return "OpenJoystickDriver \(version)（\(driver)，与随附版本不同）；可使用用户空间虚拟手柄"
            }
            return "OpenJoystickDriver \(version)（\(driver)）"
        }
    }

    struct LaunchPreparation: Sendable {
        let installation: Installation
        var environment: [String: String]
        var status: String?
    }

    static func installation() -> Installation {
        // Read the plists directly instead of Bundle(url:): Foundation caches bundle metadata
        // by path, so an app replaced in place by OJDUpdater would keep reporting the old
        // version until the process restarts.
        let info = plist(at: appURL.appending(path: "Contents/Info.plist"))
        let version = info?["CFBundleShortVersionString"] as? String
        let executable = (info?["CFBundleExecutable"] as? String).map { name -> URL? in
            let url = appURL.appending(path: "Contents/MacOS/\(name)")
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        } ?? nil
        let dext = appURL.appending(path: "Contents/Library/SystemExtensions/\(dextID).dext")
        // Dexts ship as flat bundles (Info.plist at the root); accept the nested layout too.
        let embeddedBuild = (plist(at: dext.appending(path: "Info.plist"))
            ?? plist(at: dext.appending(path: "Contents/Info.plist")))?["CFBundleVersion"] as? String

        // Inspect the active registration, not just the version bundled in /Applications.
        let result = try? LauncherCommand.run("/usr/bin/systemextensionsctl", ["list"])
        let registered = result.flatMap { result -> (String, String?)? in
            guard result.status == 0 else { return nil }
            return String(decoding: result.output, as: UTF8.self).split(whereSeparator: \.isNewline)
                .compactMap { line -> (String, String?)? in
                    let fields = line.split(whereSeparator: \.isWhitespace)
                    guard fields.prefix(2).elementsEqual(["*", "*"]),
                          let index = fields.firstIndex(of: Substring(dextID)),
                          fields.indices.contains(index + 1),
                          line.contains("[activated enabled]") else { return nil }
                    let token = fields[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
                    let versions = token.split(separator: "/", maxSplits: 1).map(String.init)
                    guard let version = versions.first else { return nil }
                    return (version, versions.count > 1 ? versions[1] : nil)
                }.first
        }
        return Installation(version: version, executable: executable, extensionVersion: registered?.0,
                            extensionBuild: registered?.1, bundledExtensionBuild: embeddedBuild)
    }

    private static func plist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dictionary
    }

    /// OJD's `virtual launch` combines the attached personas' SDL mappings with the per-app
    /// launch environment. Use the same mapping data with NSWorkspace instead of spawning the
    /// game executable directly (bundles may need normal Launch Services activation).
    static func prepareLaunch(environment: [String: String], gameControllerBackend: Bool,
                              useOJD: Bool, on installation: Installation = OJDBridge.installation()) -> LaunchPreparation {
        var preparation = LaunchPreparation(installation: installation, environment: environment)
        guard useOJD, installation.compatible else { return preparation }
        do {
            let report: VirtualReport = try readCLI(["virtual", "show"], on: installation)
            let handles = report.profiles.compactMap { persona in
                report.controllers.first { $0.profile == persona && $0.sdl != nil }?.sdl
            }
            guard !handles.isEmpty else {
                preparation.status = "OJD 未报告可用的虚拟手柄"
                return preparation
            }
            preparation.environment = launchEnvironment(
                base: environment, mappingLines: handles.map(\.mapping),
                gameControllerBackend: gameControllerBackend
            )
            if !gameControllerBackend && handles.contains(where: { !$0.worksWithDefaultSDLHints }) {
                preparation.status = "此虚拟手柄可能需要 SDL 的 Apple GameController 后端"
            }
        } catch {
            preparation.status = "无法读取 OJD 虚拟手柄；游戏仍可启动"
        }
        return preparation
    }

    /// Foregrounding the game makes OJD route a previously activated application-scoped profile.
    /// The library's explicit `profile activate` operation persists to OJD's support directory.
    /// Read only: don't implicitly activate an inactive profile or change the global assignment.
    static func profileStatus(for appID: String?, on installation: Installation) -> String? {
        guard installation.compatible, let appID else { return nil }
        do {
            let list: ProfileList = try readCLI(["profile", "list"], on: installation)
            let matching = list.items.filter {
                $0.scope.hasPrefix("app:")
                    && $0.scope.dropFirst(4).split(separator: ",").contains(Substring(appID))
            }
            let active = matching.filter(\.active).map(\.name).sorted()
            if !active.isEmpty { return "OJD 按前台应用匹配：\(active.joined(separator: "、"))" }
            return matching.isEmpty ? nil : "此游戏的 OJD 配置尚未在 OJD 中启用"
        } catch {
            return "无法读取 OJD 配置状态"
        }
    }

    static func launchEnvironment(base: [String: String], mappingLines: [String],
                                  gameControllerBackend: Bool) -> [String: String] {
        var seen = Set<String>()
        let lines = mappingLines.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !lines.isEmpty else { return base }
        var environment = base
        if gameControllerBackend {
            environment["SDL_JOYSTICK_MFI"] = "1"
            environment["SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS"] = "1"
            environment["SDL_JOYSTICK_IOKIT"] = "0"
            environment["SDL_JOYSTICK_HIDAPI"] = "0"
        }
        let key = "SDL_GAMECONTROLLERCONFIG"
        let existing = (base[key] ?? ProcessInfo.processInfo.environment[key] ?? "")
            .trimmingCharacters(in: .newlines)
        environment[key] = (existing.isEmpty ? lines : [existing] + lines).joined(separator: "\n")
        return environment
    }

    private struct VirtualReport: Decodable {
        struct Controller: Decodable {
            struct SDL: Decodable {
                let mapping: String
                let worksWithDefaultSDLHints: Bool
            }
            let profile: String?
            let sdl: SDL?
        }
        let controllers: [Controller]
        let profiles: [String]
    }

    private struct ProfileList: Decodable {
        struct Profile: Decodable {
            let name: String
            let scope: String
            let active: Bool
        }
        let items: [Profile]
    }

    private struct CLIReply<T: Decodable>: Decodable {
        let apiVersion: String
        let payload: T

        init(from decoder: Decoder) throws {
            let envelope = try decoder.container(keyedBy: CodingKeys.self)
            apiVersion = try envelope.decode(String.self, forKey: .apiVersion)
            payload = try T(from: decoder)
        }

        private enum CodingKeys: String, CodingKey { case apiVersion }
    }

    private enum BridgeError: Error { case unavailable, unexpectedReply }

    private static func readCLI<T: Decodable>(_ args: [String], on installation: Installation) throws -> T {
        guard let executable = installation.executable else { throw BridgeError.unavailable }
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appending(path: "mhs-ojd-\(UUID().uuidString)")
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temporary) }

        // Upstream documents this invocation: the host selects CLI mode when argv[0] is `ojd`.
        // Use our own temporary link instead of installing one to PATH or starting the host UI.
        let cli = temporary.appending(path: "ojd")
        try manager.createSymbolicLink(at: cli, withDestinationURL: executable)
        let result = try LauncherCommand.run(cli.path, args + ["--json", "--no-input", "--timeout", "2"])
        guard result.status == 0 else { throw BridgeError.unavailable }
        let reply = try JSONDecoder().decode(CLIReply<T>.self, from: result.output)
        guard reply.apiVersion == LauncherOJDSettings.apiVersion else { throw BridgeError.unexpectedReply }
        return reply.payload
    }
}

/// Used only off the main actor. Read the pipe before waiting so large Spotlight/CLI
/// responses cannot fill the pipe and deadlock the child.
enum LauncherCommand {
    struct Result { let status: Int32; let output: Data }

    static func run(_ executable: String, _ arguments: [String]) throws -> Result {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let stop = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: stop)
        defer { stop.cancel() }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: data)
    }
}
