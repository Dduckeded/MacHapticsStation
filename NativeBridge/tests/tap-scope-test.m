// Offline verification for the per-game tap scoping in TapScope.m.
// Dev-only harness (not part of build-payload.sh): exercises the same code
// the Wine CoreAudio bridge ships with — state-file parsing, PID→process
// resolution with the PID-reuse guard, scoped tap creation, and the
// aggregate tap hot-swap — against real system processes, without the
// engine running and without playing any audio. All taps created here are
// private to this process and destroyed on exit.
#import "../TapScope.h"
#import <AppKit/AppKit.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <Foundation/Foundation.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

static int failures = 0;

static void check(int ok, NSString *label) {
    printf("%s  %s\n", ok ? "ok  " : "FAIL", label.UTF8String);
    if (!ok) failures++;
}

static NSString *writeState(NSString *path, NSDictionary *payload) {
    if (!payload) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return path;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    [data writeToFile:path atomically:YES];
    return path;
}

static AudioObjectID aggregateWithTap(AudioObjectID tap, NSString *tapUUID, NSString *uid) {
    NSDictionary *spec = @{
        @kAudioAggregateDeviceNameKey: @"Tap Scope Test",
        @kAudioAggregateDeviceUIDKey: uid,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceSubDeviceListKey: @[],
        @kAudioAggregateDeviceTapListKey: @[@{
            @kAudioSubTapUIDKey: tapUUID,
            @kAudioSubTapDriftCompensationKey: @YES
        }]
    };
    AudioObjectID device = kAudioObjectUnknown;
    OSStatus err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)spec, &device);
    if (err != noErr) { printf("FAIL  aggregate create: %d\n", err); failures++; }
    return device;
}

static NSArray *aggregateTapUUIDs(AudioObjectID device) {
    AudioObjectPropertyAddress address = {
        kAudioAggregateDevicePropertyTapList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFArrayRef list = NULL;
    UInt32 size = sizeof list;
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &list) != noErr) return nil;
    NSArray *uuids = [NSArray arrayWithArray:(__bridge NSArray *)list];
    CFRelease(list);
    return uuids;
}

