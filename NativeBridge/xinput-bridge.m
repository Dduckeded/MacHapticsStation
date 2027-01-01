#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Publishes controller state for the Wine XInput DLL.
// The APEX 6 XUSB interface is left free so OpenJoystickDriver can own it.
// Live input is read from whichever virtual controller that driver publishes,
// regardless of persona: Xbox (SDL/GameController compatible), DualShock 4
// (InControlCompatible), DualSense (DualSenseCompatible), or the OJD generic
// HID gamepad. Every persona feeds the same packed FDXI state; the Wine DLL
// and the engine always see Xbox-style semantics.
enum {
    FlydigiVid = 0x37d7, FlydigiPid = 0x2502,
    XboxVid = 0x045e,
    SonyVid = 0x054c,
    Ds4Pid = 0x09cc,           // InControlCompatible persona
    DualSensePid = 0x0ce6,      // DualSenseCompatible persona
    DualSenseEdgePid = 0x0ce7,  // defensive: DualSense Edge identity
    OjdVid = 0x1209, OjdPid = 0x4a4f, // Generic persona
};

typedef struct __attribute__((packed)) {
    char magic[4];
    uint32_t seq;
    uint16_t buttons;
    uint8_t lt, rt;
    int16_t lx, ly, rx, ry;
    uint8_t connected;
    uint8_t reserved;
    uint64_t updatedMs;
} State;

typedef enum {
    PadXbox = 0,
    PadDS4,
    PadDualSense,
    PadGeneric,
} PadFormat;

// One open virtual pad. The record owns the report buffer registered with
// IOHIDLib and is passed as the report callback context, so reports can be
// dispatched by persona and ignored from pads that are not active.
typedef struct PadRecord {
    IOHIDDeviceRef dev;
    PadFormat format;
    uint64_t openedMs;
    uint8_t reportBuf[128]; // DualSense report 0x01 is larger than 64 bytes
    struct PadRecord *next;
} PadRecord;

static NSString *statePath;
static uint32_t sequence = 1;
static State last;
static int haveLast;
static int padPresent;      // heartbeat: physical pad attached OR a pad matched this run
static int padEverMatched;  // a virtual pad matched at least once this run
static PadRecord *pads;     // currently open virtual pads
static PadRecord *activePad;
static uint64_t lastNoPadWarnMs;

static uint64_t nowMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

static void writeState(State *s) {
    s->updatedMs = nowMs();
    NSData *data = [NSData dataWithBytes:s length:sizeof(*s)];
    NSString *tmp = [statePath stringByAppendingString:@".tmp"];
    if ([data writeToFile:tmp atomically:NO]) {
        [[NSFileManager defaultManager] removeItemAtPath:statePath error:nil];
        [[NSFileManager defaultManager] moveItemAtPath:tmp toPath:statePath error:nil];
    }
}

static void publish(State *s) {
    int changed = !haveLast || s->buttons != last.buttons || s->lt != last.lt || s->rt != last.rt ||
        s->lx != last.lx || s->ly != last.ly || s->rx != last.rx || s->ry != last.ry ||
        s->connected != last.connected;
    if (changed) sequence++;
    s->seq = sequence;
    last = *s;
    haveLast = 1;
    writeState(s);
}

static int16_t axisFromHid(uint16_t value, int invert) {
    int centered = (int)value - 32768;
    if (invert) centered = -centered;
    if (centered > 32767) centered = 32767;
    if (centered < -32768) centered = -32768;
    return (int16_t)centered;
}

// 8-bit HID axis (DualShock 4 / DualSense sticks), center 128.
static int16_t axisFromByte(uint8_t value, int invert) {
    int centered = ((int)value - 128) * 256;
    if (invert) centered = -centered;
    if (centered > 32767) centered = 32767;
    if (centered < -32768) centered = -32768;
    return (int16_t)centered;
}

// 16-bit signed HID axis (OJD generic gamepad sticks), center 0.
static int16_t axisFromGeneric(uint16_t value, int invert) {
    int v = (int16_t)value;
    if (invert) v = -v;
    if (v > 32767) v = 32767;
    if (v < -32768) v = -32768;
    return (int16_t)v;
}

static uint8_t triggerFromHid(uint16_t value) {
    if (value > 1023) value = 1023;
    return (uint8_t)((value * 255u) / 1023u);
}

// 16-bit HID trigger axis (OJD generic gamepad Z/Rz), 0..32767.
static uint8_t triggerFromGeneric(uint16_t value) {
    if (value > 32767) value = 32767;
    return (uint8_t)((value * 255u) / 32767u);
}

