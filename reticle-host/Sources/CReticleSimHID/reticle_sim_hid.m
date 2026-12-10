#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <malloc/malloc.h>
#import <dlfcn.h>
#import <xpc/xpc.h>
#import "reticle_sim_hid.h"

// Private CoreSimulator/SimulatorKit HID input for the iOS simulator.
//
// History: an earlier revision hand-built an Indigo touch message from
// `IndigoHIDMessageForMouseNSEvent` and delivered it over a mach send right
// pulled out of the SimDeviceIO port graph. That path links and sends without
// error on iOS 26.3+, but the synthesized touch is silently dropped (or
// misread as a Home gesture) — the frameworks stopped routing bare mouse-event
// Indigo messages to the digitizer. Verified against a real baguette-driven tap
// that DID land on the same control, so the runtime supports HID; our message
// shape and delivery were wrong.
//
// Current recipe (reverse-engineered from Xcode 26 SimulatorKit; the same one
// baguette uses, verified on iOS 26.3/26.4):
//
//   1. Deliver through `SimDeviceLegacyHIDClient` (the Swift class
//      `_TtC12SimulatorKit24SimDeviceLegacyHIDClient`) via
//      `-sendWithMessage:freeWhenDone:completionQueue:completion:`, NOT a raw
//      mach_msg. Warm the client once by creating the pointer + mouse services.
//   2. Build a real `IOHIDEvent` digitizer parent with a finger child appended
//      (`IOHIDEventCreateDigitizerEvent` + `IOHIDEventCreateDigitizerFingerEvent`
//      + `IOHIDEventAppendEvent`) — iOS touches always arrive as parent+child.
//   3. Wrap it through `IndigoHIDMessageForTrackpadEventFromHIDEventRef` (the one
//      *FromHIDEventRef wrapper that accepts digitizer events), then patch two
//      byte slots the wrapper leaves zeroed: the touch-target tag (0x32) at
//      0x6c/0x10c, and the edge bitmask at 0x3a/0x3b (0 for interior touches).
//   4. Keyboard goes through `IndigoHIDMessageForHIDArbitrary(target,page,usage,op)`.
//
// Everything is resolved dynamically so this links on any Xcode and degrades to
// a clear error when a symbol/class is absent. Simulator-only; fragile by nature.
//
// DTUHID (preferred when the runtime has it). From CoreSimulator 1155.4 (Xcode 27)
// a booted guest runs `dtuhidd`, a CoreDevice HID daemon, and backboardd's
// SimulatorHID suppresses its own Indigo touch service in its favour. Our first
// Indigo event reconnects that service, but whether backboardd then re-attaches
// it as a digitizer is a race decided per boot. Measured on iOS 26.3.1 under
// CoreSimulator 1174.9: 12 of 26 erased boots lost it, and every touch on such a
// boot was then dropped until the next boot — dispatched cleanly, never in
// backboardd's touch pipeline. (In backboardd's log: a good boot follows the
// "Connecting dtuhidd-suppressed service due to IndigoHID event" line with
// "digitizer attached (sender ACEFADE00000007)", a lost one never does.) The
// warm-up services were ruled out: skipping them lost the race as often (6 of 12).
// A touch sent to dtuhidd's own digitizer service lands on those same devices,
// so touches and keys go there whenever its service answers, and the Indigo
// recipe above is the fallback for runtimes that predate it. The wire format
// (an XPC dictionary per event, normalized top-left coordinates) is the one
// idb's DTUHID transport uses.

typedef CFTypeRef (*CreateDigitizerFn)(CFAllocatorRef, uint64_t, uint32_t,
                                       uint32_t, uint32_t, uint32_t, uint32_t,
                                       double, double, double, double, double,
                                       bool, bool, uint32_t);
typedef CFTypeRef (*CreateFingerFn)(CFAllocatorRef, uint64_t,
                                    uint32_t, uint32_t, uint32_t,
                                    double, double, double, double, double,
                                    bool, bool, uint32_t);
