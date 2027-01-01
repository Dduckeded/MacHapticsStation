// The SDL launch environment is adapted from OpenJoystickDriver's SDLLaunchEnvironment.swift.
// Copyright (c) 2026 OpenJoystickDriver contributors. MIT; see Vendor/OJD/LICENSE-MIT.
import Foundation

/// Talks to the signed OJD host's CLI. The CLI talks to the service on its Unix RPC socket; the
/// service (not this app) owns virtual HID and the optional Xbox USB dext. Reads use the
/// read-only commands; the per-game persona choice is applied with `virtual set`/`virtual
/// reset`, which OJD persists per controller model in its own support directory.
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
        /// Persona changes applied (or attempted) on the connected controllers before the game
        /// opens; nil when OJD interaction is disabled or the installation is incompatible.
        var personaApplication: PersonaApplication?
        /// The SDL Apple GameController backend hint the live personas call for, mirrored into
        /// OJD's per-app launch setting so `ojd virtual launch` behaves like a Station launch.
        var sdlGameControllerBackend: Bool?
        /// Status note about the serving persona — for `.auto`, OJD's current detection result
        /// (e.g. "自动 → Steam/SDL（Xbox Wireless Controller）").
        var personaNote: String?
    }

    /// Opens the installed host in the background (`ojd service start`) and waits until its
    /// RPC service accepts requests. Idempotent when the service is already running. Returns
    /// false when the host is missing or the service does not come up — the launcher then
    /// opens games without virtual-pad injection.
    static func ensureServiceRunning(on installation: Installation = OJDBridge.installation()) -> Bool {
        guard installation.executable != nil else { return false }
        do {
            // `service start` waits up to the CLI timeout (default 5 s) for the RPC socket.
            let result = try invokeCLI(["service", "start"], timeout: 8, commandTimeout: 15, on: installation)
            return result.status == 0
        } catch {
            return false
        }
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
    ///
    /// The game's backend choice is applied first: a persona backend is set on every connected
    /// controller (`ojd virtual set`, persisted by OJD per controller model), while `.auto`
    /// forces nothing and only clears overrides Station itself applied earlier. The SDL
    /// GameController backend hints then follow the persona that actually serves the controller,
    /// not the menu choice. With `useOJD` off nothing is changed on OJD itself.
    static func prepareLaunch(environment: [String: String], backend: GameInputBackend,
                              recordedOverrides: [String: String] = [:],
                              useOJD: Bool, on installation: Installation = OJDBridge.installation()) -> LaunchPreparation {
        var preparation = LaunchPreparation(installation: installation, environment: environment)
        guard useOJD, installation.compatible else { return preparation }
        do {
            let initial: VirtualReport = try readCLI(["virtual", "show"], on: installation)
            let application = applyPersona(backend, report: initial,
                                           recordedOverrides: recordedOverrides, on: installation)
            preparation.personaApplication = application
            // A persona change replaces the virtual device, so read the live state again.
            let report: VirtualReport = application.changed
                ? try readCLI(["virtual", "show"], on: installation) : initial
            preparation.personaNote = personaNote(for: backend, report: report, application: application)
            let handles = report.profiles.compactMap { persona in
                report.controllers.first { $0.profile == persona && $0.sdl != nil }?.sdl
            }
            guard !handles.isEmpty else {
                preparation.status = "OJD 未报告可用的虚拟手柄"
                return preparation
            }
            let gameControllerBackend = report.controllers.contains {
                $0.profile == Self.gameControllerCompatiblePersona
            }
            preparation.sdlGameControllerBackend = gameControllerBackend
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

    // MARK: - Virtual gamepad personas

    /// The persona OJD publishes for Apple Game Controller games (`virtual show`'s `profile`
    /// raw value). It is the one persona SDL games cannot read with their default hints.
    static let gameControllerCompatiblePersona = "GameControllerCompatible"

    /// OJD 0.9.3's persona identifiers, as `ojd virtual set` accepts them (lowercase
    /// kebab-case). `.auto` forces no persona; `.off` never reaches OJD at all.
    static func personaIdentifier(for backend: GameInputBackend) -> String? {
        switch backend {
        case .steamSdl: return "sdl-compatible"
        case .genericHid: return "generic"
        case .appleGameController: return "game-controller-compatible"
        case .legacyUnity: return "in-control-compatible"
        case .dualSense: return "dual-sense-compatible"
        case .auto, .off: return nil
        }
    }

    /// Short Simplified-Chinese label for a persona raw value as `virtual show` reports it
    /// (`SDLCompatible`, …), naming the device identity the persona publishes.
    static func personaLabel(forRawValue rawValue: String) -> String {
        switch rawValue {
        case "SDLCompatible": return "Steam/SDL（Xbox Wireless Controller）"
        case "Generic": return "通用 HID 游戏手柄"
        case "GameControllerCompatible": return "GameController（Xbox Wireless Controller）"
        case "InControlCompatible": return "旧 Unity（DualShock 4）"
        case "DualSenseCompatible": return "DualSense"
        default: return rawValue
        }
    }

    /// The persona's raw value as `virtual show` reports it in `profile`/`override`
    /// (`SDLCompatible`, …), for the identifier `virtual set` accepts (`sdl-compatible`, …).
    /// The recorded-override bookkeeping stores this form so it compares equal to live state.
    static func personaRawValue(forIdentifier identifier: String) -> String {
        switch identifier {
        case "sdl-compatible": return "SDLCompatible"
        case "generic": return "Generic"
        case "game-controller-compatible": return "GameControllerCompatible"
        case "in-control-compatible": return "InControlCompatible"
        case "dual-sense-compatible": return "DualSenseCompatible"
        default: return identifier
        }
    }

    /// One persona override change to make through OJD's CLI.
    struct PersonaOperation: Sendable {
        enum Kind: Sendable { case set, reset }
        let kind: Kind
        /// Session token (`E-…`) passed to `ojd virtual set/reset` as the CONTROLLER argument.
        let controllerID: String
        let controllerName: String
        /// `vvvv-pppp` model key the override applies to (OJD's persona file naming).
        let modelKey: String
        /// OJD persona identifier to set; nil for a reset back to automatic selection.
        let persona: String?
    }

    /// A connected controller whose override Station did not apply — the user's own OJD choice.
    struct UserPersonaOverride: Sendable {
        let controllerName: String
        let modelKey: String
        let persona: String
    }

    /// The persona changes one launch needs, decided from a `virtual show` report. Pure, so the
    /// decision can be exercised without a connected controller or a running service.
    struct PersonaPlan: Sendable {
        var operations: [PersonaOperation] = []
        var userOverrides: [UserPersonaOverride] = []
        /// Recorded overrides that no longer match live state and should be forgotten.
        var staleModelKeys: [String] = []
    }

    /// Decides the persona override changes for one launch. A persona backend is set on every
    /// connected controller. `.auto` clears only overrides Station itself applied earlier
    /// (those in `recordedOverrides` that still match live state); a persona the user chose in
    /// OJD's own interface stays untouched. `.off` is handled before this point.
    static func planPersona(_ backend: GameInputBackend, report: VirtualReport,
                            recordedOverrides: [String: String]) -> PersonaPlan {
        var plan = PersonaPlan()
        guard let persona = personaIdentifier(for: backend) else {
            for controller in report.controllers {
                guard let modelKey = controller.modelKey else { continue }
                let recorded = recordedOverrides[modelKey]
                if let override = controller.personaOverride {
                    if recorded == override, let id = controller.id {
                        plan.operations.append(PersonaOperation(
                            kind: .reset, controllerID: id,
                            controllerName: controller.name ?? id, modelKey: modelKey, persona: nil))
                    } else {
                        // Not ours (or no ID to reset it with): the user's own OJD choice.
                        plan.userOverrides.append(UserPersonaOverride(
                            controllerName: controller.name ?? modelKey,
                            modelKey: modelKey, persona: override))
                        if recorded != nil { plan.staleModelKeys.append(modelKey) }
                    }
                } else if recorded != nil {
                    plan.staleModelKeys.append(modelKey)
                }
            }
            return plan
        }
        for controller in report.controllers {
            guard let id = controller.id, let modelKey = controller.modelKey else { continue }
            plan.operations.append(PersonaOperation(
                kind: .set, controllerID: id,
                controllerName: controller.name ?? id, modelKey: modelKey, persona: persona))
        }
        return plan
    }

    /// The outcome of applying a launch's persona plan through OJD's CLI.
    struct PersonaApplication: Sendable {
        struct Change: Sendable {
            let controllerName: String
            let modelKey: String
            /// Persona identifier asked for; nil for a reset to automatic selection.
            let persona: String?
            /// Persona serving the controller after the change; nil when none does.
            let live: String?
            /// "automatic", "override" or "automaticAfterRejecting", as OJD reports it.
            let source: String?
        }
        var changes: [Change] = []
        var userOverrides: [UserPersonaOverride] = []
        var staleModelKeys: [String] = []
        var failures: [String] = []

        var changed: Bool { !changes.isEmpty }
        /// Per-model overrides Station applied, for recording in Launcher.plist — in OJD's raw
        /// form (`DualSenseCompatible`), so it compares equal to `virtual show`'s `override`.
        var appliedOverrides: [String: String] {
            changes.reduce(into: [:]) { result, change in
                if let persona = change.persona {
                    result[change.modelKey] = OJDBridge.personaRawValue(forIdentifier: persona)
                }
            }
        }
        /// Model keys whose Station-applied override is gone (reset to automatic).
        var resetModelKeys: [String] {
            changes.filter { $0.persona == nil }.map(\.modelKey)
        }
    }

    /// Applies the launch's persona choice to every connected controller through OJD's CLI.
    /// `virtual set`/`virtual reset` persist the choice per controller model in OJD's own
    /// support directory, which is why `.auto` launches reset what Station set earlier.
    static func applyPersona(_ backend: GameInputBackend, report: VirtualReport,
                              recordedOverrides: [String: String],
                              on installation: Installation) -> PersonaApplication {
        let plan = planPersona(backend, report: report, recordedOverrides: recordedOverrides)
        var application = PersonaApplication()
        application.userOverrides = plan.userOverrides
        application.staleModelKeys = plan.staleModelKeys
        for operation in plan.operations {
            let arguments: [String]
            switch operation.kind {
            case .set: arguments = ["virtual", "set", operation.persona ?? "", operation.controllerID]
            case .reset: arguments = ["virtual", "reset", operation.controllerID, "--force"]
            }
            do {
                // `--force` skips reset's confirmation; `--no-input` alone would fail it.
                let reply: VirtualChangeReport = try readCLI(arguments, timeout: 5, on: installation)
                application.changes.append(PersonaApplication.Change(
                    controllerName: operation.controllerName, modelKey: operation.modelKey,
                    persona: operation.persona, live: reply.live, source: reply.source))
            } catch {
                application.failures.append("无法为\(operation.controllerName)设置虚拟手柄")
            }
        }
        return application
    }

    /// Builds the status note about the persona serving the connected controllers: for `.auto`,
    /// OJD's current detection result; for a chosen persona, only the surprises (a persona the
    /// controller cannot serve, so automatic selection ran instead).
    private static func personaNote(for backend: GameInputBackend, report: VirtualReport,
                                    application: PersonaApplication) -> String? {
        if !application.failures.isEmpty { return application.failures.joined(separator: "；") }
        let notes = report.controllers.compactMap { controller -> String? in
            let name = controller.name ?? "手柄"
            guard let profile = controller.profile, controller.unavailable != true else { return nil }
            if backend != .auto {
                guard controller.source == "automaticAfterRejecting" else { return nil }
                return "\(name) 不支持所选虚拟手柄，已自动改用 \(personaLabel(forRawValue: profile))"
            }
            switch controller.source {
            case "override":
                return "\(personaLabel(forRawValue: profile))（OJD 中手动设置）"
            case "automaticAfterRejecting":
                return "自动 → \(personaLabel(forRawValue: profile))（手柄不支持原设置）"
            default:
                return "自动 → \(personaLabel(forRawValue: profile))"
            }
        }
        return notes.isEmpty ? nil : notes.joined(separator: "；")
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

    /// `ojd virtual show --json`'s payload. Internal (not private) so the /tmp CLI harness and
    /// tests can synthesize reports for `planPersona` without a connected controller.
    struct VirtualReport: Decodable, Sendable {
        struct Controller: Decodable, Sendable {
            struct SDL: Decodable, Sendable {
                let mapping: String
                let worksWithDefaultSDLHints: Bool
            }
            /// Session token (`E-…`); a valid CONTROLLER argument for `virtual set`/`reset`.
            let id: String?
            let name: String?
            let vendorID: Int?
            let productID: Int?
            /// The persona serving the controller — with no override, OJD's automatic
            /// detection result.
            let profile: String?
            /// "automatic", "override" or "automaticAfterRejecting".
            let source: String?
            /// The stored override persona, when one is in effect.
            let personaOverride: String?
            let overrideScope: String?
            let unavailable: Bool?
            let sdl: SDL?

            private enum CodingKeys: String, CodingKey {
                case id, name, vendorID, productID, profile, source
                case personaOverride = "override"
                case overrideScope, unavailable, sdl
            }

            /// `vvvv-pppp` model key matching OJD's persona file naming.
            var modelKey: String? {
                guard let vendorID, let productID else { return nil }
                return String(format: "%04x-%04x", vendorID, productID)
            }
        }
        let controllers: [Controller]
        let profiles: [String]
    }

    /// `ojd virtual set`/`reset --json`'s payload.
    private struct VirtualChangeReport: Decodable {
        let controller: String?
        let requested: String?
        let live: String?
        let source: String?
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

    private static func readCLI<T: Decodable>(_ args: [String], timeout: Int = 2,
                                              on installation: Installation) throws -> T {
        let result = try invokeCLI(args, timeout: timeout, on: installation)
        guard result.status == 0 else { throw BridgeError.unavailable }
        let reply = try JSONDecoder().decode(CLIReply<T>.self, from: result.output)
        guard reply.apiVersion == LauncherOJDSettings.apiVersion else { throw BridgeError.unexpectedReply }
        return reply.payload
    }

    /// Runs the signed host as `ojd` through a temporary symlink. Does not install a CLI
    /// onto PATH. `commandTimeout` is the process wait; `timeout` is the CLI `--timeout`.
    private static func invokeCLI(_ args: [String], timeout: Int, commandTimeout: TimeInterval = 8,
                                  on installation: Installation) throws -> LauncherCommand.Result {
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
        // `virtual set`/`reset` wait for the service to swap the virtual device; give them the
        // 5 s the CLI itself uses as its default for those commands.
        return try LauncherCommand.run(cli.path, args + ["--json", "--no-input", "--timeout", String(timeout)],
                                       timeout: commandTimeout)
    }
}

/// Used only off the main actor. Read the pipe before waiting so large Spotlight/CLI
/// responses cannot fill the pipe and deadlock the child.
enum LauncherCommand {
    struct Result { let status: Int32; let output: Data }

    static func run(_ executable: String, _ arguments: [String],
                    timeout: TimeInterval = 8) throws -> Result {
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
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: stop)
        defer { stop.cancel() }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: data)
    }
}