static void applyHat(uint8_t hat, uint16_t *buttons) {
    switch (hat) {
        case 1: *buttons |= 0x0001; break;
        case 2: *buttons |= 0x0001 | 0x0008; break;
        case 3: *buttons |= 0x0008; break;
        case 4: *buttons |= 0x0002 | 0x0008; break;
        case 5: *buttons |= 0x0002; break;
        case 6: *buttons |= 0x0002 | 0x0004; break;
        case 7: *buttons |= 0x0004; break;
        case 8: *buttons |= 0x0001 | 0x0004; break;
        default: break;
    }
}

// FDXI button bits (Xbox conventions used by the engine's Wine DLL):
// dpad up/down/left/right 0x0001/2/4/8, Menu 0x0010, View 0x0020,
// LS 0x0040, RS 0x0080, LB 0x0100, RB 0x0200, Guide 0x0400,
// A 0x1000, B 0x2000, X 0x4000, Y 0x8000.

static void publishXboxReport(const uint8_t *r, CFIndex n) {
    if (n < 16 || r[0] != 0x01) return;
    uint16_t lx = (uint16_t)(r[1] | (r[2] << 8));
    uint16_t ly = (uint16_t)(r[3] | (r[4] << 8));
    uint16_t rx = (uint16_t)(r[5] | (r[6] << 8));
    uint16_t ry = (uint16_t)(r[7] | (r[8] << 8));
    uint16_t lt = (uint16_t)(r[9] | ((r[10] & 0x03) << 8));
    uint16_t rt = (uint16_t)(r[11] | ((r[12] & 0x03) << 8));
    uint8_t hat = r[13] & 0x0f;
    uint16_t raw = (uint16_t)(r[14] | (r[15] << 8));
    uint16_t buttons = 0;
    if (raw & 0x0001) buttons |= 0x1000; // A
    if (raw & 0x0002) buttons |= 0x2000; // B
    if (raw & 0x0008) buttons |= 0x4000; // X
    if (raw & 0x0010) buttons |= 0x8000; // Y
    if (raw & 0x0040) buttons |= 0x0100; // LB
    if (raw & 0x0080) buttons |= 0x0200; // RB
    if (raw & 0x0400) buttons |= 0x0020; // View
    if (raw & 0x0800) buttons |= 0x0010; // Menu
    if (raw & 0x1000) buttons |= 0x0040; // LS
    if (raw & 0x2000) buttons |= 0x0080; // RS
    if (raw & 0x4000) buttons |= 0x0400; // Guide
    applyHat(hat, &buttons);

    State s;
    memset(&s, 0, sizeof s);
    memcpy(s.magic, "FDXI", 4);
    s.buttons = buttons;
    s.lt = triggerFromHid(lt);
    s.rt = triggerFromHid(rt);
    s.lx = axisFromHid(lx, 0);
    s.ly = axisFromHid(ly, 1);
    s.rx = axisFromHid(rx, 0);
    s.ry = axisFromHid(ry, 1);
    s.connected = 1;
    publish(&s);
}

// DualShock 4 USB report 0x01 (InControlCompatible persona, 054C:09CC), as
// published by OJD's DualShock4USB descriptor: sticks X/Y/Z/Rz = bytes 1-4,
// hat + buttons = bytes 5-7, analog L2/R2 (descriptor axes Rx/Ry) = bytes 8-9.
// Verified against OJD 0.9.3's virtual feed: the hat is 0-based (0=up,
// 2=right, 4=down, 6=left, 8=neutral), one less than the Xbox encoding
// applyHat expects, so it is shifted by one.
static void publishDS4Report(const uint8_t *r, CFIndex n) {
    if (n < 10 || r[0] != 0x01) return;
    uint16_t buttons = 0;
    applyHat((uint8_t)((r[5] & 0x0f) + 1), &buttons);
    if (r[5] & 0x10) buttons |= 0x4000; // square   -> X
    if (r[5] & 0x20) buttons |= 0x1000; // cross    -> A
    if (r[5] & 0x40) buttons |= 0x2000; // circle   -> B
    if (r[5] & 0x80) buttons |= 0x8000; // triangle -> Y
    if (r[6] & 0x01) buttons |= 0x0100; // L1       -> LB
    if (r[6] & 0x02) buttons |= 0x0200; // R1       -> RB
    if (r[6] & 0x10) buttons |= 0x0020; // share    -> View
    if (r[6] & 0x20) buttons |= 0x0010; // options  -> Menu
    if (r[6] & 0x40) buttons |= 0x0040; // L3       -> LS
    if (r[6] & 0x80) buttons |= 0x0080; // R3       -> RS
    if (r[7] & 0x01) buttons |= 0x0400; // PS       -> Guide
    // L2/R2 button bits (r[6] 0x04/0x08) and touchpad click (r[7] 0x02) have
    // no XInput equivalent; the analog trigger bytes carry L2/R2.

    State s;
    memset(&s, 0, sizeof s);
    memcpy(s.magic, "FDXI", 4);
    s.buttons = buttons;
    s.lt = r[8];
    s.rt = r[9];
    s.lx = axisFromByte(r[1], 0);
    s.ly = axisFromByte(r[2], 1);
    s.rx = axisFromByte(r[3], 0);
    s.ry = axisFromByte(r[4], 1);
    s.connected = 1;
    publish(&s);
}

