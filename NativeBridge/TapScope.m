#import "TapScope.h"
#import <CoreAudio/AudioHardwareTapping.h>
#import <errno.h>
#import <signal.h>
#import <string.h>

NSString *FDTapStatePath(void) {
    const char *env = getenv("FD_TAP_STATE");
    if (env && env[0] == '/') return [NSString stringWithUTF8String:env];
    return [NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Application Support/MacHapticsStation/Engine/tap-process.json"];
}

BOOL FDLoadTapTarget(NSString *path, FDTapTarget *outTarget) {
    memset(outTarget, 0, sizeof *outTarget);
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return NO;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSNumber *pid = obj[@"pid"];
    if (![pid isKindOfClass:[NSNumber class]] || pid.intValue <= 0) return NO;
    outTarget->pid = (pid_t)pid.intValue;
    NSString *bundle = obj[@"bundleID"];
    if ([bundle isKindOfClass:[NSString class]] && bundle.length > 0) {
        strlcpy(outTarget->bundleID, bundle.UTF8String, sizeof outTarget->bundleID);
    }
    NSNumber *updated = obj[@"updatedMs"];
    if ([updated isKindOfClass:[NSNumber class]]) outTarget->updatedMs = updated.unsignedLongLongValue;
    return YES;
}

BOOL FDTargetProcessAlive(pid_t pid) {
    if (pid <= 0) return NO;
    // EPERM means the process exists but belongs to another user.
    return kill(pid, 0) == 0 || errno == EPERM;
}

FDTapResolveResult FDResolveTarget(const FDTapTarget *target, AudioObjectID *outProcessObject) {
    *outProcessObject = kAudioObjectUnknown;
    if (target->pid <= 0) return FDTapResolveNotAClient;
    AudioObjectPropertyAddress translate = {
        kAudioHardwarePropertyTranslatePIDToProcessObject,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    pid_t pid = target->pid;
    AudioObjectID process = kAudioObjectUnknown;
    UInt32 size = sizeof process;
    OSStatus err = AudioObjectGetPropertyData(kAudioObjectSystemObject, &translate,
                                              sizeof pid, &pid, &size, &process);
    if (err != noErr || process == kAudioObjectUnknown) return FDTapResolveNotAClient;
    if (target->bundleID[0]) {
        // Identity check: a recycled PID would resolve to a different bundle.
        AudioObjectPropertyAddress bundleAddress = {
            kAudioProcessPropertyBundleID,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        CFStringRef bundle = NULL;
        size = sizeof bundle;
        err = AudioObjectGetPropertyData(process, &bundleAddress, 0, NULL, &size, &bundle);
        NSString *actual = nil;
        if (err == noErr && bundle) {
            actual = [NSString stringWithString:(__bridge NSString *)bundle];
            CFRelease(bundle);
        }
        if (![actual isEqualToString:@(target->bundleID)]) return FDTapResolveIdentityMismatch;
    }
    *outProcessObject = process;
    return FDTapResolveResolved;
}

CATapDescription *FDMakeTapDescription(AudioObjectID processObject) {
    CATapDescription *desc = processObject == kAudioObjectUnknown
        ? [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]]
        : [[CATapDescription alloc] initStereoMixdownOfProcesses:@[@(processObject)]];
    desc.name = @"Flydigi Loopback";
    desc.UUID = [NSUUID UUID];
    desc.privateTap = YES;
    desc.muteBehavior = CATapUnmuted;
    return desc;
}

BOOL FDSwapAggregateTap(AudioObjectID aggregate, AudioObjectID *ioTap,
                        CATapDescription *description) {
    if (!aggregate || !ioTap || !description) return NO;
    AudioObjectID newTap = kAudioObjectUnknown;
    OSStatus err = AudioHardwareCreateProcessTap(description, &newTap);
    if (err != noErr || newTap == kAudioObjectUnknown) return NO;
    // Repoint the aggregate at the new tap. The property is a CFArray of the
    // member taps' UUID strings.
    AudioObjectPropertyAddress list = {
        kAudioAggregateDevicePropertyTapList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    NSArray *uuids = @[description.UUID.UUIDString];
    CFArrayRef cfList = (__bridge CFArrayRef)uuids;
    err = AudioObjectSetPropertyData(aggregate, &list, 0, NULL, sizeof cfList, &cfList);
    if (err != noErr) {
        fprintf(stderr, "[FD] aggregate tap list set failed: %d\n", err);
        AudioHardwareDestroyProcessTap(newTap);
        return NO;
    }
    // Best effort: keep drift compensation on the new sub-tap, matching the
    // composition the aggregate was created with.
    AudioObjectPropertyAddress subList = {
        kAudioAggregateDevicePropertySubTapList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectID subTaps[4] = {0};
    UInt32 subSize = sizeof subTaps;
    if (AudioObjectGetPropertyData(aggregate, &subList, 0, NULL, &subSize, subTaps) == noErr) {
        for (UInt32 i = 0; i < subSize / sizeof(AudioObjectID) && i < 4; i++) {
            AudioObjectPropertyAddress drift = {
                kAudioSubTapPropertyDriftCompensation,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            UInt32 on = 1;
            AudioObjectSetPropertyData(subTaps[i], &drift, 0, NULL, sizeof on, &on);
        }
    }
    if (*ioTap && *ioTap != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(*ioTap);
    *ioTap = newTap;
    return YES;
}