typedef void  (*AppendEventFn)(CFTypeRef, CFTypeRef, uint32_t);
typedef void *(*TrackpadWrapFn)(const void *);
typedef void *(*ServiceFn)(void);
typedef void *(*HIDArbitraryFn)(uint32_t, uint32_t, uint32_t, uint32_t);
typedef id (*MsgSendCtx)(id, SEL, NSString *, NSError **);
typedef id (*MsgSendErr)(id, SEL, NSError **);
typedef id (*MsgSendPlain)(id, SEL);
typedef id (*MsgSendInitDev)(id, SEL, id, NSError **);
// -sendWithMessage:freeWhenDone:completionQueue:completion:
typedef void (*MsgSendHID)(id, SEL, void *, BOOL, id, id);

// Touch-target tag iOS reads to route the event to the digitizer subsystem.
static const uint32_t kTouchTarget = 0x32;
// kIOHIDDigitizerTransducerTypeFinger.
static const uint32_t kTransducerFinger = 2;

static void set_err(char *err, size_t errlen, NSString *msg) {
    if (err && errlen > 0) { strncpy(err, msg.UTF8String ?: "unknown error", errlen - 1); err[errlen - 1] = '\0'; }
}

static NSString *developer_dir(void) {
    NSString *dev = NSProcessInfo.processInfo.environment[@"DEVELOPER_DIR"];
    if (dev.length) return dev;
    FILE *fp = popen("/usr/bin/xcode-select -p 2>/dev/null", "r");
    if (fp) {
        char buf[1024]; NSMutableString *out = [NSMutableString string]; size_t n;
        while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) [out appendString:[[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding]];
        pclose(fp);
        NSString *t = [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length) return t;
    }
    return @"/Applications/Xcode.app/Contents/Developer";
}

// Resolved symbols, cached process-wide (write-once on first use).
static CreateDigitizerFn gCreateDigitizer = NULL;
static CreateFingerFn    gCreateFinger    = NULL;
static AppendEventFn     gAppendEvent     = NULL;
static TrackpadWrapFn    gTrackpadWrap    = NULL;
static HIDArbitraryFn    gHidArbitrary    = NULL;
static ServiceFn         gCreatePointerSvc = NULL;
static ServiceFn         gCreateMouseSvc   = NULL;

static void *load_simkit(NSString **reason) {
    static void *simkit = NULL;
    if (simkit) return simkit;
    NSString *dev = developer_dir();
    // IOKit provides the IOHIDEvent* constructors; pull it in explicitly so the
    // symbols are present regardless of what the host process already linked.
    dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    for (NSString *p in @[[dev stringByAppendingString:@"/Library/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"],
                          @"/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"]) {
        dlopen(p.fileSystemRepresentation, RTLD_NOW);
    }
    // Xcode 27 moved SimulatorKit from Developer/Library/PrivateFrameworks to the
    // app bundle's Contents/SharedFrameworks; try the old home first.
    void *h = NULL;
    for (NSString *p in @[[dev stringByAppendingString:@"/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit"],
                          [dev stringByAppendingString:@"/../SharedFrameworks/SimulatorKit.framework/SimulatorKit"]]) {
        if ((h = dlopen(p.fileSystemRepresentation, RTLD_NOW))) break;
    }
    if (!h) { if (reason) *reason = @"cannot dlopen SimulatorKit"; return NULL; }
    simkit = h; return simkit;
}