// DualSense USB report 0x01 (DualSenseCompatible persona, 054C:0CE6), as
// published by OJD's DualSenseUSB descriptor: sticks X/Y/Z/Rz = bytes 1-4,
// analog L2/R2 (descriptor axes Rx/Ry) = bytes 5-6, counter = byte 7,
// hat + buttons = bytes 8-10. Verified against OJD 0.9.3's virtual feed:
// like the DualShock 4, the hat is 0-based and shifted by one for applyHat.
static void publishDualSenseReport(const uint8_t *r, CFIndex n) {
    if (n < 11 || r[0] != 0x01) return;
    uint16_t buttons = 0;
    applyHat((uint8_t)((r[8] & 0x0f) + 1), &buttons);
    if (r[8] & 0x10) buttons |= 0x4000; // square   -> X
    if (r[8] & 0x20) buttons |= 0x1000; // cross    -> A
    if (r[8] & 0x40) buttons |= 0x2000; // circle   -> B
    if (r[8] & 0x80) buttons |= 0x8000; // triangle -> Y
    if (r[9] & 0x01) buttons |= 0x0100; // L1       -> LB
    if (r[9] & 0x02) buttons |= 0x0200; // R1       -> RB
    if (r[9] & 0x10) buttons |= 0x0020; // create   -> View
    if (r[9] & 0x20) buttons |= 0x0010; // options  -> Menu
    if (r[9] & 0x40) buttons |= 0x0040; // L3       -> LS
    if (r[9] & 0x80) buttons |= 0x0080; // R3       -> RS
    if (r[10] & 0x01) buttons |= 0x0400; // PS      -> Guide
    // L2/R2 button bits (r[9] 0x04/0x08), touchpad click (r[10] 0x02) and
    // mute (r[10] 0x04) have no XInput equivalent.

    State s;
    memset(&s, 0, sizeof s);
    memcpy(s.magic, "FDXI", 4);
    s.buttons = buttons;
    s.lt = r[5];
    s.rt = r[6];
    s.lx = axisFromByte(r[1], 0);
    s.ly = axisFromByte(r[2], 1);
    s.rx = axisFromByte(r[3], 0);
    s.ry = axisFromByte(r[4], 1);
    s.connected = 1;
    publish(&s);
}

