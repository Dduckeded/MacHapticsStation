import Foundation

// Smoke test for the live adaptive pipeline. No controller is required.
//   xcrun swiftc ... Tools/test-runtime.swift && /tmp/mhs-test-runtime
// Pass --rumble to fire a short Flydigi APEX 6 test pulse when the pad is present.

@main
struct TestRuntime {
    static func main() {
        let wantsRumble = CommandLine.arguments.contains("--rumble")

        if wantsRumble {
            if FlydigiRumbleOutput.isPadConnected() {
                let pad = FlydigiRumbleOutput()
                if pad.isConnected {
                    fputs("Flydigi APEX 6 connected — sending test rumble\n", stderr)
                    pad.playTestRumble()
                    pad.stop()
                } else {
                    fputs("Flydigi APEX 6 found but HID open failed: \(pad.lastError ?? "unknown")\n", stderr)
                }
            } else {
                fputs("No Flydigi APEX 6 connected; skipping --rumble\n", stderr)
            }
        }

        let runtime = AdaptiveRuntime()
        runtime.targetPID = nil
        runtime.profileURL = nil

        do {
            try runtime.start()
        } catch {
            fputs("Failed to start runtime: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        for second in 1...10 {
            Thread.sleep(forTimeInterval: 1.0)
            let obs = runtime.latestObservation
            let rms = runtime.consumeIntervalRMS()
            let line = String(
                format: "t=%ds rms=%.2f cat=%@ flux=%.2f centroid=%.0fHz",
                second,
                rms,
                obs.category.rawValue,
                obs.flux,
                obs.centroidHz
            )
            print(line)
            fflush(stdout)
        }

        runtime.stop()
        exit(0)
    }
}