// Resolve the IOHIDEvent constructors + the SimulatorKit Indigo builders once.
static int resolve_symbols(NSString **reason) {
    static int resolved = 0;
    if (resolved) return 0;
    void *kit = load_simkit(reason);
    if (!kit) return 1;
    gCreateDigitizer  = (CreateDigitizerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
    gCreateFinger     = (CreateFingerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEvent");
    gAppendEvent      = (AppendEventFn)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
    gTrackpadWrap     = (TrackpadWrapFn)dlsym(kit, "IndigoHIDMessageForTrackpadEventFromHIDEventRef");
    gHidArbitrary     = (HIDArbitraryFn)dlsym(kit, "IndigoHIDMessageForHIDArbitrary");
    gCreatePointerSvc = (ServiceFn)dlsym(kit, "IndigoHIDMessageToCreatePointerService");
    gCreateMouseSvc   = (ServiceFn)dlsym(kit, "IndigoHIDMessageToCreateMouseService");
    if (!gCreateDigitizer || !gCreateFinger || !gAppendEvent) {
        if (reason) *reason = @"IOHIDEventCreateDigitizer* not found (IOKit)"; return 10;
    }
    if (!gTrackpadWrap) {
        if (reason) *reason = @"IndigoHIDMessageForTrackpadEventFromHIDEventRef not found"; return 11;
    }
    resolved = 1;
    return 0;
}

static id device_for_udid(NSString *udid, NSString **reason) {
    Class ctxClass = NSClassFromString(@"SimServiceContext");
    if (!ctxClass) { if (reason) *reason = @"SimServiceContext not found"; return nil; }
    NSError *err = nil;
    id ctx = ((MsgSendCtx)objc_msgSend)((id)ctxClass, NSSelectorFromString(@"sharedServiceContextForDeveloperDir:error:"), developer_dir(), &err);
    if (!ctx) { if (reason) *reason = [NSString stringWithFormat:@"no service context: %@", err]; return nil; }
    id set = ((MsgSendErr)objc_msgSend)(ctx, NSSelectorFromString(@"defaultDeviceSetWithError:"), &err);
    if (!set) { if (reason) *reason = [NSString stringWithFormat:@"no device set: %@", err]; return nil; }
    NSArray *devices = ((MsgSendPlain)objc_msgSend)(set, NSSelectorFromString(@"devices"));
    for (id d in devices) {
        id uuid = ((MsgSendPlain)objc_msgSend)(d, NSSelectorFromString(@"UDID"));
        NSString *s = ((MsgSendPlain)objc_msgSend)(uuid, NSSelectorFromString(@"UUIDString"));
        if ([s caseInsensitiveCompare:udid] == NSOrderedSame) return d;
    }
    if (reason) *reason = [NSString stringWithFormat:@"no simulator with udid %@", udid];
    return nil;
}

// Send one already-built Indigo message through the legacy HID client. The
// client takes ownership of `msg` (freeWhenDone:YES) — a malloc'd buffer from
// the SimulatorKit builders — so the caller must not free it afterwards.
static void hid_send(id client, void *msg) {
    SEL sel = NSSelectorFromString(@"sendWithMessage:freeWhenDone:completionQueue:completion:");
    Class cls = object_getClass(client);
    IMP imp = class_getMethodImplementation(cls, sel);
    if (!imp) return;
    ((MsgSendHID)imp)(client, sel, msg, YES, nil, nil);
}

// Resolve + warm a SimDeviceLegacyHIDClient for a device, cached per udid. The
// client keeps the HID pipeline (pointer + mouse services) alive for its
// lifetime, so we warm it exactly once.
static id hid_client(NSString *udid, NSString **reason) {
    static NSMutableDictionary *cache = nil;
    if (!cache) cache = [NSMutableDictionary dictionary];
    id existing = cache[udid];
    if (existing) return existing;

    if (resolve_symbols(reason) != 0) return nil;
    id device = device_for_udid(udid, reason);
    if (!device) return nil;

    // The class ships under its Swift-mangled name in SimulatorKit.
    Class cls = NSClassFromString(@"_TtC12SimulatorKit24SimDeviceLegacyHIDClient");
    if (!cls) cls = objc_lookUpClass("SimDeviceLegacyHIDClient");
    if (!cls) { if (reason) *reason = @"SimDeviceLegacyHIDClient class not found"; return nil; }

    id allocated = ((MsgSendPlain)objc_msgSend)((id)cls, NSSelectorFromString(@"alloc"));
    if (!allocated) { if (reason) *reason = @"SimDeviceLegacyHIDClient alloc failed"; return nil; }
    NSError *err = nil;
    id client = ((MsgSendInitDev)objc_msgSend)(allocated, NSSelectorFromString(@"initWithDevice:error:"), device, &err);
    if (!client) { if (reason) *reason = [NSString stringWithFormat:@"SimDeviceLegacyHIDClient init failed: %@", err]; return nil; }

    // Warm the HID pipeline: create the pointer + mouse services so the
    // digitizer/keyboard events downstream have somewhere to route.
    if (gCreatePointerSvc) { void *m = gCreatePointerSvc(); if (m) { hid_send(client, m); usleep(20 * 1000); } }
    if (gCreateMouseSvc)   { void *m = gCreateMouseSvc();   if (m) { hid_send(client, m); usleep(20 * 1000); } }

    cache[udid] = client; // retain
    return client;
}

// ---- DTUHID: XPC to the guest's dtuhidd ----------------------------------------

static NSString *const kDTUDigitizerService = @"com.apple.coredevice.feature.remote.hid.digitizer";
typedef xpc_object_t (*EndpointFromPortFn)(mach_port_t, uint64_t, uint64_t);
typedef xpc_connection_t (*ConnFromEndpointFn)(xpc_object_t);
typedef void (*EnableSim2HostFn)(xpc_connection_t);
typedef mach_port_t (*MsgSendLookup)(id, SEL, NSString *, NSError **);

static xpc_object_t dtu_message(const char *type, bool barrier, xpc_object_t payload) {
    xpc_object_t m = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(m, "messageType", type);
    xpc_dictionary_set_bool(m, "isBarrier", barrier);
    xpc_dictionary_set_string(m, "featureIdentifier", kDTUDigitizerService.UTF8String);
    xpc_dictionary_set_value(m, "payload", payload);
    return m;
}

static xpc_object_t dtu_key_payload(uint32_t usage, uint32_t state) {
    xpc_object_t p = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(p, "usageCode", usage);
    xpc_dictionary_set_uint64(p, "state", state); // 1 = down, 2 = up (0 is rejected)
    return p;
}

// Connect to dtuhidd's digitizer service in the guest, cached per udid. NULL when
// the runtime has no dtuhidd (CoreSimulator < 1155.4) or it does not answer — the
// caller then falls back to Indigo; `reason` says which.
static xpc_connection_t dtu_connection(NSString *udid, NSString **reason) {
    static NSMutableDictionary *cache = nil;
    if (!cache) cache = [NSMutableDictionary dictionary];
    id cached = cache[udid];
    if (cached) return cached == (id)kCFNull ? NULL : (xpc_connection_t)cached;

    xpc_connection_t conn = NULL;
    NSString *why = nil;
    void *h = dlopen(NULL, RTLD_NOW);
    EndpointFromPortFn endpointFromPort = (EndpointFromPortFn)dlsym(h, "xpc_endpoint_create_mach_port_4sim");
    ConnFromEndpointFn connFromEndpoint = (ConnFromEndpointFn)dlsym(h, "xpc_connection_create_from_endpoint");
    EnableSim2HostFn enableSim2Host = (EnableSim2HostFn)dlsym(h, "xpc_connection_enable_sim2host_4sim");
    id device = (endpointFromPort && connFromEndpoint && enableSim2Host && load_simkit(&why)) ? device_for_udid(udid, &why) : nil;
    if (!endpointFromPort || !connFromEndpoint || !enableSim2Host) why = @"xpc *_4sim symbols not found";
    if (device) {
        NSError *err = nil;
        mach_port_t port = ((MsgSendLookup)objc_msgSend)(device, NSSelectorFromString(@"lookup:error:"), kDTUDigitizerService, &err);
        if (port == MACH_PORT_NULL) {
            why = [NSString stringWithFormat:@"no dtuhidd digitizer service in the guest: %@", err.localizedDescription ?: @"lookup returned no port"];
        } else {
            xpc_object_t endpoint = endpointFromPort(port, 0, 0); // consumes the lookup's send right
            conn = endpoint ? connFromEndpoint(endpoint) : NULL;
            if (conn) {
                // Without sim2host the service sees the peer but never a payload.
                enableSim2Host(conn);
                xpc_connection_set_event_handler(conn, ^(xpc_object_t event) { (void)event; });
                xpc_connection_resume(conn);
                // Liveness: a barrier message is the one the daemon answers.
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block BOOL alive = NO;
                xpc_connection_send_message_with_reply(conn, dtu_message("IndigoKeyboardButtonEvent", true, dtu_key_payload(0, 2)),
                    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(xpc_object_t reply) {
                        alive = xpc_get_type(reply) != XPC_TYPE_ERROR;
                        dispatch_semaphore_signal(sem);
                    });
                if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) != 0 || !alive) {
                    why = @"dtuhidd did not answer";
                    xpc_connection_cancel(conn);
                    conn = NULL;
                }
            } else {
                why = @"could not open an XPC connection to dtuhidd";
            }
        }
    }
    cache[udid] = conn ? (id)conn : (id)kCFNull;
    if (!conn && reason) *reason = why;
    return conn;
}