// OJD generic HID gamepad (Generic persona, 1209:4A4F). OJD's
// OJDGenericGamepad descriptor has no report ID: buttons 1-16 = bytes 0-1
// (bit i = button i+1), hat = byte 2 (Xbox-style 1..8, 0 = neutral), then
// 16-bit little-endian axes X, Y, Z, Rx, Ry, Rz = bytes 3-14 where X/Y/Rx/Ry
// are signed sticks (center 0) and Z/Rz are 0..32767 triggers. Button order
// verified against OJD 0.9.3's virtual feed and its exported SDL mapping:
// 1=South, 2=East, 3=West, 4=North, 5/6=shoulders, 7=Back, 8=Start,
// 9/10=stick clicks, 11=Guide.
static void publishGenericReport(const uint8_t *r, CFIndex n) {
    if (n < 15) return;
    uint16_t raw = (uint16_t)(r[0] | (r[1] << 8));
    uint16_t buttons = 0;
    applyHat(r[2], &buttons);
    if (raw & 0x0001) buttons |= 0x1000; // 1  South    -> A
    if (raw & 0x0002) buttons |= 0x2000; // 2  East     -> B
    if (raw & 0x0004) buttons |= 0x4000; // 3  West     -> X
    if (raw & 0x0008) buttons |= 0x8000; // 4  North    -> Y
    if (raw & 0x0010) buttons |= 0x0100; // 5  L1       -> LB
    if (raw & 0x0020) buttons |= 0x0200; // 6  R1       -> RB
    if (raw & 0x0040) buttons |= 0x0020; // 7  Back     -> View
    if (raw & 0x0080) buttons |= 0x0010; // 8  Start    -> Menu
    if (raw & 0x0100) buttons |= 0x0040; // 9  L3       -> LS
    if (raw & 0x0200) buttons |= 0x0080; // 10 R3       -> RS
    if (raw & 0x0400) buttons |= 0x0400; // 11 Guide    -> Guide
    // 12 (misc1) and 13-16 have no XInput equivalent.

    State s;
    memset(&s, 0, sizeof s);
    memcpy(s.magic, "FDXI", 4);
    s.buttons = buttons;
    s.lt = triggerFromGeneric((uint16_t)(r[7] | (r[8] << 8)));   // Z  = LT
    s.rt = triggerFromGeneric((uint16_t)(r[13] | (r[14] << 8))); // Rz = RT
    s.lx = axisFromGeneric((uint16_t)(r[3] | (r[4] << 8)), 0);   // X
    s.ly = axisFromGeneric((uint16_t)(r[5] | (r[6] << 8)), 1);   // Y
    s.rx = axisFromGeneric((uint16_t)(r[9] | (r[10] << 8)), 0);  // Rx
    s.ry = axisFromGeneric((uint16_t)(r[11] | (r[12] << 8)), 1); // Ry
    s.connected = 1;
    publish(&s);
}

static void publishIdleConnected(void) {
    State s;
    memset(&s, 0, sizeof s);
    memcpy(s.magic, "FDXI", 4);
    s.connected = padPresent ? 1 : 0;
    if (haveLast && last.connected == s.connected && padPresent) {
        last.connected = 1;
        writeState(&last);
        return;
    }
    publish(&s);
}

static int flydigiAttached(void) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS) return 0;
    io_service_t cur;
    int found = 0;
    while ((cur = IOIteratorNext(it))) {
        int vid = 0, pid = 0;
        CFNumberRef v = IORegistryEntryCreateCFProperty(cur, CFSTR("idVendor"), kCFAllocatorDefault, 0);
        CFNumberRef p = IORegistryEntryCreateCFProperty(cur, CFSTR("idProduct"), kCFAllocatorDefault, 0);
        if (v) { CFNumberGetValue(v, kCFNumberIntType, &vid); CFRelease(v); }
        if (p) { CFNumberGetValue(p, kCFNumberIntType, &pid); CFRelease(p); }
        IOObjectRelease(cur);
        if (vid == FlydigiVid && pid == FlydigiPid) { found = 1; break; }
    }
    IOObjectRelease(it);
    return found;
}

// Rate-limited (once per 30 s) exposure of the failure class where the
// physical pad is attached but no OJD virtual pad currently matches, so
// install/loopback logs no longer hide it behind an idle heartbeat.
static void warnIfNoVirtualPad(int flydigi) {
    if (!flydigi || pads) return;
    uint64_t now = nowMs();
    if (lastNoPadWarnMs && now - lastNoPadWarnMs < 30000) return;
    lastNoPadWarnMs = now;
    fprintf(stderr, "[FD] WARNING: Flydigi pad attached but no OJD virtual gamepad matched "
            "(unsupported persona?); xinput state stays idle\n");
}

static const char *formatName(PadFormat f) {
    switch (f) {
        case PadXbox: return "xbox";
        case PadDS4: return "dualshock4";
        case PadDualSense: return "dualsense";
        case PadGeneric: return "generic-hid";
    }
    return "?";
}

static void chooseActivePad(void) {
    // Prefer the most recently opened matching pad; when several personas
    // are published at once, prefer Xbox (the engine catalog assumes Xbox
    // semantics).
    PadRecord *best = NULL;
    for (PadRecord *r = pads; r; r = r->next) {
        if (!best) { best = r; continue; }
        int bestXbox = best->format == PadXbox;
        int rXbox = r->format == PadXbox;
        if (rXbox != bestXbox) { if (rXbox) best = r; continue; }
        if (r->openedMs > best->openedMs) best = r;
    }
    if (best == activePad) return;
    activePad = best;
    if (best) fprintf(stderr, "[FD] active virtual controller: %s\n", formatName(best->format));
}

