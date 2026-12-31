import Foundation

struct EngineInstaller {
    let config: XHapticsInstallConfig
    let resources: URL

    init(config: XHapticsInstallConfig = .current,
         resources: URL = Bundle.main.resourceURL!.appending(path: "XHaptics")) {
        self.config = config
        self.resources = resources
    }

    func install(onProgress: (Double, String) -> Void) async throws {
        guard config.hasLocalPaths else { throw EngineError.message("引擎目录不能指向其他安装") }
        if config.isComplete {
            onProgress(1, "飞智 X-Haptics 引擎已安装")
            return
        }
        let files = FileManager.default
        try files.createDirectory(at: config.support, withIntermediateDirectories: true)
        let lock = try EngineFileLock(config.lockFile)
        defer { lock.unlock() }
        // A separate installer may have completed before we acquired the lock.
        if config.isComplete {
            onProgress(1, "飞智 X-Haptics 引擎已安装")
            return
        }
        let log = config.support.appending(path: "install.log")
        let work = config.support.appending(path: ".install-work")
        for path in [config.support, config.wineRoot, config.prefix, config.bridge, work] {
            guard !((try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false) else {
                throw EngineError.message("引擎目录不能使用符号链接：\(path.lastPathComponent)")
            }
        }
        let prune = resources.appending(path: "prune-wine.sh")
        let audio = resources.appending(path: "winecoreaudio.so")
        let winebusPatcher = resources.appending(path: "patch-winebus.sh")
        let bridge = resources.appending(path: "xinput-bridge")
        let xinput = resources.appending(path: "xinput1_4.dll")
        guard [prune, audio, winebusPatcher, bridge, xinput].allSatisfy({ files.isReadableFile(atPath: $0.path) }) else {
            throw EngineError.message("应用缺少引擎桥接文件，请重新安装 Mac Haptics Station")
        }
        try files.createDirectory(at: work, withIntermediateDirectories: true)

        onProgress(0.01, "正在检查 Rosetta 2")
        if try EngineTool.run("/usr/bin/arch", ["-x86_64", "/usr/bin/true"], log: log) != 0 {
            onProgress(0.03, "正在安装 Rosetta 2")
            try EngineTool.checked("/usr/sbin/softwareupdate", ["--install-rosetta", "--agree-to-license"],
                                   label: "安装 Rosetta 2", log: log)
            try EngineTool.checked("/usr/bin/arch", ["-x86_64", "/usr/bin/true"], label: "检查 Rosetta 2", log: log)
        }
        try Task.checkCancellation()

        let setupCheckpoint = work.appending(path: "setup-\(EngineFetcher.version).complete")
        let bootCheckpoint = work.appending(path: "prefix-\(EngineFetcher.version).updated")
        let prefixReady = files.fileExists(atPath: bootCheckpoint.path) && files.fileExists(atPath: config.engineExecutable.path)
        var wineReplaced = false
        if !WineFetcher.isUsable(config.wineRoot) || (!prefixReady && !WineFetcher.canRunSetup(config.wineRoot)) {
            let wine = WineFetcher()
            // Bundled-first: release builds carry the pre-pruned Wine tree
            // (Resources/payloads/wine-staging-<version>-pruned.tar.xz), so the
            // normal install path never touches the network. The GitHub
            // download below runs only when the app bundle has no payload
            // (dev builds).
            if let parts = WineFetcher.bundledPayloadParts {
                onProgress(0.05, "正在解包随附的 Wine \(WineFetcher.pinnedVersion)（无需下载）")
                try wine.unpackBundled(parts, in: work, to: config.wineRoot, log: log)
                onProgress(0.45, "随附的 Wine 已就绪")
            } else {
                let archive = try await wine.fetch(in: work) { version, transfer in
                    onProgress(0.05 + 0.39 * transfer.fraction, "正在下载 Wine \(version)：\(transfer.byteStatus)")
                }
                onProgress(0.45, "正在解压并精简 Wine")
                try wine.unpack(archive, in: work, to: config.wineRoot, pruneScript: prune, log: log)
            }
            wineReplaced = true
        } else {
            onProgress(0.45, "已找到本站的 Wine")
        }
        try Task.checkCancellation()

        // The vendor-HID patch (NativeBridge/winebus-patch) must be applied to
        // every Wine tree before the engine boots — including trees installed
        // before the patch existed. Without it Wine drops vendor usage pages
        // (>= 0xFF00) and the engine never sees the pad's force-feedback
        // interfaces. Idempotent; a version guard keeps future Wine bumps
        // installable (warned, not failed).
        onProgress(0.47, "正在应用手柄 HID 补丁")
        try applyWinebusPatch(onProgress: onProgress, log: log)
        try Task.checkCancellation()

        // Both boot and setup must use the new prefix and must not import shell settings
        // from a separately installed Wine. Suppress optional Mono/Gecko prompts.
        var env = config.wineEnvironment
        env["WINEDLLOVERRIDES"] = "mscoree,mshtml=;winemenubuilder.exe=d;winebrowser.exe=d"
        let wine = config.wineBinary.path
        func boot(_ flag: String, _ label: String) throws {
            try EngineTool.checked(wine, ["wineboot", flag], label: label, environment: env,
                                   cwd: config.support, log: log)
        }
        if !prefixReady {
            onProgress(0.52, "正在初始化本站的 Wine 环境")
            try boot("--init", "初始化 Wine")

            if !files.fileExists(atPath: setupCheckpoint.path) || !files.fileExists(atPath: config.engineExecutable.path) {
                let setup = try await EngineFetcher().fetch(in: work) { transfer in
                    onProgress(0.56 + 0.14 * transfer.fraction, "正在下载飞智官方引擎：\(transfer.byteStatus)")
                }
                onProgress(0.72, "正在准备运行飞智官方安装程序")
                try boot("-u", "更新 Wine 环境")
                // Same switch order and file-based success check as install.zsh.
                onProgress(0.76, "请按飞智安装窗口中的提示完成安装")
                if try EngineTool.run(wine, [setup.path, "/S"], environment: env, cwd: config.support, log: log) != 0 {
                    onProgress(0.80, "正在使用静默模式重试飞智官方安装")
                    _ = try EngineTool.run(wine, [setup.path, "/SILENT"], environment: env, cwd: config.support, log: log)
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(180))
                while !files.fileExists(atPath: config.engineExecutable.path), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .seconds(2))
                }
                guard files.fileExists(atPath: config.engineExecutable.path) else {
                    throw EngineError.message("飞智引擎没有安装成功，请查看 install.log")
                }
                try Data().write(to: setupCheckpoint, options: .atomic)
            }
            try Task.checkCancellation()

            onProgress(0.87, "正在更新 Wine 环境")
            try boot("-u", "更新 Wine 环境")
            try Data().write(to: bootCheckpoint, options: .atomic)
        } else if wineReplaced {
            onProgress(0.87, "正在更新 Wine 环境")
            try boot("-u", "更新 Wine 环境")
        }
        if WineFetcher.canRunSetup(config.wineRoot) {
            onProgress(0.90, "正在移除仅安装时需要的 32 位 Wine 组件")
            try EngineTool.checked("/bin/zsh", [prune.path, config.wineRoot.path], label: "精简 Wine", log: log)
        }
        onProgress(0.93, "正在安装音频和手柄桥接")
        let original = config.audioOriginal
        if !files.fileExists(atPath: original.path) {
            try copyAtomically(config.audioModule, to: original)
        }
        try copyAtomically(audio, to: config.audioModule)
        try copyAtomically(bridge, to: config.bridge)
        try copyAtomically(xinput, to: config.xinputDLL)