// Send one event and wait until it has left this process — the CLI exits right
// after a gesture, and a later phase must not overtake an earlier one.
static void dtu_send(xpc_connection_t conn, const char *type, xpc_object_t payload) {
    xpc_connection_send_message(conn, dtu_message(type, false, payload));
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    xpc_connection_send_barrier(conn, ^{ dispatch_semaphore_signal(sem); });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
}

// `phase`: 0 = start, 1 = position, 2 = end. Coordinates normalized 0..1, top-left.
static void dtu_touch(xpc_connection_t conn, double xr, double yr, int phase) {
    xpc_object_t point = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_double(point, "x", xr);
    xpc_dictionary_set_double(point, "y", yr);
    xpc_object_t p = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(p, "pointOne", point);
    xpc_dictionary_set_uint64(p, "eventType", (uint64_t)phase);
    xpc_dictionary_set_uint64(p, "edge", 0);
    xpc_dictionary_set_uint64(p, "target", 0);
    dtu_send(conn, "IndigoDigitizerEvent", p);
}

// A key press on the keyboard usage page: down = 1, up = 2.
static void dtu_key(xpc_connection_t conn, uint32_t usage, uint32_t state) {
    dtu_send(conn, "IndigoKeyboardButtonEvent", dtu_key_payload(usage, state));
}