static void onReport(void *ctx, IOReturn result, void *sender, IOHIDReportType type, uint32_t reportID, uint8_t *report, CFIndex len) {
    (void)result; (void)sender; (void)type; (void)reportID;
    PadRecord *rec = ctx;
    if (!rec || rec != activePad) return;
    switch (rec->format) {
        case PadXbox: publishXboxReport(report, len); break;
        case PadDS4: publishDS4Report(report, len); break;
        case PadDualSense: publishDualSenseReport(report, len); break;
        case PadGeneric: publishGenericReport(report, len); break;
    }
}

static PadFormat formatForDevice(int vid, int pid) {
    if (vid == XboxVid) return PadXbox;
    if (vid == SonyVid && pid == Ds4Pid) return PadDS4;
    if (vid == SonyVid && (pid == DualSensePid || pid == DualSenseEdgePid)) return PadDualSense;
    if (vid == OjdVid && pid == OjdPid) return PadGeneric;
    return (PadFormat)-1;
}

static void onMatch(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef dev) {
    (void)ctx; (void)result; (void)sender;
    int vid = [(__bridge NSNumber *)IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDVendorIDKey)) intValue];
    int pid = [(__bridge NSNumber *)IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDProductIDKey)) intValue];
    int page = [(__bridge NSNumber *)IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDPrimaryUsagePageKey)) intValue];
    int usage = [(__bridge NSNumber *)IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDPrimaryUsageKey)) intValue];
    if (page != 1 || usage != 5) return; // gamepad
    PadFormat format = formatForDevice(vid, pid);
    if (format == (PadFormat)-1) return;
    for (PadRecord *r = pads; r; r = r->next) {
        if (r->dev == dev) return; // already tracked
    }
    if (IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone) != kIOReturnSuccess) return;
    PadRecord *rec = calloc(1, sizeof *rec);
    if (!rec) return;
    rec->dev = dev;
    rec->format = format;
    rec->openedMs = nowMs();
    rec->next = pads;
    pads = rec;
    IOHIDDeviceRegisterInputReportCallback(dev, rec->reportBuf, sizeof rec->reportBuf, onReport, rec);
    IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    padEverMatched = 1;
    chooseActivePad();
    fprintf(stderr, "[FD] reading OpenJoystickDriver virtual controller (%s)\n", formatName(format));
}

static void onRemoval(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef dev) {
    (void)ctx; (void)result; (void)sender;
    PadRecord **link = &pads;
    while (*link && (*link)->dev != dev) link = &(*link)->next;
    if (!*link) return; // not one of our pads
    PadRecord *rec = *link;
    *link = rec->next;
    // Clear the report registration (NULL buffer/callback) before freeing
    // the record so no in-flight callback can touch it. The SDK declares the
    // buffer nonnull, but NULL is the accepted way to unregister.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
    IOHIDDeviceRegisterInputReportCallback(dev, NULL, 0, NULL, NULL);
#pragma clang diagnostic pop
    IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    IOHIDDeviceClose(dev, kIOHIDOptionsTypeNone);
    if (activePad == rec) activePad = NULL;
    free(rec);
    // A mid-session persona switch republishes a new virtual pad; re-scan
    // picks it up via onMatch instead of heartbeating stale state.
    chooseActivePad();
    fprintf(stderr, "[FD] virtual controller removed; %s\n", pads ? "switched to remaining pad" : "waiting for a new one");
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: xinput-bridge <state-file>\n");
            return 1;
        }
        statePath = [NSString stringWithUTF8String:argv[1]];
        padPresent = flydigiAttached();
        publishIdleConnected();

        IOHIDManagerRef mgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        IOHIDManagerSetDeviceMatching(mgr, NULL);
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, onMatch, NULL);
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, onRemoval, NULL);
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
        IOHIDManagerOpen(mgr, kIOHIDOptionsTypeNone);

        [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            int flydigi = flydigiAttached();
            // Heartbeat only while a virtual pad matched this run or the
            // physical Flydigi is attached (FlydigiLoopback semantics).
            padPresent = flydigi || padEverMatched;
            warnIfNoVirtualPad(flydigi);
            if (haveLast && last.connected && padPresent) writeState(&last);
            else publishIdleConnected();
        }];
        fprintf(stderr, "[FD] xinput bridge waiting for virtual controller (xbox/dualshock4/dualsense/generic), XUSB left free\n");
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