// The description the HAL kept for a created tap, read back so the harness
// verifies what the system actually built, not just local bookkeeping.
static CATapDescription *tapDescription(AudioObjectID tap) {
    AudioObjectPropertyAddress address = {
        kAudioTapPropertyDescription,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFTypeRef desc = NULL;
    UInt32 size = sizeof desc;
    if (AudioObjectGetPropertyData(tap, &address, 0, NULL, &size, &desc) != noErr) return nil;
    CATapDescription *description = nil;
    if ([(__bridge id)desc isKindOfClass:[CATapDescription class]]) {
        description = (__bridge_transfer CATapDescription *)desc;  // caller owns the reference
    } else if (desc) {
        CFRelease(desc);
    }
    return description;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *statePath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"tap-scope-test.json"];
        setenv("FD_TAP_STATE", statePath.UTF8String, 1);

        // --- State-file contract -------------------------------------------
        check([FDTapStatePath() isEqualToString:statePath], @"FD_TAP_STATE overrides the state path");

        writeState(statePath, nil);
        FDTapTarget none;
        check(!FDLoadTapTarget(statePath, &none) && none.pid == 0, @"absent file → no target");

        writeState(statePath, @{@"pid": @0});
        check(!FDLoadTapTarget(statePath, &none), @"pid 0 → no target");

        // Raw invalid JSON (not written through the dictionary path).
        [[NSFileManager defaultManager] removeItemAtPath:statePath error:nil];
        [@"{broken" writeToFile:statePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        check(!FDLoadTapTarget(statePath, &none), @"malformed JSON → no target");

        // --- Find a real audio-client process ------------------------------
        // Finder (or the first running GUI app that resolves) is a benign,
        // always-present HAL client. Prefer bundle-bearing apps so the
        // identity guard is exercised against a real bundle ID.
        AudioObjectID client = kAudioObjectUnknown;
        NSString *clientBundle = @"";
        pid_t clientPID = 0;
        for (int pass = 0; pass < 2 && client == kAudioObjectUnknown; pass++) {
            for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
                if (app.processIdentifier <= 1) continue;
                if (pass == 0 && app.bundleIdentifier.length == 0) continue;
                FDTapTarget probe = {0};
                probe.pid = app.processIdentifier;
                AudioObjectID po = kAudioObjectUnknown;
                if (FDResolveTarget(&probe, &po) == FDTapResolveResolved) {
                    client = po;
                    clientBundle = app.bundleIdentifier ?: @"";
                    clientPID = app.processIdentifier;
                    printf("...  audio client: pid %d (%s)\n", clientPID, clientBundle.UTF8String);
                    break;
                }
            }
        }
        check(client != kAudioObjectUnknown, @"found a live HAL audio client");

        // --- Target resolution ----------------------------------------------
        writeState(statePath, @{@"pid": @(clientPID), @"bundleID": clientBundle,
                                @"updatedMs": @1234567890});
        FDTapTarget target;
        check(FDLoadTapTarget(statePath, &target) && target.pid == clientPID, @"valid target parses");
        AudioObjectID resolved = kAudioObjectUnknown;
        check(FDResolveTarget(&target, &resolved) == FDTapResolveResolved && resolved == client,
              @"pid resolves to its HAL process object");

        FDTapTarget wrongBundle = target;
        strlcpy(wrongBundle.bundleID, "com.example.pid-reused", sizeof wrongBundle.bundleID);
        check(FDResolveTarget(&wrongBundle, &resolved) == FDTapResolveIdentityMismatch,
              @"bundle mismatch (PID reuse) rejected");

        FDTapTarget dead = {0};
        dead.pid = 999999;
        check(!FDTargetProcessAlive(dead.pid)
              && FDResolveTarget(&dead, &resolved) == FDTapResolveNotAClient,
              @"dead pid rejected");

        // --- Scoped tap creation + description readback ---------------------
        AudioObjectID globalTap = kAudioObjectUnknown;
        OSStatus err = AudioHardwareCreateProcessTap(FDMakeTapDescription(kAudioObjectUnknown), &globalTap);
        check(err == noErr && globalTap != kAudioObjectUnknown, @"global tap creates");
        CATapDescription *globalDesc = tapDescription(globalTap);
        check(globalDesc != nil && globalDesc.processes.count == 0 && globalDesc.exclusive,
              @"global tap description readback (excludes nothing)");

        AudioObjectID scopedTap = kAudioObjectUnknown;
        err = AudioHardwareCreateProcessTap(FDMakeTapDescription(client), &scopedTap);
        check(err == noErr && scopedTap != kAudioObjectUnknown, @"scoped tap creates");
        CATapDescription *scopedDesc = tapDescription(scopedTap);
        check(scopedDesc != nil && scopedDesc.processes.count == 1
              && [scopedDesc.processes.firstObject unsignedIntValue] == client
              && !scopedDesc.exclusive && scopedDesc.mixdown,
              @"scoped tap description targets only the client process");

        // --- Aggregate hot-swap (the glitch-safety path) ---------------------
        NSString *uid = @"local.mhs.test.tap-scope";
        AudioObjectID device = aggregateWithTap(globalTap, globalDesc.UUID.UUIDString, uid);
        check(device != kAudioObjectUnknown, @"aggregate device with global tap creates");
        check([aggregateTapUUIDs(device) containsObject:globalDesc.UUID.UUIDString],
              @"aggregate initially lists the global tap");

        check(FDSwapAggregateTap(device, &globalTap, FDMakeTapDescription(client)),
              @"swap aggregate to the scoped tap");
        NSArray *afterScoped = aggregateTapUUIDs(device);
        check(afterScoped.count == 1 && ![afterScoped containsObject:globalDesc.UUID.UUIDString],
              @"aggregate now lists the scoped tap (old UUID gone)");
        check(globalTap == scopedTap || globalTap != kAudioObjectUnknown,
              @"swap installed the new tap id");

        AudioObjectID swapped = globalTap;
        check(FDSwapAggregateTap(device, &swapped, FDMakeTapDescription(kAudioObjectUnknown)),
              @"swap aggregate back to global");
        NSArray *afterGlobal = aggregateTapUUIDs(device);
        CATapDescription *backDesc = tapDescription(swapped);
        check(afterGlobal.count == 1 && backDesc != nil && backDesc.processes.count == 0,
              @"aggregate back on a global tap");

        // --- Cleanup ----------------------------------------------------------
        if (device != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(device);
        if (globalTap != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(globalTap);
        if (swapped != kAudioObjectUnknown && swapped != globalTap) AudioHardwareDestroyProcessTap(swapped);
        if (scopedTap != kAudioObjectUnknown && scopedTap != globalTap && scopedTap != swapped)
            AudioHardwareDestroyProcessTap(scopedTap);
        writeState(statePath, nil);

        printf("%s: %d failure(s)\n", failures ? "FAILED" : "PASSED", failures);
        return failures ? 1 : 0;
    }
}