        onProgress(0.98, "正在验证本站的飞智引擎")
        guard config.hasRequiredFiles else { throw EngineError.message("引擎验证失败，请查看 install.log") }
        try Data("installed\n".utf8).write(to: config.installMarker, options: .atomic)
        try? files.removeItem(at: work)
        onProgress(1, "飞智 X-Haptics 引擎已安装")
    }

    /// Patch sites (file offset, expected bytes) written into the Wine
    /// Staging 11.20 winebus.so — see NativeBridge/winebus-patch/README.md.
    /// The patched module is verified by these bytes, NOT by whole-file
    /// sha256: the patcher re-signs ad hoc with `codesign -f -s -`, and that
    /// signature blob varies across macOS / Xcode CLT versions (observed in
    /// the wild: the same patch bytes hash to 35f546ef… on the dev machine
    /// and 9d68b50f… on a user machine). The patch bytes themselves are
    /// deterministic.
    private static let winebusPatchSites: [(offset: Int, hex: String)] = [
        (0xadb, "e920b8000090909090"),
        (0xc87, "e9b4b6000090909090"),
        (0xd1e, "e95db60000"),
        (0xc300, "440fb775d4664181fe00ff730c664183fe0174054530f6eb0341b601e9c847ffff"),
        (0xc340, "664181fe00ff730b4584e60f84064affff9090e93849ffff"),
        (0xc380, "664181fe00ff730b4584e60f84c649ffff9090e98b49ffff"),
    ]

    /// Decodes an even-length lowercase hex string to bytes; nil on bad input.
    private static func bytes(fromHex hex: String) -> [UInt8]? {
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// True iff every patch site in the module contains the expected bytes.
    private static func winebusPatchSitesMatch(_ module: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: module)
        defer { try? handle.close() }
        for site in winebusPatchSites {
            guard let expected = bytes(fromHex: site.hex) else { return false }
            try handle.seek(toOffset: UInt64(site.offset))
            guard let actual = try handle.read(upToCount: expected.count),
                  actual == Data(expected) else { return false }
        }
        return true
    }

    /// Applies the winebus vendor-HID patch to the installed Wine tree.
    /// `patch-winebus.sh` is idempotent and verifies its own output; exit code
    /// 2 means the stock module was not recognized (e.g. a future Wine bump),
    /// in which case the stock module is kept and the install continues with
    /// a warning instead of failing.
    private func applyWinebusPatch(onProgress: (Double, String) -> Void, log: URL) throws {
        let module = config.winebusModule
        guard FileManager.default.isReadableFile(atPath: module.path) else {
            throw EngineError.message("Wine 缺少 winebus.so，请查看 install.log")
        }
        let patcher = resources.appending(path: "patch-winebus.sh")
        let status = try EngineTool.run("/bin/zsh", [patcher.path, module.path], log: log)
        if status == 2 {
            onProgress(0.48, "警告：Wine 与手柄 HID 补丁不匹配，已跳过（详见 install.log）")
            return
        }
        guard status == 0 else {
            throw EngineError.message("应用手柄 HID 补丁失败（退出码 \(status)），请查看 install.log")
        }
        // Independent verification that the live module now carries the
        // patch: read the bytes at every patch site and compare. Whole-file
        // sha256 cannot be used — the ad-hoc code signature applied by the
        // patcher varies across macOS / Xcode CLT versions.
        onProgress(0.48, "正在验证手柄 HID 补丁")
        guard try Self.winebusPatchSitesMatch(module) else {
            throw EngineError.message("手柄 HID 补丁校验失败，请查看 install.log")
        }
    }

    private func copyAtomically(_ source: URL, to destination: URL) throws {
        let files = FileManager.default
        let temporary = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
        defer { try? files.removeItem(at: temporary) }
        // Use the ordinary file copy so executable bits and code signatures are retained.
        try files.copyItem(at: source, to: temporary)
        if Darwin.rename(temporary.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
