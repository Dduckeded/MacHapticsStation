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
        let bridge = resources.appending(path: "xinput-bridge")
        let xinput = resources.appending(path: "xinput1_4.dll")
        guard [prune, audio, bridge, xinput].allSatisfy({ files.isReadableFile(atPath: $0.path) }) else {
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
            let archive = try await wine.fetch(in: work) { version, transfer in
                onProgress(0.05 + 0.39 * transfer.fraction, "正在下载 Wine \(version)：\(transfer.byteStatus)")
            }
            onProgress(0.45, "正在解压并精简 Wine")
            try wine.unpack(archive, in: work, to: config.wineRoot, pruneScript: prune, log: log)
            wineReplaced = true
        } else {
            onProgress(0.45, "已找到本站的 Wine")
        }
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
