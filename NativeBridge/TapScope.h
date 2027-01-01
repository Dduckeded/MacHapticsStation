#ifndef TAPSCOPE_H
#define TAPSCOPE_H

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <sys/types.h>

NS_ASSUME_NONNULL_BEGIN

/// A tap target published by Mac Haptics Station (tap-process.json): the PID
/// of a Station-launched game whose audio — and only whose audio — should
/// drive the engine's process tap. The bridge polls the file and re-scopes
/// its tap; an absent, cleared, or stale file means the global mix.
typedef struct {
    pid_t pid;           ///< Game process; 0 when there is no usable target.
    char bundleID[256];  ///< Expected bundle ID ("" when unknown); guards PID reuse.
    uint64_t updatedMs;  ///< When Station wrote the file (diagnostics only).
} FDTapTarget;

/// Where the state file lives: $FD_TAP_STATE when Station exports it (it
/// spawns the engine with the engine support directory), otherwise the
/// default station engine support location.
NSString *FDTapStatePath(void);

/// Parses the state file. Returns false when it is absent, unreadable, or
/// does not describe a usable target (pid <= 0).
BOOL FDLoadTapTarget(NSString *path, FDTapTarget *outTarget);

/// True while the target PID names a live process.
BOOL FDTargetProcessAlive(pid_t pid);

/// Resolves the target PID to its HAL process object, verifying the bundle
/// ID when the target carries one.
typedef NS_ENUM(int, FDTapResolveResult) {
    FDTapResolveNotAClient = 0,      ///< PID is not currently a HAL client (audio not open yet).
    FDTapResolveResolved,             ///< *outProcessObject is valid.
    FDTapResolveIdentityMismatch,     ///< PID was recycled / bundle changed: drop the target.
};
FDTapResolveResult FDResolveTarget(const FDTapTarget *target, AudioObjectID *outProcessObject);

/// Tap description for a scope: `processObject` kAudioObjectUnknown taps the
/// global stereo mix (exactly what the bridge did before per-game scoping);
/// any other value mixes down just that process's output.
CATapDescription *FDMakeTapDescription(AudioObjectID processObject);

/// Hot-swaps the tap feeding an aggregate device: creates a tap from
/// `description`, repoints the aggregate's tap list at it, then destroys the
/// old tap. The aggregate device — and with it the UID the engine opened its
/// stream on — survives the swap, so a running capture keeps flowing across
/// the scope change (a brief gap at worst). Returns false and leaves the
/// old tap untouched on failure.
BOOL FDSwapAggregateTap(AudioObjectID aggregate, AudioObjectID *ioTap,
                        CATapDescription *description);

NS_ASSUME_NONNULL_END

#endif /* TAPSCOPE_H */