// Monotonic touch identifier; iOS threads a touch sequence by identifier, so a
// down/move/up chain must share one and distinct taps must differ.
static uint32_t next_touch_id(void) {
    static uint32_t counter = 0;
    counter += 1;
    if (counter == 0) counter = 1;
    return counter;
}

// Build a digitizer parent event (with a finger child appended), wrap it into an
// Indigo message, patch the target/edge slots, and dispatch. `phase`: 0=down,
// 1=move, 2=up. Coordinates are normalized 0..1.
static BOOL dispatch_touch(id client, double xr, double yr, uint32_t identifier, int phase, NSString **reason) {
    uint32_t mask = (phase == 2) ? 0x06 /* Touch|Position (lift) */ : 0x07 /* Range|Touch|Position */;
    bool range = (phase != 2);
    bool touch = (phase != 2);
    uint64_t now = mach_absolute_time();

    CFTypeRef parent = gCreateDigitizer(NULL, now, kTransducerFinger,
                                        0, identifier, mask, 0,
                                        xr, yr, 0.0, 0.0, 0.0,
                                        range, touch, 0);
    if (!parent) { if (reason) *reason = @"IOHIDEventCreateDigitizerEvent returned NULL"; return NO; }
    CFTypeRef finger = gCreateFinger(NULL, now,
                                     0, identifier, mask,
                                     xr, yr, 0.0, 0.0, 0.0,
                                     range, touch, 0);
    if (finger) { gAppendEvent(parent, finger, 0); CFRelease(finger); }

    void *msg = gTrackpadWrap(parent);
    CFRelease(parent);
    if (!msg) { if (reason) *reason = @"IndigoHIDMessageForTrackpadEventFromHIDEventRef returned NULL"; return NO; }

    // Patch the target tag (and, on the larger two-record layout, its mirror).
    // Interior touches carry no edge bit, so leave the edge slots zeroed.
    *(uint32_t *)((uint8_t *)msg + 0x6c) = kTouchTarget;
    size_t sz = malloc_size(msg);
    if (sz >= 0x110) *(uint32_t *)((uint8_t *)msg + 0x10c) = kTouchTarget;

    hid_send(client, msg); // client frees msg (freeWhenDone:YES)
    return YES;
}

// The two transports, resolved once per call: dtuhidd when it answers, else the
// warmed Indigo client. Returns NO with `err` filled when neither is usable.
typedef struct { xpc_connection_t dtu; id indigo; } HIDPath;

