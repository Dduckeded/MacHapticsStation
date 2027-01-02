import Foundation

/// Read-only and persona-switch helpers around OJD for PS disguise.
///
/// Identity and input stay with OJD's `DualSenseCompatible` persona
/// (`ojd virtual set dual-sense-compatible`). This type does not publish a
/// second virtual HID device.
enum PSEmulationOJD {
    static let personaIdentifier = "dual-sense-compatible"
    static let personaRawValue = "DualSenseCompatible"

    struct Snapshot: Sendable {
        var installation: OJDBridge.Installation
        var report: OJDBridge.VirtualReport?
        var error: String?
    }

    /// Read-only: current virtual-gamepad configuration. Safe while a game runs.
    static func snapshot(on installation: OJDBridge.Installation = OJDBridge.installation()) -> Snapshot {
        guard installation.compatible else {
            return Snapshot(installation: installation, report: nil,
                            error: "OpenJoystickDriver 0.9.3 is not available")
        }
        do {
            let report = try OJDBridge.readVirtualReport(on: installation)
            return Snapshot(installation: installation, report: report, error: nil)
        } catch {
            return Snapshot(installation: installation, report: nil,
                            error: "Could not read OJD virtual gamepads")
        }
    }

    /// True when every listed controller is already serving DualSenseCompatible.
    static func isDualSensePersonaActive(_ report: OJDBridge.VirtualReport) -> Bool {
        let live = report.controllers.filter { $0.unavailable != true }
        guard !live.isEmpty else { return false }
        return live.allSatisfy { $0.profile == personaRawValue }
    }

    /// Applies `DualSenseCompatible` to every connected controller. Mutates OJD
    /// state — do not call while the user is in a game.
    static func applyDualSensePersona(recordedOverrides: [String: String] = [:],
                                      on installation: OJDBridge.Installation = OJDBridge.installation())
        -> OJDBridge.PersonaApplication {
        let snap = snapshot(on: installation)
        guard let report = snap.report else {
            var failed = OJDBridge.PersonaApplication()
            failed.failures.append(snap.error ?? "OJD virtual show failed")
            return failed
        }
        return OJDBridge.applyPersona(.dualSense, report: report,
                                      recordedOverrides: recordedOverrides,
                                      on: installation)
    }

    /// Restores automatic persona selection for overrides Station recorded.
    static func restoreAutomaticPersona(recordedOverrides: [String: String],
                                        on installation: OJDBridge.Installation = OJDBridge.installation())
        -> OJDBridge.PersonaApplication {
        let snap = snapshot(on: installation)
        guard let report = snap.report else {
            var failed = OJDBridge.PersonaApplication()
            failed.failures.append(snap.error ?? "OJD virtual show failed")
            return failed
        }
        return OJDBridge.applyPersona(.auto, report: report,
                                      recordedOverrides: recordedOverrides,
                                      on: installation)
    }
}