static BOOL hid_path(const char *udid, HIDPath *path, char *err, size_t errlen) {
    NSString *dtuWhy = nil, *indigoWhy = nil;
    path->dtu = dtu_connection(@(udid), &dtuWhy);
    path->indigo = path->dtu ? nil : hid_client(@(udid), &indigoWhy);
    if (path->dtu || path->indigo) return YES;
    set_err(err, errlen, [NSString stringWithFormat:@"no HID path: dtuhidd: %@; Indigo: %@",
                          dtuWhy ?: @"unavailable", indigoWhy ?: @"HID client unavailable"]);
    return NO;
}

static BOOL touch(HIDPath *path, double xr, double yr, uint32_t identifier, int phase, NSString **reason) {
    if (path->dtu) { dtu_touch(path->dtu, xr, yr, phase); return YES; }
    return dispatch_touch(path->indigo, xr, yr, identifier, phase, reason);
}

// One key transition on the keyboard usage page (0x07): 1 = down, 2 = up.
static BOOL key(HIDPath *path, uint32_t usage, uint32_t state) {
    if (path->dtu) { dtu_key(path->dtu, usage, state); return YES; }
    if (!gHidArbitrary) return NO;
    void *m = gHidArbitrary(kTouchTarget, 0x07, usage, state);
    if (m) hid_send(path->indigo, m);
    return YES;
}

int reticle_sim_hid_available(const char *udid, char *err, size_t errlen) {
    @autoreleasepool {
        HIDPath path;
        return hid_path(udid, &path, err, errlen) ? 0 : 1;
    }
}

int reticle_sim_hid_tap(const char *udid, double x, double y, double w, double h, char *err, size_t errlen) {
    @autoreleasepool {
        HIDPath path;
        if (!hid_path(udid, &path, err, errlen)) return 2;
        NSString *reason = nil;
        double xr = x / (w > 0 ? w : 1), yr = y / (h > 0 ? h : 1);
        uint32_t id = next_touch_id();
        if (!touch(&path, xr, yr, id, 0, &reason)) { set_err(err, errlen, reason ?: @"tap down failed"); return 11; }
        usleep(80 * 1000);
        if (!touch(&path, xr, yr, id, 2, &reason)) { set_err(err, errlen, reason ?: @"tap up failed"); return 12; }
        return 0;
    }
}

int reticle_sim_hid_swipe(const char *udid, double x1, double y1, double x2, double y2,
                          double w, double h, double durationMs, char *err, size_t errlen) {
    @autoreleasepool {
        HIDPath path;
        if (!hid_path(udid, &path, err, errlen)) return 2;
        NSString *reason = nil;
        double sw = (w > 0 ? w : 1), sh = (h > 0 ? h : 1);
        double dist = hypot(x2 - x1, y2 - y1);
        int steps = (int)ceil(dist / 20.0); if (steps < 1) steps = 1;
        double perStep = (durationMs > 0 ? durationMs : 250.0) / steps;
        uint32_t id = next_touch_id();
        if (!touch(&path, x1 / sw, y1 / sh, id, 0, &reason)) { set_err(err, errlen, reason ?: @"swipe down failed"); return 11; }
        for (int i = 1; i <= steps; i++) {
            usleep((useconds_t)(perStep * 1000));
            double t = (double)i / steps, x = x1 + (x2 - x1) * t, y = y1 + (y2 - y1) * t;
            int phase = (i < steps) ? 1 : 2;
            if (!touch(&path, x / sw, y / sh, id, phase, &reason)) { set_err(err, errlen, reason ?: @"swipe step failed"); return 12; }
        }
        return 0;
    }
}

static int ascii_to_keycode(char c, int *shift);

int reticle_sim_hid_type(const char *udid, const char *text, char *err, size_t errlen) {
    @autoreleasepool {
        HIDPath path;
        if (!hid_path(udid, &path, err, errlen)) return 2;
        const uint32_t leftShift = 0xE1; // Left Shift usage on the keyboard page.
        for (const char *p = text; *p; p++) {
            int shift = 0, code = ascii_to_keycode(*p, &shift);
            if (code < 0) continue;
            if (shift && !key(&path, leftShift, 1)) { set_err(err, errlen, @"IndigoHIDMessageForHIDArbitrary not found"); return 10; }
            key(&path, (uint32_t)code, 1);
            key(&path, (uint32_t)code, 2);
            if (shift) key(&path, leftShift, 2);
            usleep(15 * 1000);
        }
        return 0;
    }
}


// Map a printable-ASCII char to its US-layout USB HID keyboard usage (page
// 0x07), setting *shift when the glyph needs Left Shift held. Covers the whole
// 0x20..0x7E range so the Swift side's "typeable by HID" gate (that exact range)
// is honest — anything outside it (CJK, emoji, accented Latin) goes through the
// clipboard + paste path instead. Returns -1 for a glyph with no key.
static int ascii_to_keycode(char c, int *shift) {
    *shift = 0;
    if (c >= 'a' && c <= 'z') return 4 + (c - 'a');
    if (c >= 'A' && c <= 'Z') { *shift = 1; return 4 + (c - 'A'); }
    if (c >= '1' && c <= '9') return 30 + (c - '1');
    if (c == '0') return 39;
    switch (c) {
        case ' ': return 44; case '\n': return 40; case '\t': return 43;
        // Unshifted punctuation.
        case '-': return 45; case '=': return 46; case '[': return 47;
        case ']': return 48; case '\\': return 49; case ';': return 51;
        case '\'': return 52; case '`': return 53; case ',': return 54;
        case '.': return 55; case '/': return 56;
        // Shifted digits.
        case '!': *shift = 1; return 30; case '@': *shift = 1; return 31;
        case '#': *shift = 1; return 32; case '$': *shift = 1; return 33;
        case '%': *shift = 1; return 34; case '^': *shift = 1; return 35;
        case '&': *shift = 1; return 36; case '*': *shift = 1; return 37;
        case '(': *shift = 1; return 38; case ')': *shift = 1; return 39;
        // Shifted punctuation.
        case '_': *shift = 1; return 45; case '+': *shift = 1; return 46;
        case '{': *shift = 1; return 47; case '}': *shift = 1; return 48;
        case '|': *shift = 1; return 49; case ':': *shift = 1; return 51;
        case '"': *shift = 1; return 52; case '~': *shift = 1; return 53;
        case '<': *shift = 1; return 54; case '>': *shift = 1; return 55;
        case '?': *shift = 1; return 56;
        default: return -1;
    }
}

// Press Delete (backspace) `count` times. Keyboard usage 0x2A on the keyboard
// page; the ASCII table `type` uses has no entry for it, which is why emptying a
// field needed its own entry point.
int reticle_sim_hid_delete(const char *udid, int count, char *err, size_t errlen) {
    @autoreleasepool {
        HIDPath path;
        if (!hid_path(udid, &path, err, errlen)) return 2;
        const uint32_t deleteKey = 0x2A; // Keyboard DELETE (Backspace).
        for (int i = 0; i < count; i++) {
            if (!key(&path, deleteKey, 1)) { set_err(err, errlen, @"IndigoHIDMessageForHIDArbitrary not found"); return 10; }
            key(&path, deleteKey, 2);
            usleep(15 * 1000);
        }
        return 0;
    }
}

// Press Cmd+V to paste the (agent-staged) clipboard into the focused field —
// the iOS analogue of Android's KEYCODE_PASTE, used for text the HID keyboard
// can't emit (non-ASCII). Left GUI (Command) is usage 0xE3, 'v' is keycode 25.
int reticle_sim_hid_paste(const char *udid, char *err, size_t errlen) {
    @autoreleasepool {
        HIDPath path;
        if (!hid_path(udid, &path, err, errlen)) return 2;
        const uint32_t leftGui = 0xE3;  // Left GUI (Command) usage.
        const uint32_t vKey = 25;       // 'v' = 4 + ('v' - 'a').
        if (!key(&path, leftGui, 1)) { set_err(err, errlen, @"IndigoHIDMessageForHIDArbitrary not found"); return 10; }
        key(&path, vKey, 1);
        key(&path, vKey, 2);
        key(&path, leftGui, 2);
        return 0;
    }
}
