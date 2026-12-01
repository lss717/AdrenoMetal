// SPDX-License-Identifier: MIT
// A540 standalone Metal trace plugin (H236gm).
//
// A deliberately dependency-free bundle: it links only Foundation, IOKit and
// Metal, so a load failure can only mean "the bundle was not accepted", never a
// missing bridge/Turnip artefact. Metal loads it through MetalPluginName=A540Trace
// and drives the principal class through the original discovery path
// (IOAcceleratorES -> MetalPluginName -> NSBundle -> principal class). Every
// message Metal sends is reported through the native Adreno ABI's Log method,
// which the kernel prints as "NATIVE_MTL: ...".
//
// History that shaped the code (see build-environment-2026-11-10.md §45):
//  * an ad-hoc bundle is refused for backboardd ("unsuitable CT policy 0" and
//    "Library Validation failed") unless its CDHash is in the boot trust cache;
//  * the accelerator port Metal passes to -initWithAcceleratorPort: is not the
//    connection the ABI answers on, and using it kills the calling process, so
//    the trace opens its own connection through IOServiceOpen;
//  * a device that never answers leaves Metal retrying, which is exactly the
//    abandon point the inventory below has to capture.
#define _XOPEN_SOURCE 700   /* ucontext.h: the crash reporter reads pc/lr/sp/fp */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>   /* getprogname */
#include <unistd.h>

extern "C" {
unsigned int _dyld_image_count(void);
const char *_dyld_get_image_name(unsigned int);
const struct mach_header *_dyld_get_image_header(unsigned int);
}
#include <mach/mach.h>
#include <signal.h>
struct NativeDlInfo {
    const char *dli_fname;
    void *dli_fbase;
    const char *dli_sname;
    void *dli_saddr;
};
extern "C" int dladdr(const void *, struct NativeDlInfo *);
#include <sys/stat.h>
#include <fcntl.h>
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0x0100   /* Darwin; _XOPEN_SOURCE hides it */
#endif
#include <ucontext.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <exception>
#include <typeinfo>
#include <cxxabi.h>
#include <unwind.h>
#include <objc/message.h>
#include <objc/objc-exception.h>
#include <mach/task_special_ports.h>
#include <signal.h>
/* <libproc.h> is not in the iOS SDK; these two libSystem calls are all the pid
 * scan needs. */
extern "C" int proc_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize);
extern "C" int proc_name(int pid, void *buffer, uint32_t buffersize);
extern "C" const char *getprogname(void);
#define A540_PROC_ALL_PIDS 1
/* <servers/bootstrap.h> is not in the iOS SDK; the call and the task's own
 * bootstrap port are all this probe needs. */
extern "C" kern_return_t bootstrap_look_up(mach_port_t bootstrapPort, const char *name, mach_port_t *service);
#ifndef RTLD_DEFAULT
#define RTLD_DEFAULT ((void *) -2)   /* _XOPEN_SOURCE hides Darwin's definition */
#endif

#include "NativeAdrenoABI.h"

@interface _MTLDevice : NSObject
// The selector Metal sends to the principal class: declaring it lets the plugin
// ask the real class what it does with the accelerator port (H236gn).
- (instancetype)initWithAcceleratorPort:(unsigned)port;
@end

static const uint32_t kTunnelMagic = 0x4e544e4c;   /* 'NTNL' */
static const uint32_t kMethodLog = 17;
static const uint32_t kMaxLog = 184;

static io_connect_t gConnection;
static uint32_t gSelector;
static unsigned gSequence;
static unsigned gBudget = 6000;
static bool gLoaded;
static id gDeviceInstance;
static id gQueueInstance;
static NSUInteger gTraceGPUPriority;
static NSUInteger gTraceBackgroundGPUPriority;
static IMP gServerContextSetLayer;
static IMP gServerContextSetObjectForSlot;
static IMP gServerContextWaitForCommitId;
static IMP gServerLayerDidCommit;
static IMP gServerDisplayPresentSurface;
static IMP gServerDisplayRenderForTime;
static IMP gServerDisplayAddFrameTs;
static unsigned gServerDispFrameEvents;
static unsigned gServerContextLayerEvents;
static unsigned gServerContextSlotEvents;
static unsigned gServerContextCommitWaits;
static unsigned gServerLayerCommitEvents;
static unsigned gServerDisplaySurfaceEvents;

static bool connectAccelerator(void);

/* H272h: everything logged before the accelerator connection exists used to be
 * dropped silently - that is why the H272g builder line was missing and why
 * "zero output" was ambiguous.  Early lines go to a small ring and are flushed
 * on the first successful emit. */
#define kPendingLines 16
static char gPending[kPendingLines][kMaxLog + 1];
static unsigned gPendingCount;

static void emit_raw(const char *text)
{
    struct { uint32_t magic, method, bytes, reserved; char text[kMaxLog]; } request;
    memset(&request, 0, sizeof request);
    request.magic = kTunnelMagic;
    request.method = kMethodLog;
    size_t n = strlen(text);
    if (n > kMaxLog) n = kMaxLog;
    request.bytes = (uint32_t) n;
    memcpy(request.text, text, n);
    IOConnectCallStructMethod(gConnection, gSelector, &request, sizeof request, NULL, NULL);
}

static void emit(const char *text)
{
    if (!gConnection && !connectAccelerator()) {
        if (gPendingCount < kPendingLines) {
            snprintf(gPending[gPendingCount], kMaxLog + 1, "%s", text);
            gPendingCount++;
        }
        return;
    }
    if (!gConnection) return;
    if (gPendingCount) {
        const unsigned pending = gPendingCount;
        gPendingCount = 0;
        for (unsigned i = 0; i < pending; i++) {
            emit_raw(gPending[i]);
        }
    }
    if (!gBudget) return;
    --gBudget;
    emit_raw(text);
}

/* Crash evidence must survive the normal 800-line trace budget.  The exception,
 * terminate and signal reporters use this path only; ordinary selector tracing
 * keeps the existing bounded budget. */
static void emit_priority(const char *text)
{
    if (!gConnection && !connectAccelerator()) {
        if (gPendingCount < kPendingLines) {
            snprintf(gPending[gPendingCount], kMaxLog + 1, "%s", text);
            gPendingCount++;
        }
        return;
    }
    if (gConnection) emit_raw(text);
}

static void caller(const char *cls, const char *sel, const char *detail)
{
    char line[256];
    snprintf(line, sizeof line, "%s#%u %s %s", cls, ++gSequence, sel, detail ? detail : "");
    emit(line);
}

static void caller_priority(const char *cls, const char *sel, const char *detail)
{
    char line[256];
    snprintf(line, sizeof line, "%s#%u %s %s", cls, ++gSequence, sel, detail ? detail : "");
    emit_priority(line);
}

static void value(const char *cls, const char *sel, const char *name, unsigned long long v)
{
    char detail[64];
    snprintf(detail, sizeof detail, "%s=%llu", name, v);
    caller(cls, sel, detail);
}

/* H417: private QuartzCore APIs must be dispatched by their actual method
 * encoding. A missing selector, an object return and a scalar zero are three
 * different observations. In particular, 21H461's -[CADisplay pointScale]
 * returns a 32-bit integer, not a double. */
static Method observer_method(id object, const char *name)
{
    if (!object || !name) return NULL;
    return class_getInstanceMethod(object_getClass(object), sel_getUid(name));
}

static const char *observer_encoding(id object, const char *name)
{
    Method method = observer_method(object, name);
    return method ? method_getTypeEncoding(method) : NULL;
}

static bool observer_is_object(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && encoding[0] == '@';
}

static bool observer_is_u32(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && strchr("IiQqLlBc", encoding[0]) != NULL;
}

static bool observer_is_u64(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && strchr("QqLlIi", encoding[0]) != NULL;
}

static bool observer_is_double(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && encoding[0] == 'd';
}

static bool observer_is_float(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && encoding[0] == 'f';
}

static bool observer_is_bool(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && (encoding[0] == 'B' || encoding[0] == 'c');
}

static bool observer_is_rect(id object, const char *name)
{
    const char *encoding = observer_encoding(object, name);
    return encoding && strncmp(encoding, "{CGRect=", 8) == 0;
}

static id observer_object(id object, const char *name)
{
    if (!observer_is_object(object, name)) return nil;
    SEL selector = sel_getUid(name);
    @try { return ((id (*)(id, SEL)) objc_msgSend)(object, selector); }
    @catch (id ignored) { return nil; }
}

static uint32_t observer_u32(id object, const char *name, uint32_t fallback)
{
    if (!observer_is_u32(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try { return (uint32_t) ((unsigned long long (*)(id, SEL)) objc_msgSend)(object, selector); }
    @catch (id ignored) { return fallback; }
}

/* H697: taskNamePortOfContextId: hands back a name in THIS process's port space that the
 * WindowServer itself keeps using. Six boots (H690-H694, H696) ended with this
 * process exiting ns=23 code=0x200002000000<name>03 (Mach port guard INVALID_NAME)
 * ~0.55 ms after the Q publish path ran the getter plus pid_for_task plus
 * mach_port_deallocate, and the guarded name equals the task field that the same
 * boot's ctxchange observer recorded (STATUS 400-401). Until the getter's return-
 * time ownership convention is proven, skip the getter AND its dependent
 * queries/deallocations as one group: the Q marker, context ids and display
 * counts stay, owner pid and task fields report the skipped sentinel. Removing
 * only the deallocate would risk a leaked right instead. */
static const int observer_taskname_disabled = 1;

static uint32_t observer_u32_arg(id object, const char *name, uint32_t argument,
                                 uint32_t fallback)
{
    if (!observer_is_u32(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try {
        return (uint32_t) ((unsigned long long (*)(id, SEL, uint32_t)) objc_msgSend)(
            object, selector, argument);
    } @catch (id ignored) {
        return fallback;
    }
}

static unsigned long long observer_u64(id object, const char *name, unsigned long long fallback)
{
    if (!observer_is_u64(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try { return ((unsigned long long (*)(id, SEL)) objc_msgSend)(object, selector); }
    @catch (id ignored) { return fallback; }
}

static double observer_double(id object, const char *name, double fallback)
{
    if (!observer_is_double(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try { return ((double (*)(id, SEL)) objc_msgSend)(object, selector); }
    @catch (id ignored) { return fallback; }
}

static float observer_float(id object, const char *name, float fallback)
{
    if (!observer_is_float(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try { return ((float (*)(id, SEL)) objc_msgSend)(object, selector); }
    @catch (id ignored) { return fallback; }
}

static bool observer_bool(id object, const char *name, bool fallback)
{
    if (!observer_is_bool(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try { return ((BOOL (*)(id, SEL)) objc_msgSend)(object, selector) != NO; }
    @catch (id ignored) { return fallback; }
}

static CGRect observer_rect(id object, const char *name, CGRect fallback)
{
    if (!observer_is_rect(object, name)) return fallback;
    SEL selector = sel_getUid(name);
    @try { return ((CGRect (*)(id, SEL)) objc_msgSend)(object, selector); }
    @catch (id ignored) { return fallback; }
}

static void dump_observer_encodings(const char *label, id object,
                                    const char *const *names, unsigned count)
{
    char detail[184];
    for (unsigned index = 0; index < count; index++) {
        const char *encoding = observer_encoding(object, names[index]);
        snprintf(detail, sizeof detail, "%s %s type=%s", label, names[index],
                 encoding ? encoding : "UNSUPPORTED");
        caller("enc", "method", detail);
    }
}

/* A deliberately bounded read-only layer walk. Root CALayer.contents is not a
 * reliable scene indicator: remote contexts commonly put content in sublayers. */
/* H747E: verified IOSurface helpers (dlopen keeps the bundle
 * dependency-free contract). Ground truth for the kernel-side
 * candidate-field cross-check in NATIVE_SURF dims rows. */
static CFTypeID h747_iosurface_type_id(void)
{
    static CFTypeID tid = 0;
    static int done = 0;
    if (!done) {
        done = 1;
        void *h = dlopen(
            "/System/Library/Frameworks/IOSurface.framework/IOSurface",
            1);
        if (h) {
            unsigned long (*gt)(void) = (unsigned long(*)(void))
                dlsym(h, "IOSurfaceGetTypeID");
            if (gt) tid = (CFTypeID)gt();
        }
    }
    return tid;
}
static uint32_t h747_iosurface_id_of(id ob)
{
    static unsigned (*gi)(const void*) = NULL;
    static int done = 0;
    if (!done) {
        done = 1;
        void *h = dlopen(
            "/System/Library/Frameworks/IOSurface.framework/IOSurface",
            1);
        if (h) gi = (unsigned(*)(const void*))dlsym(h,
            "IOSurfaceGetID");
    }
    return (gi && ob) ? (uint32_t)gi((__bridge const void *)ob) : 0u;
}
static void *h747_iosurface_base_of(id ob)
{
    static void *(*ga)(const void *) = NULL;
    static int done = 0;
    if (!done) {
        done = 1;
        void *h = dlopen(
            "/System/Library/Frameworks/IOSurface.framework/IOSurface",
            1);
        if (h) ga = (void *(*)(const void *))dlsym(h,
            "IOSurfaceGetAddress");
    }
    return (ga && ob) ? ga((__bridge const void *)ob) : NULL;
}
static unsigned gH747SurfSeen;
static unsigned gH747ClsSeen;
static unsigned gH747WalkRows;
static unsigned gH747Walk2;
static void dump_layer_tree(id layer, unsigned depth, unsigned *visited,
                            unsigned *nodes_with_contents)
{
    if (!layer || depth > 3 || *visited >= 64) return;
    const unsigned index = (*visited)++;
    const CGRect frame = observer_rect(layer, "frame", CGRectMake(0, 0, 0, 0));
    const CGRect bounds = observer_rect(layer, "bounds", CGRectMake(0, 0, 0, 0));
    const bool hidden = observer_bool(layer, "hidden", false);
    const float opacity = observer_float(layer, "opacity", -1.0f);
    const bool opaque = observer_bool(layer, "isOpaque", false);
    id contents = observer_object(layer, "contents");
    if (contents && nodes_with_contents) (*nodes_with_contents)++;
    /* H747E: capture up to TWO DISTINCT real IOSurface refs from
     * the layer tree (verified via CFGetTypeID against the
     * dlsym-ed IOSurfaceGetTypeID) and print their userland
     * IOSurfaceGetID - the ground-truth anchor for the kernel
     * dims cand= fields. fbobj itself is an
     * IOMobileFramebufferRef handle, NOT an IOSurface - that
     * probe stays for the record but match=0 there is EXPECTED
     * (wrong-object note, per gate). */
    /* H747F: cls row for the FIRST FOUR non-nil contents nodes of ANY
     * CF type (closes the H747E blind spot: a type mismatch printed
     * nothing at all, so 'no rows' could not separate an empty tree from
     * a non-IOSurface backing). Bounded; read-only. */
    if (contents && gH747ClsSeen < 4) {
        gH747ClsSeen++;
        char cd[96];
        snprintf(cd, sizeof cd,
            "cls#%u node=%u cfid=%lu cls=%.24s",
            gH747ClsSeen, index,
            (unsigned long)CFGetTypeID((CFTypeRef)contents),
            object_getClassName(contents));
        caller("h747", "cls", cd);
    }
    if (contents && gH747SurfSeen < 2) {
        CFTypeID st = h747_iosurface_type_id();
        if (st && CFGetTypeID((CFTypeRef)contents) == st) {
            gH747SurfSeen++;
            char sd[140];
            snprintf(sd, sizeof sd,
                "surf#%u node=%u cls=%.24s id=%u base=%p",
                gH747SurfSeen, index,
                object_getClassName(contents),
                h747_iosurface_id_of(contents),
                h747_iosurface_base_of(contents));
            caller("h747", "surf", sd);
        }
    }
    id context = observer_object(layer, "context");
    const uint32_t contextId = observer_u32(layer, "contextId", UINT32_MAX);
    id sublayers = observer_object(layer, "sublayers");
    const unsigned long long count = observer_is_u64(sublayers, "count")
        ? observer_u64(sublayers, "count", 0) : 0;
    char detail[184];
    snprintf(detail, sizeof detail,
             "depth=%u node=%u class=%.30s frame=%.0fx%.0f bounds=%.0fx%.0f hidden=%d opacity=%.3f opaque=%d contents=%.30s context=%d id=0x%x subs=%llu",
             depth, index, object_getClassName(layer), frame.size.width, frame.size.height,
             bounds.size.width, bounds.size.height, hidden ? 1 : 0, opacity, opaque ? 1 : 0,
             contents ? object_getClassName(contents) : "-", context ? 1 : 0, contextId, count);
    caller("layer", "tree", detail);
    const unsigned long long shown = count < 8 ? count : 8;
    for (unsigned long long child = 0; child < shown && *visited < 64; child++) {
        id sublayer = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(
            sublayers, @selector(objectAtIndex:), child);
        dump_layer_tree(sublayer, depth + 1, visited, nodes_with_contents);
    }
}

/* H419: retain a small per-boot context table on the utility queue.  QuartzCore
 * exposes context ids but not creation callbacks through the supported
 * observation path, so "new" means first observed at one of the fixed samples.
 * Ports are queried once for a new id, while later samples compare the layer
 * root and content counts to identify updates without mutating CA state. */
struct observer_context_state {
    bool used;
    uint32_t id;
    uint32_t display_id;
    uint32_t display_mask;
    uint32_t hosting_id;
    uint32_t client_port;
    uint32_t task_name_port;
    uintptr_t root;
    unsigned root_sublayers;
    unsigned tree_nodes;
    unsigned contents_nodes;
    int owner_pid;
    kern_return_t owner_status;
    char owner_name[32];
};

static struct observer_context_state observed_contexts[8];

static void
observe_context_state(const char *why, id server, uint32_t id,
                      uint32_t display_id, uint32_t display_mask,
                      uintptr_t root, unsigned root_sublayers,
                      unsigned tree_nodes, unsigned contents_nodes)
{
    unsigned free_index = sizeof observed_contexts / sizeof observed_contexts[0];
    unsigned index = free_index;
    for (unsigned cursor = 0;
         cursor < sizeof observed_contexts / sizeof observed_contexts[0];
         cursor++) {
        if (observed_contexts[cursor].used &&
            observed_contexts[cursor].id == id) {
            index = cursor;
            break;
        }
        if (!observed_contexts[cursor].used && free_index ==
            sizeof observed_contexts / sizeof observed_contexts[0]) {
            free_index = cursor;
        }
    }
    if (index == sizeof observed_contexts / sizeof observed_contexts[0]) {
        index = free_index;
    }
    if (index == sizeof observed_contexts / sizeof observed_contexts[0]) {
        caller("srv", "ctxfull", why);
        return;
    }

    struct observer_context_state *state = &observed_contexts[index];
    const bool is_new = !state->used;
    const bool changed = !is_new &&
        (state->display_id != display_id ||
         state->display_mask != display_mask ||
         state->root != root ||
         state->root_sublayers != root_sublayers ||
         state->tree_nodes != tree_nodes ||
         state->contents_nodes != contents_nodes);
    if (!is_new && !changed) return;

    if (is_new) {
        memset(state, 0, sizeof *state);
        state->used = true;
        state->id = id;
        if (id != UINT32_MAX) {
            state->hosting_id =
                observer_u32_arg(server, "contextIdHostingContextId:", id, 0);
            state->client_port =
                observer_u32_arg(server, "clientPortOfContextId:", id, 0);
            state->task_name_port =
                (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", id, 0));
            if (state->task_name_port) {
                state->owner_status = pid_for_task(
                    (mach_port_name_t) state->task_name_port,
                    &state->owner_pid);
                if (state->owner_status == KERN_SUCCESS)
                    proc_name(state->owner_pid, state->owner_name,
                              (uint32_t) sizeof state->owner_name);
                mach_port_deallocate(
                    mach_task_self(), (mach_port_name_t) state->task_name_port);
            }
        }
    }
    state->display_id = display_id;
    state->display_mask = display_mask;
    state->root = root;
    state->root_sublayers = root_sublayers;
    state->tree_nodes = tree_nodes;
    state->contents_nodes = contents_nodes;

    char detail[220];
    snprintf(detail, sizeof detail,
             "%s state=%s ctx=0x%x display=0x%x mask=0x%x host=0x%x client=0x%x task=0x%x owner=%d/0x%x/%.20s root=0x%llx subs=%u nodes=%u contents=%u",
             why, is_new ? "new" : "changed", id, display_id, display_mask,
             state->hosting_id, state->client_port, state->task_name_port,
             state->owner_pid, state->owner_status,
             state->owner_name[0] ? state->owner_name : "-",
             (unsigned long long) root, root_sublayers, tree_nodes,
             contents_nodes);
    caller("srv", "ctxchange", detail);
}

static bool install_trace_instance_hook(Class cls, const char *name,
                                        IMP replacement, IMP *original)
{
    if (!cls || !original) return false;
    Method method = class_getInstanceMethod(cls, sel_registerName(name));
    if (!method) return false;
    *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
    return true;
}

static void trace_server_context_layer(id self, SEL selector, id layer)
{
    ((void (*)(id, SEL, id)) gServerContextSetLayer)(self, selector, layer);
    if (gServerContextLayerEvents >= 24) return;
    ++gServerContextLayerEvents;
    const uint32_t contextId = observer_u32(self, "contextId", UINT32_MAX);
    const uint32_t displayId = observer_u32(self, "displayId", UINT32_MAX);
    id contents = observer_object(layer, "contents");
    const unsigned long long sublayers = observer_u64(
        observer_object(layer, "sublayers"), "count", 0);
    char detail[220];
    snprintf(detail, sizeof detail,
             "ctx=0x%x display=0x%x layer=%s contents=%s sublayers=%llu owner=%d/%s",
             contextId, displayId,
             layer ? object_getClassName(layer) : "-",
             contents ? object_getClassName(contents) : "-", sublayers,
             getpid(), getprogname() ? getprogname() : "?");
    caller("srv", "event_context_layer", detail);
    /* H747H: cover-arrival gate on the RIGHT channel. H747E2/H747F/H747G proved
     * the secure context attaches via -setObject:forSlot:/context-layer events
     * (event_context_layer rows) and NEVER via the early pair's
     * event_layer_commit ctx set, so the H747G "5th committing ctx" gate cannot
     * fire (registered trigger miss). Here: first FOUR distinct context-layer
     * ids form the early set; any FIFTH distinct id opens the cover window once
     * (re-arms cls/surf), and each NEW-id attach walks the just-attached root
     * layer IN PLACE (walk3#1-8). Same-forwarded state, bounded, read-only. */
    {
        /* H747I CALIBRATION (H747G boot rows): cover does NOT arrive as a new
         * context id - it RE-ATTACHES an EARLY ctx with displayId 0x0 -> 0x1
         * (srv#1714 ctx=0x49340ed5 display=0x1 @2721.4s exactly at the swap
         * wave). The distinct-id gate therefore misses cover EVERY boot.
         * Corrected gate: any context-layer event with displayId==0x1 opens the
         * cover window once (re-arms cls/surf) and walks the attached root in
         * place (walk3 rows, per distinct (ctx,display) attach, cap 8). */
        static bool copened;
        static unsigned cw3;
        static uint32_t walked_ctx[8];
        static bool walked[8];
        unsigned slot=8;
        for (unsigned q=0;q<8;++q) if (walked_ctx[q]==contextId) {slot=q;break;}
        if (displayId==1u) {
            if (!copened) {
                copened=true; gH747ClsSeen=0; gH747SurfSeen=0; cw3=0;
                char gd[120];
                snprintf(gd, sizeof gd,
                    "opened ctx=0x%x display=0x%x lcls=%.20s",
                    contextId, displayId,
                    layer ? object_getClassName(layer) : "-");
                caller("h747","cover",gd);
            }
            if (slot==8 && cw3<8) { unsigned q=cw3; if(q<8){walked_ctx[q]=contextId; walked[q]=false;} slot=q; }
            if (slot<8 && !walked[slot] && copened && cw3<8) {
                walked[slot]=true; cw3++;
                unsigned vis=0, nwc=0;
                if (layer) dump_layer_tree(layer, 0, &vis, &nwc);
                char wd[110];
                snprintf(wd, sizeof wd,
                    "walk3#%u ctx=0x%x visited=%u contents=%u",
                    cw3, contextId, vis, nwc);
                caller("h747","walk",wd);
            }
        }
    }
}

static void trace_server_context_slot(id self, SEL selector, id object, NSUInteger slot)
{
    ((void (*)(id, SEL, id, NSUInteger)) gServerContextSetObjectForSlot)(
        self, selector, object, slot);
    if (gServerContextSlotEvents >= 24) return;
    ++gServerContextSlotEvents;
    const uint32_t contextId = observer_u32(self, "contextId", UINT32_MAX);
    const uint32_t displayId = observer_u32(self, "displayId", UINT32_MAX);
    id layer = observer_object(self, "layer");
    id contents = observer_object(layer, "contents");
    char detail[220];
    snprintf(detail, sizeof detail,
             "ctx=0x%x display=0x%x slot=%llu object=%s root=%s contents=%s owner=%d/%s",
             contextId, displayId, (unsigned long long) slot,
             object ? object_getClassName(object) : "-",
             layer ? object_getClassName(layer) : "-",
             contents ? object_getClassName(contents) : "-",
             getpid(), getprogname() ? getprogname() : "?");
    caller("srv", "event_context_slot", detail);
}

static void trace_server_context_commit_wait(id self, SEL selector,
                                             uint32_t commitId, double timeout)
{
    ((void (*)(id, SEL, uint32_t, double)) gServerContextWaitForCommitId)(
        self, selector, commitId, timeout);
    if (gServerContextCommitWaits >= 24) return;
    ++gServerContextCommitWaits;
    const uint32_t contextId = observer_u32(self, "contextId", UINT32_MAX);
    char detail[200];
    snprintf(detail, sizeof detail,
             "ctx=0x%x commit=0x%x timeout=%.3f owner=%d/%s",
             contextId, commitId, timeout, getpid(),
             getprogname() ? getprogname() : "?");
    caller("srv", "event_context_commit_wait", detail);
}

static void trace_server_layer_commit(id self, SEL selector, id layer)
{
    ((void (*)(id, SEL, id)) gServerLayerDidCommit)(self, selector, layer);
    if (gServerLayerCommitEvents >= 256) return;
    ++gServerLayerCommitEvents;
    id context = observer_object(self, "context");
    const uint32_t contextId = observer_u32(context, "contextId", UINT32_MAX);
    id contents = observer_object(self, "contents");
    id root = self;
    unsigned depth = 0;
    while (depth < 16) {
        id superlayer = observer_object(root, "superlayer");
        if (!superlayer) break;
        root = superlayer;
        ++depth;
    }
    id rootContents = observer_object(root, "contents");
    char detail[220];
    snprintf(detail, sizeof detail,
             "layer=%p class=%s depth=%u root=%p ctx=0x%x contents=%s rootContents=%s owner=%d/%s",
             (__bridge void *) self, object_getClassName(self), depth,
             (__bridge void *) root, contextId,
             contents ? object_getClassName(contents) : "-",
             rootContents ? object_getClassName(rootContents) : "-",
             getpid(), getprogname() ? getprogname() : "?");
    caller("srv", "event_layer_commit", detail);
    /* H747G: cover-window gate. The first FOUR distinct committing contexts are
     * the early/home set; the FIFTH distinct context is treated as the Cover /
     * display-commit window (H747E/F showed the global walk quota burning out on
     * the early two contexts ~30min before cover commits). On first sight of a
     * NEW context we re-arm the coverage anchors and walk THIS commit's root
     * layer tree in place (no dependence on later census dumps). Bounded. */
    {
        static uint32_t early[4];
        static unsigned early_n;
        static bool cover_opened;
        static unsigned cover_walks;
        bool seen=false;
        for (unsigned q=0;q<early_n;++q) if (early[q]==contextId) {seen=true;break;}
        if (!seen) {
            if (early_n<4) { early[early_n++]=contextId; }
            else if (!cover_opened) { cover_opened=true; gH747ClsSeen=0; gH747SurfSeen=0; gH747Walk2=0;
                char gd[96];
                snprintf(gd,sizeof gd,"opened ctx=0x%x depth=%u layer_cls=%.20s",
                    contextId, depth, object_getClassName(self));
                caller("h747","cover",gd); }
        }
        if (cover_opened && !seen && cover_walks < 8) {
            cover_walks++;
            unsigned vis=0, nwc=0;
            dump_layer_tree(root, 0, &vis, &nwc);
            char wd[120];
            snprintf(wd,sizeof wd,"walk2#%u ctx=0x%x visited=%u contents=%u",
                cover_walks, contextId, vis, nwc);
            caller("h747","walk",wd);
        }
    }
}

static void trace_server_display_surface(id self, SEL selector,
                                         id surface, id options)
{
    ((void (*)(id, SEL, id, id)) gServerDisplayPresentSurface)(
        self, selector, surface, options);
    if (gServerDisplaySurfaceEvents >= 16) return;
    ++gServerDisplaySurfaceEvents;
    const uint32_t displayId = observer_u32(self, "displayId", UINT32_MAX);
    char detail[200];
    snprintf(detail, sizeof detail,
             "display=0x%x surface=%s options=%s owner=%d/%s",
             displayId, surface ? object_getClassName(surface) : "-",
             options ? object_getClassName(options) : "-", getpid(),
             getprogname() ? getprogname() : "?");
    caller("srv", "event_display_surface", detail);
}


/* H733 (STATUS 461): compositor-trigger observation on the display class.
 * The presentSurface: hook has been installed since H716 and never reported a
 * call while commits were processed (H732, coverage proven by the srv#3
 * event_hooks lines). renderForTime: and addFramePresentationTimestamp: are
 * the frame markers the H732 method dump shows on CAWindowServerDisplay:
 * the first proves the server entered a display frame render, the second
 * proves it stamped a presented frame. Both forward unchanged first and are
 * only installed when the method encoding proves a double argument, so the
 * register layout cannot diverge. Bounded; read-only beyond the forward. */
static void h733_disp_line(const char *tag, double t, id self)
{
    if (gServerDispFrameEvents >= 24) {
        return;
    }
    ++gServerDispFrameEvents;
    union { double d; unsigned long long u; } cv;
    cv.d = t;
    char detail[160];
    snprintf(detail, sizeof detail,
             "%s t=%.4f u=0x%llx displayId=0x%x owner=%d/%s",
             tag, cv.d, cv.u, observer_u32(self, "displayId", UINT32_MAX),
             getpid(), getprogname() ? getprogname() : "?");
    caller("srv", "h733", detail);
}

static void trace_disp_render_time(id self, SEL selector, double t)
{
    ((void (*)(id, SEL, double)) gServerDisplayRenderForTime)(self, selector, t);
    h733_disp_line("renderForTime", t, self);
}

static void trace_disp_add_frame_ts(id self, SEL selector, double t)
{
    ((void (*)(id, SEL, double)) gServerDisplayAddFrameTs)(self, selector, t);
    h733_disp_line("addFrameTs", t, self);
}

/* H735g: enable-path timing probes (STATUS 496). The registration stall
 * narrows to "at the moment bb drives the display-enable path, is
 * [iomfb+0x248] still unbound, and does anything retry after it binds".
 * Three CAWindowServerDisplay ObjC entries are wrapped forward-first and
 * sample the §490-proven chain (impl -> disp -> iomfb, all bounded) on
 * entry and on return: powerStateDidChange: (the power/enable driver),
 * setBlanked: (the blank-state driver, pre-samples the blank byte that
 * the H735c gate row saw stuck at 1), setUpdateRequestCallback: (the
 * sole writer of the scheduler callback the H733/H734 census never
 * observed - a single row here settles whether bb ever wires it).
 * Encodings are recorded by the h735g-hooks line; a missing method is
 * a coverage statement. Capped, read-only besides the forward. */
static IMP gDispPowerChanged;
static IMP gDispSetBlanked;
static IMP gDispSetUpdCb;
static unsigned gPowerEvents;
static unsigned gBlankEvents;
static unsigned gUpdcbEvents;
static unsigned gUpdcbBlocks;

static void h735g_chain(id self, char *out, size_t cap, const char *stage)
{
    uintptr_t impl = 0, disp = 0, d = 0, p248 = 0, fb = 0;
    uint8_t b6bcd = 0xff, cb1 = 0xff;
    memcpy(&impl, (const char *)(__bridge void *)self + 8, sizeof impl);
    if (impl >= 0x10000 && (impl >> 40) < 0x200) {
        memcpy(&disp, (const char *)impl + 0x40, sizeof disp);
    }
    if (disp >= 0x10000 && (disp >> 40) < 0x200) {
        memcpy(&d, (const char *)disp + 0x60, sizeof d);
    }
    if (d >= 0x10000 && (d >> 40) < 0x200) {
        memcpy(&p248, (const char *)d + 0x248, sizeof p248);
        memcpy(&b6bcd, (const char *)d + 0x6bcd, sizeof b6bcd);
        memcpy(&fb, (const char *)d + 0x6378, sizeof fb);
        uintptr_t conn = 0;
        memcpy(&conn, (const char *)d + 0x290, sizeof conn);
        if (conn >= 0x10000 && (conn >> 40) < 0x200)
            memcpy(&cb1, (const char *)conn + 1, sizeof cb1);
    }
    snprintf(out, cap, "%s 248=%d 6bcd=%u cb1=%u fb=%d pid=%d", stage,
             p248 ? 1 : 0, (unsigned)b6bcd, (unsigned)cb1, fb ? 1 : 0,
             getpid());
}

static void trace_disp_power_changed(id self, SEL selector, void *arg)
{
    char pre[120], post[120];
    h735g_chain(self, pre, sizeof pre, "pre");
    ((void (*)(id, SEL, void *))gDispPowerChanged)(self, selector, arg);
    h735g_chain(self, post, sizeof post, "post");
    if (gPowerEvents >= 12) return;
    ++gPowerEvents;
    char detail[300];
    snprintf(detail, sizeof detail, "power n=%u %s %s", gPowerEvents, pre, post);
    caller("srv", "h735g", detail);
}

static void trace_disp_set_blank(id self, SEL selector, void *arg)
{
    char pre[120], post[120];
    h735g_chain(self, pre, sizeof pre, "pre");
    ((void (*)(id, SEL, void *))gDispSetBlanked)(self, selector, arg);
    h735g_chain(self, post, sizeof post, "post");
    if (gBlankEvents >= 12) return;
    ++gBlankEvents;
    int blankArg = (int)((uintptr_t)arg & 0xff);
    char detail[300];
    snprintf(detail, sizeof detail, "blank n=%u arg=%d %s %s", gBlankEvents,
             blankArg, pre, post);
    caller("srv", "h735g", detail);
}

static void trace_disp_set_updcb(id self, SEL selector, void *blk)
{
    ((void (*)(id, SEL, void *))gDispSetUpdCb)(self, selector, blk);
    if (gUpdcbEvents >= 8) return;
    ++gUpdcbEvents;
    ++gUpdcbBlocks;
    char detail[200];
    snprintf(detail, sizeof detail,
             "updcb n=%u blk=%d cls=%s owner=%d/%s", gUpdcbEvents,
             blk ? 1 : 0, blk ? object_getClassName((__bridge id)blk) : "-",
             getpid(), getprogname() ? getprogname() : "?");
    caller("srv", "h735g", detail);
}
/* H735j: decode one stub-island at a runtime address: br-x16 template
 * + adrp base, then either add (direct target) or ldr (GOT slot read).
 * Returns the raw target; *kind 1=direct 2=got. Same encoding the offline
 * dsc-work stubres.py validates. */
static uintptr_t h735j_decode(uintptr_t va, int *kind)
{
    *kind = 0;
    if (va < 0x1000 || (va >> 48) >= 0x200) return 0;
    const uint32_t *ins = (const uint32_t *)va;
    uint32_t i0 = ins[0], i1 = ins[1], i2 = ins[2];
    if ((i2 & 0xFFFFFC1FU) != 0xD61F0000U) return 0;
    if ((i0 & 0x9F00001FU) != 0x90000010U) return 0;
    unsigned immlo = (i0 >> 29) & 3U, immhi = (i0 >> 5) & 0x7FFFFU;
    long imm = (long)((immhi << 2) | immlo);
    if (imm & (1L << 20)) imm -= (1L << 21);
    uintptr_t page = (va & ~(uintptr_t)0xFFF) + ((uintptr_t)imm << 12);
    if ((i1 & 0xFFC003FFU) == 0x91000210U) {
        unsigned imm12 = (i1 >> 10) & 0xFFFU, sh = (i1 >> 22) & 1U;
        *kind = 1;
        return page + ((uintptr_t)imm12 << (sh ? 12 : 0));
    }
    if ((i1 & 0xFFC003FFU) == 0xF9400210U) {
        unsigned imm12 = (i1 >> 10) & 0xFFFU;
        uintptr_t slot = page + (uintptr_t)imm12 * 8U;
        if (slot < 0x1000 || (slot >> 48) >= 0x200) return 0;
        *kind = 2;
        return (uintptr_t)(*(const uint64_t *)slot);
    }
    return 0;
}
static void (*gLayerSetContents)(id, SEL, id);
static unsigned gSetContentsRows;
/* H747G: the verified moment any layer GETS content. CALayer + setContents:
 * are QuartzCore-verified (selector in __TEXT strings; class name printed by
 * every commit row). Forward first (behavior preserved), then bounded
 * observation: layer, value class, and when CF type is IOSurface the kernel
 * assigned ID + userland base for the dims/accept join. */
static void trace_layer_set_contents(id self, SEL selector, id contents)
{
    if (gLayerSetContents) gLayerSetContents(self, selector, contents);
    if (gSetContentsRows >= 24) return;
    ++gSetContentsRows;
    char cd[150];
    const CFTypeID tid = contents ? CFGetTypeID((CFTypeRef)contents) : 0;
    const CFTypeID sit = h747_iosurface_type_id();
    const bool is_surf = contents && sit && tid==sit;
    snprintf(cd, sizeof cd,
        "setc#%u layer=%p lcls=%.20s vcls=%.20s cfid=%lu id=%u base=%p",
        gSetContentsRows, (__bridge void *)self, object_getClassName(self),
        contents ? object_getClassName(contents) : "-",
        (unsigned long)tid,
        is_surf ? h747_iosurface_id_of(contents) : 0u,
        is_surf ? h747_iosurface_base_of(contents) : NULL);
    caller("h747","setc",cd);
}

static void install_server_ca_event_hooks(void)
{
    Class context = NSClassFromString(@"CAContext");
    Class layer = NSClassFromString(@"CALayer");
    Class display = NSClassFromString(@"CAWindowServerDisplay");
    const bool contextLayer = install_trace_instance_hook(
        context, "setLayer:", (IMP) trace_server_context_layer,
        &gServerContextSetLayer);
    const bool contextSlot = install_trace_instance_hook(
        context, "setObject:forSlot:", (IMP) trace_server_context_slot,
        &gServerContextSetObjectForSlot);
    const bool commitWait = install_trace_instance_hook(
        context, "waitForCommitId:timeout:", (IMP) trace_server_context_commit_wait,
        &gServerContextWaitForCommitId);
    const bool layerCommit = install_trace_instance_hook(
        layer, "_didCommitLayer:", (IMP) trace_server_layer_commit,
        &gServerLayerDidCommit);
    const bool displaySurface = install_trace_instance_hook(
        display, "presentSurface:withOptions:",
        (IMP) trace_server_display_surface, &gServerDisplayPresentSurface);
    const bool setContents = install_trace_instance_hook(
        objc_getClass("CALayer"), "setContents:",
        (IMP) trace_layer_set_contents, (IMP *)&gLayerSetContents);
    caller("srv", "event_h747g_hooks", setContents ? "setc=1" : "setc=0");
    /* H733: encoding-gated frame-marker hooks; an absent or non-double
     * signature is reported and left unhooked - the log line is the
     * coverage statement, not silence. */
    const char *encRt = "absent", *encTs = "absent";
    bool rtHooked = false, tsHooked = false;
    if (display) {
        Method mRt = class_getInstanceMethod(display, @selector(renderForTime:));
        Method mTs = class_getInstanceMethod(display,
            @selector(addFramePresentationTimestamp:));
        if (mRt) { encRt = method_getTypeEncoding(mRt); }
        if (mTs) { encTs = method_getTypeEncoding(mTs); }
        if (mRt && strstr(encRt, "d16")) {
            rtHooked = install_trace_instance_hook(display, "renderForTime:",
                (IMP) trace_disp_render_time, &gServerDisplayRenderForTime);
        }
        if (mTs && strstr(encTs, "d16")) {
            tsHooked = install_trace_instance_hook(display,
                "addFramePresentationTimestamp:",
                (IMP) trace_disp_add_frame_ts, &gServerDisplayAddFrameTs);
        }
    }
    const bool dispPower = install_trace_instance_hook(
        display, "powerStateDidChange:", (IMP) trace_disp_power_changed,
        &gDispPowerChanged);
    const bool dispBlank = install_trace_instance_hook(
        display, "setBlanked:", (IMP) trace_disp_set_blank,
        &gDispSetBlanked);
    const bool dispUpdcb = install_trace_instance_hook(
        display, "setUpdateRequestCallback:", (IMP) trace_disp_set_updcb,
        &gDispSetUpdCb);
    char hdetail[260];
    snprintf(hdetail, sizeof hdetail,
             "render enc=%.16s hooked=%d addTs enc=%.16s hooked=%d display=%d "
             "power=%d blank=%d updcb=%d",
             encRt, rtHooked ? 1 : 0, encTs, tsHooked ? 1 : 0, display ? 1 : 0,
             dispPower ? 1 : 0, dispBlank ? 1 : 0, dispUpdcb ? 1 : 0);
    caller("srv", "h733-enc", hdetail);
    char detail[180];
    snprintf(detail, sizeof detail,
             "contextLayer=%d contextSlot=%d commitWait=%d layerCommit=%d displaySurface=%d",
             contextLayer ? 1 : 0, contextSlot ? 1 : 0, commitWait ? 1 : 0,
             layerCommit ? 1 : 0, displaySurface ? 1 : 0);
    caller("srv", "event_hooks", detail);
}

/* H236ht: the headless decision is two Objective-C return values inside
 * backboardd (BKDisplayStartWindowServer 0x10003472c): +[CADisplay mainDisplay]
 * and -[CAWindowServer displayWithDisplayId:].  Static analysis proved that none
 * of the nine IOMobileFramebuffer selectors can change them; the list comes from
 * the render server over "com.apple.CARenderServer".  Asking QuartzCore from here
 * answers both open questions in one line: whether the bootstrap service exists,
 * and how many displays the server publishes. */
/* H641: the render server publishes no context list. What it does expose is three lookups keyed by
 * context id - clientPortOfContextId:, taskNamePortOfContextId:, contextIdHostingContextId: - plus
 * insecureProcessIds and the +[CAWindowServer context] class method. Before any of them can be
 * used to ask "does the server know the desktop context", each needs a control pair: a known valid
 * id must return a usable value and a known invalid id must not. A hit only proves this interface
 * can see that context; a miss does not prove the context was never registered. Read-only: it
 * never creates, binds, presents or mutates anything. */
static void census_server_context_table(const char *why, id server)
{
    static unsigned calls;
    if (!server || calls >= 16) {
        return;
    }
    ++calls;

    static const char *const lookups[] = {
        "clientPortOfContextId:", "taskNamePortOfContextId:", "contextIdHostingContextId:",
    };
    const unsigned lookupCount = (unsigned)(sizeof lookups / sizeof lookups[0]);
    char detail[220];

    /* The encodings come first because they decide how much the numbers below mean. A missing
     * selector, an object return and a scalar port name are three different situations, and the
     * existing owner lookup already assumes a scalar. */
    for (unsigned i = 0; i < lookupCount; ++i) {
        const Method m = observer_method(server, lookups[i]);
        const char *enc = m ? method_getTypeEncoding(m) : NULL;
        snprintf(detail, sizeof detail, "%s lookup=%s present=%d enc=%.20s", why, lookups[i],
                 m ? 1 : 0, enc ? enc : "-");
        caller("srvq", "encoding", detail);
    }

    /* Control A: ids this process can name, which the existing code already resolves to this
     * process's own task port. If even these do not resolve, the lookups are unusable. */
    Class ctxClass = NSClassFromString(@"CAContext");
    id all = ctxClass ? observer_object((id) ctxClass, "allContexts") : nil;
    const unsigned long long n = all ? observer_u64(all, "count", 0) : 0;
    /* H643: say the count out loud. In H641 the valid loop printed nothing at all, which looked
     * like a broken lookup but was really an empty list at bundle-load time. */
    snprintf(detail, sizeof detail, "%s allctx=%llu", why, n);
    caller("srvq", "count", detail);
    for (unsigned long long i = 0; all && i < n && i < 4; ++i) {
        id ctx = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(
            all, @selector(objectAtIndex:), i);
        const uint32_t cid = observer_u32(ctx, "contextId", UINT32_MAX);
        if (cid == UINT32_MAX) {
            continue;
        }
        const uint32_t client = observer_u32_arg(server, "clientPortOfContextId:", cid, 0);
        const uint32_t task = (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", cid, 0));
        const uint32_t host = observer_u32_arg(server, "contextIdHostingContextId:", cid, 0);
        int owner = -1;
        kern_return_t st = KERN_FAILURE;
        if (task) {
            st = pid_for_task((mach_port_name_t) task, &owner);
            mach_port_deallocate(mach_task_self(), (mach_port_name_t) task);
        }
        snprintf(detail, sizeof detail,
                 "%s valid[%llu] id=0x%x client=0x%x task=0x%x host=0x%x pid=%d st=0x%x",
                 why, i, cid, client, task, host, owner, (unsigned) st);
        caller("srvq", "valid", detail);

        /* H643: the adjacent ids decide what a zero means. If id+1 and id-1 also resolve, the
         * lookup is array or index based and no negative result from it is evidence of anything.
         * If they return zero while id itself resolves, the lookup is keyed by id and a zero for a
         * specific id starts to mean "this id is not in this table". */
        {
            const uint32_t next = cid + 1u;
            const uint32_t prev = cid - 1u;
            const uint32_t ntask =
                (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", next, 0));
            const uint32_t ptask =
                (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", prev, 0));
            snprintf(detail, sizeof detail,
                     "%s adjacent id=0x%x next=0x%x ntask=0x%x prev=0x%x ptask=0x%x",
                     why, cid, next, ntask, prev, ptask);
            caller("srvq", "adjacent", detail);
            if (ntask) {
                mach_port_deallocate(mach_task_self(), (mach_port_name_t) ntask);
            }
            if (ptask) {
                mach_port_deallocate(mach_task_self(), (mach_port_name_t) ptask);
            }
        }
    }

    /* Control B: an id that cannot exist. A non-zero port or a successful pid_for_task here would
     * mean the lookups return stale or uninitialised values and every negative result is void. */
    {
        const uint32_t bad = 0xdeadbeefu;
        const uint32_t client = observer_u32_arg(server, "clientPortOfContextId:", bad, 0);
        const uint32_t task = (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", bad, 0));
        const uint32_t host = observer_u32_arg(server, "contextIdHostingContextId:", bad, 0);
        int owner = -1;
        kern_return_t st = KERN_FAILURE;
        if (task) {
            st = pid_for_task((mach_port_name_t) task, &owner);
            mach_port_deallocate(mach_task_self(), (mach_port_name_t) task);
        }
        snprintf(detail, sizeof detail,
                 "%s invalid id=0x%x client=0x%x task=0x%x host=0x%x pid=%d st=0x%x",
                 why, bad, client, task, host, owner, (unsigned) st);
        caller("srvq", "invalid", detail);
    }

    /* H642: report the encodings of the two object-returning server selectors, but do not call
     * them. In H641 the census stopped immediately after printing the insecureProcessIds
     * encoding, and the process never reached the code after it, so the call itself is the
     * suspect. An encoding line still answers the question that matters here: whether the server
     * exposes a cross-process view at all. */
    {
        static const char *const objects[] = { "insecureProcessIds", "isSlotValid:" };
        for (unsigned i = 0; i < 2; ++i) {
            const Method m = observer_method(server, objects[i]);
            const char *enc = m ? method_getTypeEncoding(m) : NULL;
            snprintf(detail, sizeof detail, "%s object_only=%s present=%d enc=%.20s called=0",
                     why, objects[i], m ? 1 : 0, enc ? enc : "-");
            caller("srvq", "objectonly", detail);
        }
    }
}

/* H645: a bounded position probe on the render server's own display object.
 *
 * Why this can be an A2 candidate: contextIdAtPosition:excludingContextIds: is asked of the
 * display, and the display is the object the server routes client content to, so an id it returns
 * may belong to another process. The id itself is a scalar, so this probe creates no mach right
 * and has no return lifetime to manage. clientPortAtPosition: would return a port whose lifetime
 * in the caller is unestablished, so its encoding is reported and it is never called.
 *
 * What it cannot show on its own: the coordinate space is not stated anywhere in the ABI. The
 * display reports bounds 1080x1920 while the desktop layer is 360x640 at scale 3, so a miss could
 * simply mean the sampled points are outside the space the selector expects. Positions are therefore
 * chosen to sit inside both interpretations, the call count is capped, and the exclusion list is
 * used to iterate at a position rather than scanning a grid. A result that yields only ids already
 * known to belong to this process, or yields nothing, says the sampled positions did not hit; it
 * does not establish the scope of the interface and does not say an external context is
 * unregistered. */
/* Both helpers are defined further down with the rest of the accelerator path. */
static bool connectAccelerator(void);
static uint32_t abi_call_rc(uint32_t method, const void *input, size_t inputSize, void *output,
                            size_t outputSize);

/* H648: ask the render server about the id the desktop process published.
 *
 * SpringBoard puts its own context id into the kernel through SetMetadata, and GetMetadata now
 * reads it back. That turns the cross-process question into one bounded query on the interface
 * that was calibrated in H643: if taskNamePortOfContextId: resolves that id to a pid other than
 * this one, the lookup does reach across processes and A2 is satisfied. If it returns zero, the
 * only honest reading is that this interface does not carry that id, and it still does not say
 * the context was never registered, because the publishing side and the registration side are
 * different tables.
 *
 * The stored handle is the SetMetadata call count, so a reader can tell whether the desktop
 * process published anything at all in this boot. */
/* H662: the class inventory collected in probe_display_frame.  That function reports on plugin
 * log lines, which have not been collectable in H658 through H661, so the numbers are kept here
 * and published from a connection whose reporting line does arrive. */
/* H660: the desktop context id last read from the published metadata, kept so the
 * backboardd summary can be published without destroying the field the A2 query parses. */
static uint64_t gPublishedDesktopId;
static unsigned gPublishToken;
/* H669: the two samples reported on one srvpub line.  q* comes from the Q path where the
 * connection is proven and the desktop id is known; e* is taken in memory only from the
 * constructor-time block, which has no usable output channel that early. */
static int gQInventoryRan;
static int gQInventoryList;
static unsigned gQInventoryTotal;
static unsigned gQInventoryMatched;
static int gEInventoryRan;
static int gEInventoryList;
static unsigned gEInventoryTotal;
static unsigned gEInventoryMatched;


/* H662: publish the backboardd summary with one wrapper, not two.
 *
 * H660 and H661 built a struct that already carried magic and method and then passed it to
 * abi_call_rc, which adds that header itself. The kernel reads the metadata at input + 2, so it
 * landed on the inner header: the inner magic and method became the handle, and the zero handle
 * became bytes = 0, so every publish stored an empty string. H661 left three empty
 * "NATIVE_A540_ABI: report" lines before SpringBoard republished, which is the trace of that.
 *
 * Set and Get run back to back on this same connection and both return codes, the stored call
 * count, the length and the read-back text go on one srvpub line. A read-back showing sb is not
 * by itself a rejection, because SpringBoard writes the same single slot. */
/* H669: a bounded class-list sample that only returns results.
 *
 * H668 proved the Q path can Set and Get, but the published counts read H0/0, which cannot yet
 * tell never-sampled from genuinely-zero.  Sampling therefore runs once from the Q path, where
 * the connection is known good and this boot's desktop context id is already read, and reports
 * ran/list/total/matched separately so the four states stay distinguishable.  It prints nothing
 * itself; the existing srvpub round-trip line carries the numbers. */
static void sample_class_inventory(unsigned *total, unsigned *matched, int *listPresent)
{
    unsigned classCount = 0;
    Class *classList = objc_copyClassList(&classCount);
    *listPresent = classList ? 1 : 0;
    unsigned hits = 0;
    for (unsigned index = 0; classList && index < classCount; ++index) {
        const char *name = class_getName(classList[index]);
        if (name && (strstr(name, "Host") || strstr(name, "RenderServer"))) {
            ++hits;
        }
    }
    free(classList);
    *total = classCount;
    *matched = hits;
}

static void publish_backboardd_summary(const char *stage)
{
    /* H665: open the tunnel first.  H664 moved this call out of
     * query_published_desktop_context, which had already connected, into the class
     * inventory, where nothing had. */
    if (!connectAccelerator()) {
        char abort[160];
        snprintf(abort, sizeof abort, "st=%.1s abort=no-connection pid=%d", stage, getpid());
        caller("srvpub", "roundtrip", abort);
        return;
    }
    NativeAdrenoAbiMetadata meta;
    memset(&meta, 0, sizeof meta);
    /* H666: a per-process token makes the written text unique, so a read-back that differs
     * is a concurrent overwrite and is recorded as that rather than as a rejection.  The
     * stage names the call site, and the counts stay with the process that produced them.
     * One Set followed immediately by one Get on this same connection, reported on the
     * srvpub line, replaces the H666 idea of writing twice and sampling the heartbeat. */
    const unsigned token = ++gPublishToken;
    const int length = gPublishedDesktopId
        ? snprintf(meta.text, sizeof meta.text, "bb %.1s %.10s/%d H%u/%u id=0x%x t=%u",
                   stage, getprogname() ? getprogname() : "?", getpid(),
                   gQInventoryMatched, gQInventoryTotal,
                   (unsigned) gPublishedDesktopId, token)
        : snprintf(meta.text, sizeof meta.text, "bb %.1s %.10s/%d H%u/%u t=%u",
                   stage, getprogname() ? getprogname() : "?", getpid(),
                   gQInventoryMatched, gQInventoryTotal, token);
    if (length <= 0 || (size_t) length >= sizeof meta.text) {
        /* H667: this was the only silent path left in the publisher. */
        char abort[160];
        snprintf(abort, sizeof abort, "st=%.1s abort=format len=%d pid=%d", stage, length, getpid());
        caller("srvpub", "roundtrip", abort);
        return;
    }
    meta.bytes = (uint32_t) length;
    const uint32_t setStatus = abi_call_rc(NativeAdrenoMethodSetMetadata, &meta, sizeof meta,
                                           NULL, 0);

    NativeAdrenoAbiMetadata readBack;
    memset(&readBack, 0, sizeof readBack);
    const uint32_t getStatus = abi_call_rc(NativeAdrenoMethodGetMetadata, NULL, 0,
                                           &readBack, sizeof readBack);
    readBack.text[sizeof readBack.text - 1] = 0;
    /* same=1 means the slot still holds exactly what this call wrote.  same=0 with
     * get=0x0 means somebody else wrote it afterwards: a coverage limit, not a refusal. */
    const int same = getStatus == KERN_SUCCESS && readBack.bytes == (uint32_t) length &&
                     memcmp(readBack.text, meta.text, (size_t) length) == 0;
    char detail[220];
    snprintf(detail, sizeof detail,
             "st=%.1s set=0x%x get=0x%x count=%llu setBytes=%u got=%u same=%d pid=%d q=%d/%d/%u/%u e=%d/%d/%u/%u want=%.24s",
             stage, (unsigned) setStatus, (unsigned) getStatus,
             (unsigned long long) readBack.handle, (unsigned) meta.bytes,
             (unsigned) readBack.bytes, same, getpid(),
             gQInventoryRan, gQInventoryList, gQInventoryTotal, gQInventoryMatched,
             gEInventoryRan, gEInventoryList, gEInventoryTotal, gEInventoryMatched,
             meta.text);
    caller("srvpub", "roundtrip", detail);
}


static void query_published_desktop_context(const char *why, id server)
{
    static unsigned calls;
    if (!server || calls >= 96) {
        return;
    }
    ++calls;

    char detail[220];
    struct {
        uint64_t handle;
        uint32_t bytes;
        uint32_t reserved;
        char text[64];
    } meta;
    memset(&meta, 0, sizeof meta);
    if (!connectAccelerator()) {
        snprintf(detail, sizeof detail, "%s read accelerator-open-failed", why);
        caller("srvpub", "abort", detail);
        return;
    }
    const uint32_t status = abi_call_rc(10 /* NativeAdrenoMethodGetMetadata */, NULL, 0,
                                        &meta, sizeof meta);
    meta.text[63] = 0;
    snprintf(detail, sizeof detail, "%s read st=0x%x handle=%llu bytes=%u text=%.40s",
             why, (unsigned) status, (unsigned long long) meta.handle, (unsigned) meta.bytes,
             meta.text);
    caller("srvpub", "read", detail);
    if (status != KERN_SUCCESS || meta.bytes == 0) {
        return;
    }

    /* H652: the published text is a cumulative summary now, "sb n=.. d1=.. lc=.. ct=.. id=0x..",
     * because SpringBoard creates several contexts and publishing only the first one could not say
     * which of them mattered. This is a pipeline dependency of that change, not a second variable:
     * without it the reader would silently fail to parse every round. */
    unsigned long long published = 0;
    const char *idField = strstr(meta.text, "id=0x");
    if (!idField || sscanf(idField, "id=0x%llx", &published) != 1 || published == 0) {
        snprintf(detail, sizeof detail, "%s parse-failed text=%.40s", why, meta.text);
        caller("srvpub", "parse", detail);
        return;
    }
    gPublishedDesktopId = published;
    /* H668: publish from here, the path H662 proved collectable.  H664 moved the call
     * into the class inventory, which runs from the bundle constructor before the
     * accelerator connection exists, so its three passes were spent on output that
     * could not be delivered and the gate then closed for good. */
    if (!gQInventoryRan) {
        gQInventoryRan = 1;
        sample_class_inventory(&gQInventoryTotal, &gQInventoryMatched, &gQInventoryList);
    }
    publish_backboardd_summary("Q");
    const uint32_t cid = (uint32_t) published;
    /* H662: publish once per boot, right after the desktop context id is known, so the text
     * keeps the id= field that this same query has to parse. */

    const uint32_t client = observer_u32_arg(server, "clientPortOfContextId:", cid, 0);
    const uint32_t task = (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", cid, 0));
    const uint32_t host = observer_u32_arg(server, "contextIdHostingContextId:", cid, 0);
    int owner = -1;
    kern_return_t pidStatus = KERN_FAILURE;
    if (task) {
        pidStatus = pid_for_task((mach_port_name_t) task, &owner);
        mach_port_deallocate(mach_task_self(), (mach_port_name_t) task);
    }
    snprintf(detail, sizeof detail,
             "%s published id=0x%x client=0x%x task=0x%x host=0x%x pid=%d st=0x%x",
             why, cid, client, task, host, owner, (unsigned) pidStatus);
    caller("srvpub", "query", detail);

    /* H651: the server-side view of that same context.

     * The complete CAWindowServerDisplay selector list from H650 (243 names, filter=off) has no
     * attach/addContext/host entry at all, only clones and notification registration, so
     * "mounted on the display" is not something the display exposes directly. What the display
     * does have is a displayId, and CAContext objects have one too. +[CAContext contextWithId:]
     * was listed in H647 and is the way to reach the server's own object for an id that belongs
     * to another process, so this reads its displayId, its layer, and whether that layer carries
     * contents or sublayers. Compared against the display's own displayId that is a direct
     * statement about whether the desktop context is pointed at this display at all.

     * The class method is only called when its encoding says scalar-in object-out, so a
     * differently shaped +contextWithId: is reported rather than invoked. */
    {
        Class ctxClass = NSClassFromString(@"CAContext");
        const SEL byId = sel_getUid("contextWithId:");
        const Method cm = ctxClass ? class_getClassMethod(ctxClass, byId) : NULL;
        const char *enc = cm ? method_getTypeEncoding(cm) : NULL;
        snprintf(detail, sizeof detail, "%s byid present=%d enc=%.24s", why, cm ? 1 : 0,
                 enc ? enc : "-");
        caller("srvpub", "byid", detail);
        if (cm && enc && enc[0] == '@' && strchr(enc, 'I')) {
            id ctx = nil;
            @try {
                ctx = ((id (*)(Class, SEL, uint32_t)) objc_msgSend)(ctxClass, byId, cid);
            } @catch (id ignored) { ctx = nil; }
            const uint32_t gotId = observer_u32(ctx, "contextId", UINT32_MAX);
            const uint32_t ctxDisplay = observer_u32(ctx, "displayId", UINT32_MAX);
            id layer = observer_object(ctx, "layer");
            id contents = observer_object(layer, "contents");
            const unsigned long long subs = observer_u64(observer_object(layer, "sublayers"), "count", 0);
            snprintf(detail, sizeof detail,
                     "%s byid obj=%d cls=%.20s id=0x%x displayId=0x%x layer=%s contents=%s subs=%llu",
                     why, ctx ? 1 : 0, ctx ? object_getClassName(ctx) : "-", gotId, ctxDisplay,
                     layer ? object_getClassName(layer) : "-",
                     contents ? object_getClassName(contents) : "-", subs);
            caller("srvpub", "serverview", detail);
        }
    }

    /* The same adjacent control as the census, so a non-zero here cannot be an index artefact. */
    const uint32_t ntask = (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", cid + 1u, 0));
    const uint32_t ptask = (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", cid - 1u, 0));
    snprintf(detail, sizeof detail, "%s adjacent id=0x%x ntask=0x%x ptask=0x%x",
             why, cid, ntask, ptask);
    caller("srvpub", "adjacent", detail);
    if (ntask) {
        mach_port_deallocate(mach_task_self(), (mach_port_name_t) ntask);
    }
    if (ptask) {
        mach_port_deallocate(mach_task_self(), (mach_port_name_t) ptask);
    }
}

static void probe_display_context_positions(const char *why, id server)
{
    static unsigned rounds;
    if (!server || rounds >= 96) {
        return;
    }
    ++rounds;

    /* H648: the published-id query runs on the same repeating schedule, so its newest reading is
     * always inside the ring retention window, which is what H646 lacked. */
    query_published_desktop_context(why, server);

    char detail[220];
    id displays = observer_object(server, "displays");
    const unsigned long long count = displays ? observer_u64(displays, "count", 0) : 0;
    if (!count) {
        snprintf(detail, sizeof detail, "%s no-displays", why);
        caller("srvpos", "abort", detail);
        return;
    }
    id display = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(
        displays, @selector(objectAtIndex:), 0ULL);
    if (!display) {
        snprintf(detail, sizeof detail, "%s display-nil", why);
        caller("srvpos", "abort", detail);
        return;
    }

    /* ABI first. The coordinate argument must arrive as a struct and the exclusion argument as an
     * object, and the return must be scalar. Anything else and the call is not attempted. */
    const char *enc = observer_encoding(display, "contextIdAtPosition:excludingContextIds:");
    const bool shape = enc && strchr("IQilq", enc[0]) && strchr(enc, '{') && strchr(enc, '@');
    snprintf(detail, sizeof detail,
             "%s abi enc=%.40s usable=%d bounds=%.0fx%.0f", why, enc ? enc : "-", shape ? 1 : 0,
             observer_rect(display, "bounds", CGRectMake(0, 0, 0, 0)).size.width,
             observer_rect(display, "bounds", CGRectMake(0, 0, 0, 0)).size.height);
    caller("srvpos", "abi", detail);
    if (!shape) {
        return;
    }
    const char *portEnc = observer_encoding(display, "clientPortAtPosition:");
    snprintf(detail, sizeof detail, "%s port_encoding enc=%.40s called=0", why,
             portEnc ? portEnc : "-");
    caller("srvpos", "port", detail);

    /* Four positions: the top-left corner and three points that lie inside the display bounds
     * under both the pixel reading and the point reading. */
    static const CGFloat xs[] = { 1.0, 540.0, 180.0, 540.0 };
    static const CGFloat ys[] = { 1.0, 960.0, 320.0, 60.0 };
    NSMutableArray *excluded = [NSMutableArray array];
    for (unsigned p = 0; p < 4; ++p) {
        const CGPoint point = CGPointMake(xs[p], ys[p]);
        for (unsigned step = 0; step < 4 && [excluded count] < 8; ++step) {
            uint32_t cid = 0;
            @try {
                cid = (uint32_t) ((unsigned long long (*)(id, SEL, CGPoint, id)) objc_msgSend)(
                    display, sel_getUid("contextIdAtPosition:excludingContextIds:"),
                    point, excluded);
            } @catch (id ignored) {
                snprintf(detail, sizeof detail, "%s pos(%.0f,%.0f) step=%u threw=1", why,
                         point.x, point.y, step);
                caller("srvpos", "throw", detail);
                break;
            }
            snprintf(detail, sizeof detail, "%s pos(%.0f,%.0f) step=%u excluded=%lu id=0x%x",
                     why, point.x, point.y, step, (unsigned long) [excluded count], cid);
            caller("srvpos", "found", detail);
            if (cid == 0 || cid == UINT32_MAX) {
                break;
            }
            [excluded addObject:@(cid)];
            /* Same lookup interface that was calibrated in H643, so the owner is read the same way
             * and the local/adjacent/invalid controls stay comparable. */
            const uint32_t task =
                (observer_taskname_disabled ? 0u : observer_u32_arg(server, "taskNamePortOfContextId:", cid, 0));
            int owner = -1;
            kern_return_t st = KERN_FAILURE;
            if (task) {
                st = pid_for_task((mach_port_name_t) task, &owner);
                mach_port_deallocate(mach_task_self(), (mach_port_name_t) task);
            }
            snprintf(detail, sizeof detail, "%s owner id=0x%x task=0x%x pid=%d st=0x%x",
                     why, cid, task, owner, (unsigned) st);
            caller("srvpos", "owner", detail);
        }
    }
}

static void probe_displays(const char *why)
{
    mach_port_t service = MACH_PORT_NULL, bootstrap = MACH_PORT_NULL;
    kern_return_t lookup = task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap);
    if (lookup == KERN_SUCCESS) lookup = bootstrap_look_up(bootstrap, "com.apple.CARenderServer", &service);
    const unsigned portNumber = (unsigned) service;
    if (service != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), service);
    Class displayClass = NSClassFromString(@"CADisplay");
    Class serverClass = NSClassFromString(@"CAWindowServer");
    id mainDisplay = nil, displayList = nil, server = nil;
    unsigned long long displayCount = 0, serverCount = 0;
    const char *failure = NULL;
    @try {
        if (displayClass) {
            mainDisplay = ((id (*)(id, SEL)) objc_msgSend)(displayClass, @selector(mainDisplay));
            displayList = ((id (*)(id, SEL)) objc_msgSend)(displayClass, @selector(displays));
            if (displayList) displayCount = ((unsigned long long (*)(id, SEL)) objc_msgSend)(displayList, @selector(count));
        }
        if (serverClass) {
            server = ((id (*)(id, SEL)) objc_msgSend)(serverClass, @selector(serverIfRunning));
            if (server) {
                id list = ((id (*)(id, SEL)) objc_msgSend)(server, @selector(displays));
                if (list) serverCount = ((unsigned long long (*)(id, SEL)) objc_msgSend)(list, @selector(count));
            }
        }
    } @catch (id exception) {
        failure = "exception";
    }
    char detail[180];
    snprintf(detail, sizeof detail, "%s class=%d main=%d list=%llu server=%llu port=0x%x kr=0x%x%s",
             why, displayClass ? 1 : 0, mainDisplay ? 1 : 0, displayCount, serverCount,
             portNumber, (unsigned) lookup, failure ? failure : "");
    caller("ca", "probe", detail);
    /* H236hu: which displays the server publishes, by name.  mainDisplay is the
     * one called "LCD" (QuartzCore query_displays), so the names say whether the
     * panel really is in the list or only the external/TV entries are. */
    /* H236id: the reference port's SpringBoard aborted in FBSDisplayMode validation with
     * preferredScale == 0 while the hardware is 1080x1920, so the mode numbers our display publishes
     * are a prime suspect here too.  KVC keeps this readable whatever the private classes are. */
    if (!failure && displayList && displayCount) {
        @try {
            id entry = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(displayList, @selector(objectAtIndex:), 0ULL);
            static const char *const displayNames[] = {
                "displayId", "bounds", "nativeSize", "pointScale", "currentMode", "name", "deviceName"
            };
            dump_observer_encodings("CADisplay", entry, displayNames,
                                    (unsigned) (sizeof displayNames / sizeof displayNames[0]));
            id mode = nil;
            if (observer_is_object(entry, "currentMode")) mode = observer_object(entry, "currentMode");
            if (!mode) { caller("ca", "mode", "no-mode-object"); }
            else {
                static const char *const modeNames[] = {
                    "width", "height", "refreshRate", "preferredScale", "bitDepth",
                    "pixelAspectRatio", "pixelWidth", "pixelHeight"
                };
                dump_observer_encodings("CADisplayMode", mode, modeNames,
                                        (unsigned) (sizeof modeNames / sizeof modeNames[0]));
                const unsigned long long width = observer_u64(mode, "width", UINT64_MAX);
                const unsigned long long height = observer_u64(mode, "height", UINT64_MAX);
                const double hz = observer_double(mode, "refreshRate", -1.0);
                const uint32_t preferredScale = observer_u32(mode, "preferredScale", UINT32_MAX);
                snprintf(detail, sizeof detail,
                         "mode width=%llu height=%llu hz=%.3f preferredScale=%u pixelWidth=%s pixelHeight=%s",
                         width, height, hz, preferredScale,
                         observer_encoding(mode, "pixelWidth") ? "present" : "UNSUPPORTED",
                         observer_encoding(mode, "pixelHeight") ? "present" : "UNSUPPORTED");
                caller("ca", "mode", detail);
            }
        } @catch (NSException *exception) {
            snprintf(detail, sizeof detail, "exception %.100s: %.60s",
                     exception.name ? [exception.name UTF8String] : "?",
                     exception.reason ? [exception.reason UTF8String] : "?");
            caller("ca", "mode", detail);
        }
        /* H236ih: ask only what is safe to ask.  MobileGestalt is not usable from this process: a C-string
         * key segfaults, a CFString key blocks the calling thread forever, so scale comes from QuartzCore
         * alone and the driver's published properties are read through IOKit. */
        @try {
            id entry = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(displayList, @selector(objectAtIndex:), 0ULL);
            const uint32_t pointScale = observer_u32(entry, "pointScale", UINT32_MAX);
            const uint32_t displayId = observer_u32(entry, "displayId", UINT32_MAX);
            const char *pointEncoding = observer_encoding(entry, "pointScale");
            snprintf(detail, sizeof detail, "displayId=0x%x pointScale=%u type=%s",
                     displayId, pointScale, pointEncoding ? pointEncoding : "UNSUPPORTED");
            caller("ca", "scale", detail);
        } @catch (id ignored) { caller("ca", "scale", "exception"); }
        /* H236ih: whether the display driver published a default framebuffer surface.  A surface is what
         * gives the compositor something to draw into.  H417 no longer treats an
         * unsupported pixelWidth selector as a zero-valued mode property.
         * Reading the service's properties needs no driver call and no kernel change. */
        @try {
            io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NativeLegacyDisplay"));
            if (!service) { caller("ca", "props", "no-service"); }
            else {
                CFMutableDictionaryRef properties = NULL;
                if (IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) != KERN_SUCCESS || !properties) {
                    caller("ca", "props", "no-properties");
                } else {
                    NSDictionary *values = (__bridge_transfer NSDictionary *) properties;
                    const bool surface = values[@"default_fb_surface"] != nil;
                    NSString *names = [[values.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","];
                    snprintf(detail, sizeof detail, "n=%llu surface=%d keys=%.120s",
                             (unsigned long long) values.count, surface ? 1 : 0, names ? [names UTF8String] : "");
                    caller("ca", "props", detail);
                }
                IOObjectRelease(service);
            }
        } @catch (id ignored) { caller("ca", "props", "exception"); }
    }
    /* H236ic: +[CADisplay displays] answers with CADisplay objects (client side); the window-server
     * side objects are -[CAWindowServer displays], and the client/context counters live there. */
    if (!failure && server) {
        @try {
            id serverList = ((id (*)(id, SEL)) objc_msgSend)(server, @selector(displays));
            id displayed = serverList ? ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(serverList, @selector(objectAtIndex:), 0ULL) : nil;
            if (displayed) {
                NSString *counters = nil;
                for (NSString *selectorName in @[@"contexts", @"contextIds", @"clients"]) {
                    if (observer_is_object(displayed, [selectorName UTF8String])) {
                        id value = observer_object(displayed, [selectorName UTF8String]);
                        unsigned long long n = 0;
                        if (value && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(value, @selector(respondsToSelector:), @selector(count)))
                            n = ((unsigned long long (*)(id, SEL)) objc_msgSend)(value, @selector(count));
                        counters = [NSString stringWithFormat:@"%@ %@=%llu", counters ?: @"", selectorName, n];
                    }
                }
                const char *stateEncoding = observer_encoding(displayed, "currentState");
                const uint32_t state = observer_u32(displayed, "currentState", UINT32_MAX);
                snprintf(detail, sizeof detail, "server%s state=%u stateType=%s",
                         counters ? [counters UTF8String] : " none", state,
                         stateEncoding ? stateEncoding : "UNSUPPORTED");
                caller("ca", "clients", detail);
            }
        } @catch (id ignored) { caller("ca", "clients", "exception"); }
    }
    if (!failure && displayList) {
        const unsigned long long shown = displayCount < 6 ? displayCount : 6;
        for (unsigned long long index = 0; index < shown; ++index) {
            id item = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(displayList, @selector(objectAtIndex:), index);
            if (!item) continue;
            NSString *displayName = observer_object(item, "name");
            NSString *deviceName = observer_object(item, "deviceName");
            const CGRect bounds = observer_rect(item, "bounds", CGRectMake(0, 0, 0, 0));
            const uint32_t displayId = observer_u32(item, "displayId", UINT32_MAX);
            const uint32_t pointScale = observer_u32(item, "pointScale", UINT32_MAX);
            snprintf(detail, sizeof detail, "list[%llu] id=0x%x name=%s device=%s bounds=%.0fx%.0f scale=%u",
                     index, displayId, displayName ? [displayName UTF8String] : "nil",
                     deviceName ? [deviceName UTF8String] : "nil",
                     bounds.size.width, bounds.size.height, pointScale);
            caller("ca", "display", detail);
        }
    }
}

/* H236ic: SpringBoard's stderr goes nowhere we can see (it is a launchd job, not a tty), but the
 * unified log keeps it and OSLogStore reads that back from any process.  This is the only way to
 * learn where a relaunched SpringBoard stops without touching the kernel. */
__attribute__((unused))
static void read_springboard_log(void)
{
    static bool once;
    if (once) return;
    once = true;
    @try {
        dlopen("/System/Library/Frameworks/OSLog.framework/OSLog", RTLD_NOW);
        Class storeClass = NSClassFromString(@"OSLogStore");
        if (!storeClass) { caller("sblog", "oslog", "no-class"); return; }
        NSError *error = nil;
        /* This OS only carries +storeWithScope:error: (scope 0 = the system store, 1 = this process);
         * the macOS-only +localStoreAndReturnError: is absent, which is what the first attempt hit. */
        id store = nil;
        SEL factory = NSSelectorFromString(@"storeWithScope:error:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(storeClass, @selector(respondsToSelector:), factory))
            store = ((id (*)(id, SEL, long long, NSError **)) objc_msgSend)(storeClass, factory, 0LL, &error);
        if (!store) { caller("sblog", "oslog", "no-store"); return; }
        NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-420];
        id position = ((id (*)(id, SEL, id)) objc_msgSend)(store, NSSelectorFromString(@"positionWithDate:"), since);
        NSPredicate *predicate = [NSPredicate predicateWithFormat:@"process == %@", @"SpringBoard"];
        id entries = ((id (*)(id, SEL, unsigned long long, id, id, NSError **)) objc_msgSend)(store,
            NSSelectorFromString(@"entriesEnumeratorWithOptions:position:predicate:error:"), 0ULL, position, predicate, &error);
        if (!entries) {
            char why[184];
            snprintf(why, sizeof why, "no-enumerator %.140s",
                     error ? [[error localizedDescription] UTF8String] : "no-error");
            caller("sblog", "oslog", why);
            return;
        }
        char text[184];
        unsigned long long shown = 0, total = 0;
        for (id entry = ((id (*)(id, SEL)) objc_msgSend)(entries, @selector(nextObject)); entry && shown < 48;
             entry = ((id (*)(id, SEL)) objc_msgSend)(entries, @selector(nextObject))) {
            ++total;
            SEL composed = NSSelectorFromString(@"composedMessage");
            if (!((BOOL (*)(id, SEL, SEL)) objc_msgSend)(entry, @selector(respondsToSelector:), composed)) continue;
            NSString *message = ((id (*)(id, SEL)) objc_msgSend)(entry, composed);
            if (!message) continue;
            const char *utf8 = [message UTF8String];
            if (!utf8) continue;
            snprintf(text, sizeof text, "%.150s", utf8);
            caller("sblog", "sb", text);

        }
        snprintf(text, sizeof text, "total=%llu shown=%llu", total, shown);
        caller("sblog", "oslog", text);
    } @catch (NSException *exception) {
        char text[184];
        snprintf(text, sizeof text, "exception %s: %.120s",
                 exception.name ? [exception.name UTF8String] : "?",
                 exception.reason ? [exception.reason UTF8String] : "?");
        caller("sblog", "oslog", text);
    }
}

/* H236ii: MobileGestalt cannot be called from this process (a C-string key segfaults, a CFString key
 * blocks the thread), but its persistent cache is an ordinary file on the Data volume and root can read
 * it.  The reference port found that a cached screen record with scale 0 keeps both the mode's
 * preferredScale and the primary display's pointScale at 0 even after the device tree says 3, so the
 * question "what does MG believe" is answered by looking at the file, not by calling MG. */
static void __attribute__((unused)) probe_gestalt_cache(void)
{
    static bool once;
    if (once) return;
    once = true;
    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray *paths = @[
        @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache",
        @"/private/var/db/com.apple.mobilegestalt.plist",
        @"/private/var/mobile/Library/Preferences/com.apple.MobileGestalt.plist",
        @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches",
    ];
    char detail[184];
    for (NSString *path in paths) {
        const char *shown = [path.lastPathComponent UTF8String];
        BOOL directory = NO;
        if (![manager fileExistsAtPath:path isDirectory:&directory]) {
            snprintf(detail, sizeof detail, "absent %.140s", [path UTF8String]);
            caller("mgcache", shown ? shown : "?", detail);
            continue;
        }
        if (directory) {
            NSArray *items = [manager contentsOfDirectoryAtPath:path error:nil];
            NSString *list = items ? [items componentsJoinedByString:@","] : @"?";
            snprintf(detail, sizeof detail, "dir n=%llu %.120s", (unsigned long long) items.count,
                     list ? [list UTF8String] : "");
            caller("mgcache", shown ? shown : "?", detail);
            for (NSString *item in items ?: @[]) {
                NSString *child = [path stringByAppendingPathComponent:item];
                NSDictionary *attributes = [manager attributesOfItemAtPath:child error:nil];
                if (!attributes) continue;
                snprintf(detail, sizeof detail, "item %s %.100s bytes=%llu",
                         [[attributes fileType] UTF8String] ?: "?", [item UTF8String],
                         (unsigned long long) [attributes fileSize]);
                caller("mgcache", shown ? shown : "?", detail);
            }
        } else {
            NSDictionary *attributes = [manager attributesOfItemAtPath:path error:nil];
            snprintf(detail, sizeof detail, "file bytes=%llu", (unsigned long long) [attributes fileSize]);
            caller("mgcache", shown ? shown : "?", detail);
        }
    }
}

/* H236ip: SpringBoard's only abnormal wait is a synchronous Mach reply (mach_msg2_trap, §45.77) and
 * no daemon shows an abnormal kernel wait (§45.80), so the question is whether the service it is
 * calling is registered at all.  A missing bootstrap name answers that without touching the kernel:
 * BOOTSTRAP_UNKNOWN_SERVICE (0x44e) means the name was never registered in this namespace. */
static void __attribute__((unused)) probe_services(void)
{
    static bool once;
    if (once) return;
    once = true;
    static const char *const names[] = {
        "com.apple.runningboard",
        "com.apple.lsd.xpc",
        "com.apple.lsd.open",
        "com.apple.lsd.installation",
        "com.apple.lsd.personaobserver",
        "com.apple.containermanagerd",
        "com.apple.containermanagerd.system",
        "com.apple.mobile.usermanagerd.xpc",
        "com.apple.frontboard.systemappservices",
        "com.apple.backboard.hid",
        "com.apple.CARenderServer",
        "com.apple.CoreDisplay",
        "com.apple.system.logger",
        "com.apple.mobile.keybagd",
        "com.apple.springboard.services",
        "com.apple.UIKit.keyboard-management-service",
        "com.apple.distributed_notifications@1v3",
    };
    /* H236ir: the reference port's userland chain failed on the missing persona manifest, so report
     * whether this Data volume has one (read-only: a stat, no container or persona call). */
    {
        static const char *const paths[] = {
            "/private/var/keybags/persona.kb",
            "/private/var/keybags",
            "/private/var/db/com.apple.xpc.launchd/disabled.plist",
            "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache",
        };
        struct stat info;
        char pathDetail[128];
        for (unsigned index = 0; index < sizeof paths / sizeof paths[0]; ++index) {
            const int status = stat(paths[index], &info);
            snprintf(pathDetail, sizeof pathDetail, "path %s rc=%d bytes=%lld", paths[index], status,
                     status == 0 ? (long long) info.st_size : -1LL);
            caller("svc", "file", pathDetail);
        }
    }
    mach_port_t bootstrap = MACH_PORT_NULL;
    if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap) != KERN_SUCCESS) {
        caller("svc", "bootstrap", "no-port");
        return;
    }
    char detail[128];
    for (unsigned index = 0; index < sizeof names / sizeof names[0]; ++index) {
        mach_port_t port = MACH_PORT_NULL;
        const kern_return_t status = bootstrap_look_up(bootstrap, names[index], &port);
        if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
        snprintf(detail, sizeof detail, "%s kr=0x%x", names[index], (unsigned) status);
        caller("svc", "lookup", detail);
    }
}

/* H236iq: com.apple.lsd is the one candidate that is not registered (0x44e) at ~220 s while lsd
 * itself runs with runnable threads, and SpringBoard waits on a synchronous reply.  This samples it
 * repeatedly so the log says whether the name ever appears, and when. */
static void __attribute__((unused)) probe_lsd(unsigned round)
{
    static const char *const names[] = {
        "com.apple.lsd",
        "com.apple.lsd.mapdb",
        "com.apple.lsd.modifydb",
        "com.apple.iconservices",
        "com.apple.iconservices.store",
    };
    mach_port_t bootstrap = MACH_PORT_NULL;
    if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap) != KERN_SUCCESS) return;
    char detail[128];
    for (unsigned index = 0; index < sizeof names / sizeof names[0]; ++index) {
        mach_port_t port = MACH_PORT_NULL;
        const kern_return_t status = bootstrap_look_up(bootstrap, names[index], &port);
        if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
        snprintf(detail, sizeof detail, "round=%u %s kr=0x%x", round, names[index], (unsigned) status);
        caller("lsd", "lookup", detail);
    }
}

/* H236is: the reference port (sagit, iOS 18) traced its userland stall to the missing initial
 * persona manifest at /private/var/keybags/persona.kb: usermanagerd reported ENOENT and launchd kept
 * respawning it, and backboardd waited in the native Sandbox container RPC.  Here the directory
 * exists but the file does not (§45.81), and no candidate Mach service is missing, so this creates the
 * same initial metadata — only when absent, never overwriting — and reports the result.  It is persona
 * metadata, not a keybag secret. */
static void __attribute__((unused)) fix_persona(void)
{
    static bool once;
    if (once) return;
    once = true;
    const char *directory = "/private/var/keybags";
    const char *path = "/private/var/keybags/persona.kb";
    struct stat info;
    char detail[160];
    if (stat(path, &info) == 0) {
        snprintf(detail, sizeof detail, "exists bytes=%lld", (long long) info.st_size);
        caller("persona", "present", detail);
        return;
    }
    mkdir(directory, 0700);
    NSDictionary *manifest = @{
        @"UsePersonaManifestVersion": @1,
        @"UsePersonaGenerationID": @1,
        @"UserPersonaDictionary": @{},
    };
    NSError *error = nil;
    NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:manifest
                                                                format:NSPropertyListBinaryFormat_v1_0
                                                               options:0
                                                                 error:&error];
    if (!encoded) { caller("persona", "encode", "failed"); return; }
    const int descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (descriptor < 0) {
        snprintf(detail, sizeof detail, "create failed errno=%d", errno);
        caller("persona", "create", detail);
        return;
    }
    const ssize_t written = write(descriptor, encoded.bytes, encoded.length);
    close(descriptor);
    chmod(path, 0600);
    chown(path, 0, 0);
    snprintf(detail, sizeof detail, "written=%lld of %llu mode=0600", (long long) written,
             (unsigned long long) encoded.length);
    caller("persona", "create", detail);
}

/* H236hu: ordering experiment.  SpringBoard launched at 126.5 s while backboardd
 * only exec'd at 142.8 s and opened the display at 150.5 s, so SpringBoard asked
 * for the main CADisplay before the render server existed (query_displays returns
 * an empty list with no log when CARenderServerGetServerPort is 0).  If the empty
 * list is cached, restarting SpringBoard now that the server publishes six
 * displays is the cheapest possible test: a relaunched SpringBoard either gets a
 * display and starts submitting layers, or it does not. */
/* H236hv: proc_listpids is refused by backboardd's sandbox
 * ("deny(1) process-info-listpids"), so the list is asked one pid at a time
 * instead: proc_name() is a different check and may be admitted.  Both counts
 * are reported, so a refusal is visible rather than silent. */
static int gScanRefused;

static int find_process(const char *name)
{
    gScanRefused = 0;
    int found = 0;
    for (int pid = 1; pid <= 400 && !found; ++pid) {
        char comm[64];
        memset(comm, 0, sizeof comm);
        const int got = proc_name(pid, comm, (uint32_t) sizeof comm);
        if (got <= 0) {
            if (got < 0 && gScanRefused < 1000) ++gScanRefused;
            continue;
        }
        if (!strcmp(comm, name)) found = pid;
    }
    return found;
}

/* H236hw: backboardd cannot enumerate processes (process-info-listpids is denied by its
 * sandbox), so the restart goes through the frameworks it already talks to: FrontBoardServices
 * owns application termination, RunningBoardServices the same in its newer form.  Both are
 * private, so they are loaded by name and every call is guarded and logged. */
static void __attribute__((unused)) restart_springboard(const char *why)
{
    char detail[160];
    const int pid = find_process("SpringBoard");
    snprintf(detail, sizeof detail, "%s scan=%d refused=%d", why, pid, gScanRefused);
    caller("ca", "restart", detail);
    if (pid > 0) {
        const int status = kill(pid, SIGTERM);
        snprintf(detail, sizeof detail, "%s kill pid=%d status=%d", why, pid, status);
        caller("ca", "restart", detail);
        if (status == 0) return;
    }
    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
    Class serviceClass = NSClassFromString(@"FBSSystemService");
    if (!serviceClass) { caller("ca", "restart", "fbs=no-class"); return; }
    id service = ((id (*)(id, SEL)) objc_msgSend)(serviceClass, @selector(sharedService));
    if (!service) service = ((id (*)(id, SEL)) objc_msgSend)(((id (*)(id, SEL)) objc_msgSend)(serviceClass, @selector(alloc)),
                                                            @selector(init));
    if (!service) { caller("ca", "restart", "fbs=no-service"); return; }
    const SEL terminate = NSSelectorFromString(@"terminateApplication:forReason:andReport:withDescription:");
    if (!((BOOL (*)(id, SEL, SEL)) objc_msgSend)(service, @selector(respondsToSelector:), terminate)) {
        caller("ca", "restart", "fbs=no-terminate");
        return;
    }
    @try {
        ((void (*)(id, SEL, id, unsigned long long, BOOL, id)) objc_msgSend)(
            service, terminate, @"com.apple.springboard", 1ull, YES, @"bring-up: render server was late");
        caller("ca", "restart", "fbs=sent");
    } @catch (id exception) {
        caller("ca", "restart", "fbs=exception");
    }
}

/* H272 (P1): CADisplay reports px=0x0 and pointScale=0 while the driver publishes
 * scale 3, so the standing hypothesis is that CAMetalLayer computes a degenerate
 * drawableSize and the renderer drops every pass for lack of a drawable.  Until now
 * that was inference: every number came from the display object, never from a layer.
 * This probe asks the layer itself - bounds, contentsScale, the derived drawableSize
 * and whether nextDrawable returns anything - and it is pure observation.
 *
 * nextDrawable is called last and on a utility queue: a layer that is not attached to
 * a CAContext has no presentation source, so a nil answer is expected here and says
 * nothing about the render server's own layers.  A non-degenerate drawableSize is the
 * part that carries information, because that is geometry CA also computes. */
static const char *probe_self_name(void)
{
    static char name[32];
    static bool known;
    if (!known) {
        NSString *text = [[NSProcessInfo processInfo] processName];
        snprintf(name, sizeof name, "%s", text ? [text UTF8String] : "?");
        known = true;
    }
    return name;
}

static void probe_drawable(const char *why)
{
    Class layerClass = NSClassFromString(@"CAMetalLayer");
    if (!layerClass) {
        caller("draw", why, "no-CAMetalLayer");
        return;
    }
    id device = nil;
    id (*createDevice)(void) = (id (*)(void)) dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
    if (createDevice) {
        @try { device = createDevice(); } @catch (id ignored) { device = nil; }
    }
    /* H718 single variable: this probe used to run [CAMetalLayer alloc] init,
     * setters, nextDrawable and present on a libdispatch worker queue.  In the
     * running bundle -[CAMetalLayer init] reaches -[CALayer setContents:] and
     * QuartzCore's CA_ABORT_ON_NON_MAIN_THREAD_TRANSACTION_PUSH guard aborted
     * every SpringBoard generation (STATUS 428, A540Trace!+0x7618 = the init
     * msgSend).  The active creation chain is disabled; class presence and the
     * device availability check below stay as passive evidence. */
    {
        char detail[120];
        snprintf(detail, sizeof detail, "%s comm=%s device=%d", why, probe_self_name(), device ? 1 : 0);
        caller("draw", why, detail);
        caller("draw", "layer", "active-calls-disabled-h718");
        return;
    }
    @try {
        id layer = ((id (*)(id, SEL)) objc_msgSend)(((id (*)(id, SEL)) objc_msgSend)(layerClass, @selector(alloc)), @selector(init));
        if (!layer) {
            caller("draw", why, "alloc-nil");
            return;
        }
        if (device) {
            ((void (*)(id, SEL, id)) objc_msgSend)(layer, @selector(setDevice:), device);
        }
        const SEL setScale = NSSelectorFromString(@"setContentsScale:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setScale)) {
            ((void (*)(id, SEL, double)) objc_msgSend)(layer, setScale, 3.0);
        }
        const SEL setBounds = NSSelectorFromString(@"setBounds:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setBounds)) {
            ((void (*)(id, SEL, CGRect)) objc_msgSend)(layer, setBounds, CGRectMake(0, 0, 360, 640));
        }
        const CGRect bounds = ((CGRect (*)(id, SEL)) objc_msgSend)(layer, @selector(bounds));
        const CGSize drawable = ((CGSize (*)(id, SEL)) objc_msgSend)(layer, @selector(drawableSize));
        double scale = -1.0;
        const SEL scaleSel = NSSelectorFromString(@"contentsScale");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), scaleSel)) {
            scale = ((double (*)(id, SEL)) objc_msgSend)(layer, scaleSel);
        }
        unsigned long long maxCount = 0;
        const SEL maxSel = NSSelectorFromString(@"maximumDrawableCount");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), maxSel)) {
            maxCount = ((unsigned long long (*)(id, SEL)) objc_msgSend)(layer, maxSel);
        }
        char detail[180];
        snprintf(detail, sizeof detail, "%s comm=%s device=%d bounds=%.0fx%.0f scale=%.2f ds=%.0fx%.0f max=%llu",
                 why, probe_self_name(), device ? 1 : 0, bounds.size.width, bounds.size.height, scale,
                 drawable.width, drawable.height, maxCount);
        caller("draw", "layer", detail);
        id drawableObject = nil;
        @try {
            drawableObject = ((id (*)(id, SEL)) objc_msgSend)(layer, @selector(nextDrawable));
        } @catch (NSException *exception) {
            snprintf(detail, sizeof detail, "%s nextDrawable exception %.60s",
                     why, exception.name ? [exception.name UTF8String] : "?");
            caller("draw", "next", detail);
        }
        if (drawableObject) {
            const SEL textureSel = NSSelectorFromString(@"texture");
            id texture = nil;
            if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(drawableObject, @selector(respondsToSelector:), textureSel)) {
                texture = ((id (*)(id, SEL)) objc_msgSend)(drawableObject, textureSel);
            }
            unsigned long long texW = 0, texH = 0;
            if (texture) {
                const SEL widthSel = NSSelectorFromString(@"width");
                const SEL heightSel = NSSelectorFromString(@"height");
                if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(texture, @selector(respondsToSelector:), widthSel)) {
                    texW = ((unsigned long long (*)(id, SEL)) objc_msgSend)(texture, widthSel);
                }
                if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(texture, @selector(respondsToSelector:), heightSel)) {
                    texH = ((unsigned long long (*)(id, SEL)) objc_msgSend)(texture, heightSel);
                }
            }
            snprintf(detail, sizeof detail, "%s comm=%s drawable=1 texture=%d %llux%llu",
                     why, probe_self_name(), texture ? 1 : 0, texW, texH);
        } else {
            snprintf(detail, sizeof detail, "%s comm=%s drawable=nil", why, probe_self_name());
        }
        caller("draw", "next", detail);
    } @catch (NSException *exception) {
        char detail[160];
        snprintf(detail, sizeof detail, "%s exception %.80s: %.60s", why,
                 exception.name ? [exception.name UTF8String] : "?",
                 exception.reason ? [exception.reason UTF8String] : "?");
        caller("draw", "layer", detail);
    }
}

/* H272b (P1'): the layer probe read drawableSize before nextDrawable and on a
 * layer that belonged to no context, so 0x0 could be laziness rather than a real
 * defect.  This probe fixes both weaknesses and then walks the whole way to a
 * presented frame: attach the layer to a real CAContext, read drawableSize before
 * and after attaching, take a drawable, fill its storage directly (the texture is
 * an IOSurface, so no shader and no render pass is needed), and present it.
 *
 * Every step is guarded: a context that will not build, a nil drawable or a
 * texture without a surface each produce one log line instead of an abort. */
static void __attribute__((unused)) probe_first_frame(const char *why)
{
    Class layerClass = NSClassFromString(@"CAMetalLayer");
    Class contextClass = NSClassFromString(@"CAContext");
    if (!layerClass) {
        caller("frame", why, "no-CAMetalLayer");
        return;
    }
    id device = nil;
    id (*createDevice)(void) = (id (*)(void)) dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
    if (createDevice) {
        @try { device = createDevice(); } @catch (id ignored) { device = nil; }
    }
    @try {
        id layer = ((id (*)(id, SEL)) objc_msgSend)(((id (*)(id, SEL)) objc_msgSend)(layerClass, @selector(alloc)), @selector(init));
        if (!layer) {
            caller("frame", why, "alloc-nil");
            return;
        }
        /* H272b: the first run died on `-[CAMetalLayer setBounds]` even though the
         * plain layer probe had set the same property, so no setter may be assumed:
         * each one is tried alone and its outcome is reported.  Whether the class
         * really is CALayer-shaped is itself part of the answer, hence class-name
         * and respondsToSelector in the same line. */
        const SEL setDeviceSel = @selector(setDevice:);
        const SEL setScaleSel = NSSelectorFromString(@"setContentsScale:");
        const SEL setBoundsSel = NSSelectorFromString(@"setBounds:");
        const SEL setFrameSel = NSSelectorFromString(@"setFrame:");
        const bool hasDevice = ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setDeviceSel);
        const bool hasScale = ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setScaleSel);
        const bool hasBounds = ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setBoundsSel);
        const bool hasFrame = ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setFrameSel);
        char detail[190];
        snprintf(detail, sizeof detail, "%s comm=%s class=%.40s device=%d scale=%d bounds=%d frame=%d",
                 why, probe_self_name(), class_getName(object_getClass(layer)),
                 hasDevice ? 1 : 0, hasScale ? 1 : 0, hasBounds ? 1 : 0, hasFrame ? 1 : 0);
        caller("frame", "class", detail);
        if (device && hasDevice) {
            @try { ((void (*)(id, SEL, id)) objc_msgSend)(layer, setDeviceSel, device); }
            @catch (NSException *exception) { caller("frame", "setDevice", "exception"); }
        }
        if (hasScale) {
            @try { ((void (*)(id, SEL, double)) objc_msgSend)(layer, setScaleSel, 3.0); }
            @catch (NSException *exception) { caller("frame", "setContentsScale", "exception"); }
        }
        const CGRect wanted = CGRectMake(0, 0, 360, 640);
        if (hasBounds) {
            @try { ((void (*)(id, SEL, CGRect)) objc_msgSend)(layer, setBoundsSel, wanted); }
            @catch (NSException *exception) { caller("frame", "setBounds", "exception"); }
        } else if (hasFrame) {
            @try { ((void (*)(id, SEL, CGRect)) objc_msgSend)(layer, setFrameSel, wanted); }
            @catch (NSException *exception) { caller("frame", "setFrame", "exception"); }
        } else {
            caller("frame", "geometry", "no-setter");
        }
        const CGSize before = ((CGSize (*)(id, SEL)) objc_msgSend)(layer, @selector(drawableSize));

        id context = nil;
        const SEL factory = NSSelectorFromString(@"contextWithOptions:");
        if (contextClass && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(contextClass, @selector(respondsToSelector:), factory)) {
            @try {
                context = ((id (*)(id, SEL, id)) objc_msgSend)(contextClass, factory, @{});
            } @catch (NSException *exception) {
                char detail[160];
                snprintf(detail, sizeof detail, "%s context exception %.60s", why,
                         exception.reason ? [exception.reason UTF8String] : "?");
                caller("frame", "context", detail);
                context = nil;
            }
        }
        if (context) {
            const SEL setLayer = NSSelectorFromString(@"setLayer:");
            if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(context, @selector(respondsToSelector:), setLayer)) {
                ((void (*)(id, SEL, id)) objc_msgSend)(context, setLayer, layer);
            }
        }
        const CGSize after = ((CGSize (*)(id, SEL)) objc_msgSend)(layer, @selector(drawableSize));
        snprintf(detail, sizeof detail, "%s comm=%s ctx=%d ds_before=%.0fx%.0f ds_after=%.0fx%.0f",
                 why, probe_self_name(), context ? 1 : 0,
                 before.width, before.height, after.width, after.height);
        caller("frame", "context", detail);

        id drawable = nil;
        @try {
            drawable = ((id (*)(id, SEL)) objc_msgSend)(layer, @selector(nextDrawable));
        } @catch (NSException *exception) {
            caller("frame", "drawable", "exception");
        }
        if (!drawable) {
            caller("frame", "drawable", "nil");
            return;
        }
        id texture = nil;
        const SEL textureSel = NSSelectorFromString(@"texture");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(drawable, @selector(respondsToSelector:), textureSel)) {
            texture = ((id (*)(id, SEL)) objc_msgSend)(drawable, textureSel);
        }
        void *surface = NULL;
        if (texture && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(texture, @selector(respondsToSelector:), @selector(iosurface))) {
            surface = (void *) (uintptr_t) [texture iosurface];
        }
        unsigned long long filled = 0;
        /* Resolved here rather than through load_surface_queries(): that helper and
         * its typedefs are defined further down the file, after this probe. */
        void *(*surfaceBase)(void *) = (void *(*)(void *)) dlsym(RTLD_DEFAULT, "IOSurfaceGetBaseAddress");
        size_t (*surfaceAlloc)(void *) = (size_t (*)(void *)) dlsym(RTLD_DEFAULT, "IOSurfaceGetAllocSize");
        if (surface && surfaceBase && surfaceAlloc) {
            void *base = surfaceBase(surface);
            const size_t bytes = surfaceAlloc(surface);
            if (base && bytes) {
                /* 0x80 is deliberate: a mid-grey frame is distinguishable from the
                 * black the panel shows when nothing ever reaches it. */
                memset(base, 0x80, bytes);
                filled = (unsigned long long) bytes;
            }
        }
        const CGSize now = ((CGSize (*)(id, SEL)) objc_msgSend)(layer, @selector(drawableSize));
        snprintf(detail, sizeof detail, "%s comm=%s surface=%d bytes=%llu ds_now=%.0fx%.0f",
                 why, probe_self_name(), surface ? 1 : 0, filled, now.width, now.height);
        caller("frame", "fill", detail);

        @try {
            ((void (*)(id, SEL)) objc_msgSend)(drawable, @selector(present));
            caller("frame", "present", "sent");
        } @catch (NSException *exception) {
            caller("frame", "present", "exception");
        }
    } @catch (NSException *exception) {
        char detail[160];
        snprintf(detail, sizeof detail, "%s exception %.80s", why,
                 exception.reason ? [exception.reason UTF8String] : "?");
        caller("frame", why, detail);
    }
}

/* H272d (P1", option a): a client CAContext cannot exist inside backboardd (H272c
 * ctx=0), so the only context that can present anything here is the display's own
 * server-side context.  This walk asks the window server for display 0, takes its
 * context and root layer, attaches a fresh CAMetalLayer as a sublayer, then fills a
 * drawable and presents.  A grey frame on the panel proves the whole
 * drawable -> present -> swap -> panel chain at once.
 *
 * This touches the live display for the duration of one boot; nothing is written to
 * the device and a reboot restores the previous state. */
/* H644: dump_class and dump_methods each guarded themselves with one shared static bool, so the
 * first call for any tag silenced every later tag. The constructor calls dump_class("server")
 * first, which means the lists for "disp", "ctxcls", "ctxmaker", "d0" and "c0" were never printed
 * in any round. Those are the selector lists where a CoreAnimation transaction boundary would
 * show up, so their absence is why the receive boundary has never been identified from evidence.
 * The guard is per tag now, with its own table in each function. */
static bool dump_tag_seen(const char *tag, const char **seen, unsigned capacity, unsigned *count)
{
    for (unsigned i = 0; i < *count; ++i) {
        if (strcmp(seen[i], tag) == 0) {
            return true;
        }
    }
    if (*count < capacity) {
        seen[(*count)++] = tag;
    }
    return false;
}

static void dump_class(const char *tag, id object)
{
    static const char *seen[8];
    static unsigned seen_count;
    if (dump_tag_seen(tag, seen, 8, &seen_count)) {
        return;
    }
    if (!object) {
        caller("dump", tag, "nil");
        return;
    }
    Class cls = object_getClass(object);
    const char *image = class_getImageName(cls);
    const char *base = image ? strrchr(image, '/') : NULL;
    char detail[190];
    snprintf(detail, sizeof detail, "%s class=%.48s image=%.48s", tag, class_getName(cls),
             base ? base + 1 : (image ? image : "-"));
    caller("dump", "class", detail);
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    char names[150];
    size_t used = 0;
    names[0] = 0;
    for (unsigned i = 0; methods && i < count && used + 2 < sizeof names; i++) {
        const char *sel = sel_getName(method_getName(methods[i]));
        const int written = snprintf(names + used, sizeof names - used, "%s,", sel);
        if (written < 0) break;
        used += (size_t) written;
    }
    if (methods) {
        free(methods);
    }
    snprintf(detail, sizeof detail, "%s own=%u [%.140s]", tag, count, names);
    caller("dump", "methods", detail);
}

/* H272i: print names, not a prefix of them.  with words == NULL every method is
 * printed (chunked, one line per ~5 names); otherwise only names containing one of
 * the words are, and the match count is printed too, so "no match" and "filter never
 * ran" cannot be confused. */
static void dump_methods(const char *tag, Class cls, const char **words, unsigned wordCount)
{
    static const char *seen[8];
    static unsigned seen_count;
    if (dump_tag_seen(tag, seen, 8, &seen_count)) {
        return;
    }
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    char line[190];
    unsigned inLine = 0;
    unsigned matches = 0;
    size_t used = 0;
    snprintf(line, sizeof line, "%s : ", tag);
    used = strlen(line);
    for (unsigned i = 0; methods && i < count; i++) {
        const char *sel = sel_getName(method_getName(methods[i]));
        bool keep = (words == NULL);
        for (unsigned w = 0; !keep && w < wordCount; w++) {
            if (strstr(sel, words[w]) != NULL) keep = true;
        }
        if (!keep) continue;
        matches++;
        if (inLine >= 5 || used + strlen(sel) + 3 >= sizeof line) {
            caller("dump", "names", line);
            snprintf(line, sizeof line, "%s : ", tag);
            used = strlen(line);
            inLine = 0;
        }
        used += (size_t) snprintf(line + used, sizeof line - used, "%s,", sel);
        inLine++;
    }
    if (methods) {
        free(methods);
    }
    snprintf(line, sizeof line, "%s total=%u matched=%u filter=%s", tag, count, matches,
             words ? "on" : "off");
    caller("dump", "count", line);
}

/* H272q phase colours: the panel itself reports which write arrived last, so no
 * one has to remember the clock.  0xFF404040 = only the fill reached it,
 * 0xFFA0A0A0 = presentSurface returned, 0xFFF0F0F0 = the allContexts mount ran. */
static void __attribute__((unused)) phase_fill(void *surface, uint32_t argb, const char *tag)
{
    void *(*base)(void *) = (void *(*)(void *)) dlsym(RTLD_DEFAULT, "IOSurfaceGetBaseAddress");
    size_t (*alloc)(void *) = (size_t (*)(void *)) dlsym(RTLD_DEFAULT, "IOSurfaceGetAllocSize");
    if (!surface || !base || !alloc) {
        return;
    }
    void *address = base(surface);
    const size_t bytes = alloc(surface);
    if (!address || !bytes) {
        return;
    }
    uint32_t *words = (uint32_t *) address;
    const size_t count = bytes / 4;
    for (size_t i = 0; i < count; i++) {
        words[i] = argb;
    }
    char detail[80];
    snprintf(detail, sizeof detail, "%s argb=0x%08x bytes=%u", tag, argb, (unsigned) bytes);
    caller("disp", "phase", detail);
}

static void offer_surface_to_display(void *surface, const char *sel);

/* H280: C6a-SB.  H279 showed FBSceneManager/FBScene do not exist in this process while
 * FBSWorkspace and FBSSystemService do, so the scene objects are private subclasses reached
 * through the workspace.  Report the process, which FrontBoard classes exist, and - when a
 * workspace answers - every scene object by class name, identifier and context/layer. */
static void __attribute__((unused)) probe_scenes(const char *why)
{
    char detail[220];
    caller("scene", "proc", probe_self_name());
    static const char *names[] = { "FBSceneManager", "FBSWorkspace", "FBSBasicScene", "FBSScene",
                                   "FBSMutableSceneSettings", "FBSSceneSettings", "FBSSystemService" };
    for (unsigned i = 0; i < sizeof names / sizeof names[0]; ++i) {
        Class cls = NSClassFromString([NSString stringWithUTF8String: names[i]]);
        snprintf(detail, sizeof detail, "%s %s=%d", why, names[i], cls ? 1 : 0);
        caller("scene", "class", detail);
    }
    Class workspaceClass = NSClassFromString(@"FBSWorkspace");
    if (!workspaceClass) return;
    id workspace = nil;
    const SEL shared = NSSelectorFromString(@"sharedWorkspace");
    @try {
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(workspaceClass, @selector(respondsToSelector:), shared)) {
            workspace = ((id (*)(id, SEL)) objc_msgSend)(workspaceClass, shared);
        }
    } @catch (NSException *exception) { workspace = nil; }
    if (!workspace) { caller("scene", "workspace", "nil"); return; }
    id scenes = nil;
    const char *attempt = "none";
    if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(workspace, @selector(respondsToSelector:), NSSelectorFromString(@"scenes"))) {
        @try { scenes = ((id (*)(id, SEL)) objc_msgSend)(workspace, NSSelectorFromString(@"scenes")); attempt = "scenes"; }
        @catch (NSException *exception) { scenes = nil; }
    }
    if (!scenes && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(workspace, @selector(respondsToSelector:), NSSelectorFromString(@"allScenes"))) {
        @try { scenes = ((id (*)(id, SEL)) objc_msgSend)(workspace, NSSelectorFromString(@"allScenes")); attempt = "allScenes"; }
        @catch (NSException *exception) { scenes = nil; }
    }
    if (scenes && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(scenes, @selector(respondsToSelector:), NSSelectorFromString(@"allObjects"))) {
        scenes = ((id (*)(id, SEL)) objc_msgSend)(scenes, @selector(allObjects));
    }
    const unsigned long long count = scenes
        ? ((unsigned long long (*)(id, SEL)) objc_msgSend)(scenes, @selector(count)) : 0;
    snprintf(detail, sizeof detail, "%s ws=%s scenes=%llu cls=%s", why, attempt, count,
             scenes ? object_getClassName(scenes) : "-");
    caller("scene", "workspace", detail);
    for (unsigned long long i = 0; scenes && i < count && i < 4; ++i) {
        id scene = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(scenes, @selector(objectAtIndex:), i);
        const char *identifier = "-";
        const SEL idSel = NSSelectorFromString(@"identifier");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(scene, @selector(respondsToSelector:), idSel)) {
            @try {
                id value = ((id (*)(id, SEL)) objc_msgSend)(scene, idSel);
                if (value) identifier = [value UTF8String];
            } @catch (NSException *exception) { }
        }
        id context = nil;
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(scene, @selector(respondsToSelector:), NSSelectorFromString(@"context"))) {
            @try { context = ((id (*)(id, SEL)) objc_msgSend)(scene, NSSelectorFromString(@"context")); }
            @catch (NSException *exception) { context = nil; }
        }
        snprintf(detail, sizeof detail, "%s scene[%llu] class=%.36s id=%.36s ctx=%d", why, i,
                 object_getClassName(scene), identifier ? identifier : "-", context ? 1 : 0);
        caller("scene", "scene", detail);
    }
}

static void probe_display_frame(const char *why)
{
    /* H272f: the display walk must run before the boot dies (209 s in the last two
     * runs), but the Metal device is only initialised at 213-289 s.  So it is also
     * driven from the bundle constructor, and once a layer is attached it stops. */
    static bool attachedOnce;
    if (attachedOnce) {
        static bool saidSkip;
        if (!saidSkip) { saidSkip = true; caller("disp", "skip", "attached-once"); }
        return;
    }
    caller("disp", "enter", why);
    Class serverClass = NSClassFromString(@"CAWindowServer");
    if (!serverClass) {
        caller("disp", why, "no-class");
        return;
    }
    @try {
        id server = ((id (*)(id, SEL)) objc_msgSend)(serverClass, @selector(serverIfRunning));
        if (!server) {
            caller("disp", why, "server=nil");
            return;
        }
        id displays = ((id (*)(id, SEL)) objc_msgSend)(server, @selector(displays));
        const unsigned long long count = displays ? ((unsigned long long (*)(id, SEL)) objc_msgSend)(displays, @selector(count)) : 0;
        if (!count) {
            caller("disp", why, "displays=0");
            return;
        }
        id display = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(displays, @selector(objectAtIndex:), 0ULL);
        CGRect bounds = observer_rect(display, "bounds", CGRectMake(0, 0, 0, 0));
        id context = observer_object(display, "context");
        const uint32_t displayId = observer_u32(display, "displayId", UINT32_MAX);
        const uint32_t pointScale = observer_u32(display, "pointScale", UINT32_MAX);
        char detail[190];
        snprintf(detail, sizeof detail, "%s comm=%s displays=%llu id=0x%x scale=%u bounds=%.0fx%.0f ctx=%d",
                 why, probe_self_name(), count, displayId, pointScale,
                 bounds.size.width, bounds.size.height, context ? 1 : 0);
        caller("disp", "server", detail);
        /* H272h: stop guessing.  Print what the real classes expose, then verify
         * behaviour for each candidate - existence in the list and a non-nil answer
         * are different things and the difference is the whole answer. */
        dump_class("disp", display);
        dump_class("server", server);
        static const char *const serverNames[] = {
            "serverIfRunning", "displays", "rendererFlags", "displayWithDisplayId:",
            "displayWithUniqueId:", "displayWithName:", "contextIdHostingContextId:"
        };
        static const char *const displayNames[] = {
            "displayId", "bounds", "pointScale", "currentMode", "context", "contextId",
            "layer", "rootLayer", "displayLayer", "surface", "mainDisplay", "contexts",
            "contextIds", "clients", "currentState", "displayMode"
        };
        dump_observer_encodings("CAWindowServer", server, serverNames,
                                (unsigned) (sizeof serverNames / sizeof serverNames[0]));
        dump_observer_encodings("CAWindowServerDisplay", display, displayNames,
                                (unsigned) (sizeof displayNames / sizeof displayNames[0]));
        {
            dump_methods("server", object_getClass(server), NULL, 0);
            /* H650: this is the call site that actually runs. The one edited in H649 sits in the
             * bundle constructor, where the server reports displays=0, so it never executed and
             * H649 still printed count disp total=243 matched=33 filter=on. The dump line states
             * its own filter state, which is what made that visible. */
            dump_methods("disp", object_getClass(display), NULL, 0);
            Class ctxClass = NSClassFromString(@"CAContext");
            dump_class("ctxcls", (id) ctxClass);
            if (ctxClass) {
                dump_methods("ctxmaker", object_getClass((id) ctxClass), NULL, 0);
            }
        }
        {
            static const char *candidates[] = {
                "context", "contextId", "layer", "rootLayer", "displayLayer",
                "surface", "mainDisplay", "contexts"
            };
            for (unsigned i = 0; i < sizeof candidates / sizeof candidates[0]; i++) {
                const char *encoding = observer_encoding(display, candidates[i]);
                if (!encoding) {
                    snprintf(detail, sizeof detail, "%s UNSUPPORTED", candidates[i]);
                } else if (encoding[0] == '@') {
                    id value = observer_object(display, candidates[i]);
                    snprintf(detail, sizeof detail, "%s value=%d type=%s",
                             candidates[i], value ? 1 : 0, encoding);
                } else if (strchr("IiQqLlBc", encoding[0])) {
                    const uint64_t value = observer_u64(display, candidates[i], UINT64_MAX);
                    snprintf(detail, sizeof detail, "%s value=%llu type=%s",
                             candidates[i], (unsigned long long) value, encoding);
                } else {
                    snprintf(detail, sizeof detail, "%s not-called type=%s", candidates[i], encoding);
                }
                caller("disp", "cand", detail);
            }
        }
        if (!context) {
            /* H272n: ctx is always 0 inside backboardd, and the old `return` here meant
             * presentSurface:/allContexts were never reached in any round.  Keep walking
             * - the direct-present path needs no context at all. */
            caller("disp", "context", "none, continue");
        }
        id root = nil;
        root = observer_object(context, "layer");
        snprintf(detail, sizeof detail, "%s root=%d rootclass=%.40s", why, root ? 1 : 0,
                 root ? object_getClassName(root) : "-");
        caller("disp", "root", detail);

        /* H276: the diagnostic renderer has done its job - it proved the transfer and
         * retirement path (H272r..H275).  It also fills the whole surface with 0xFFA0A0A0
         * and presents that through the display driver, so every readback and every
         * screenshot shows our own colour instead of the compositor's frame, and CA's own
         * present is indistinguishable from ours.  Observation only from here on; the
         * renderer stays in the history of this file if a stage needs it again. */
        /* H291: the display has no root layer (root=0).  Ask the render server
         * itself what it thinks it has: how many displays, whether the active one
         * carries a context/layer, its renderer flags, and how many CAContexts exist
         * with which layer class.  Read-only. */
        {
            id srv = observer_object(serverClass, "serverIfRunning");
            id displays = observer_object(srv, "displays");
            const unsigned long long n = observer_u64(displays, "count", 0);
            id d0 = n ? ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(displays, @selector(objectAtIndex:), 0) : nil;
            /* H684b: the d0ctx/d0scale fields are getter artifacts (the
             * CAWindowServerDisplay method list has no context or
             * pointScale accessor), so those fields measured the
             * observer, not the binding. Bounded read-only dump: every
             * ivar of the display object (name, type, offset, pointer
             * value, class for object ivars), plus the name getter's
             * pointer as the read-path positive control. */
            static bool h684Shown;
            if (d0 && !h684Shown) {
                h684Shown = true;
                unsigned ic = 0;
                Ivar *ivs = class_copyIvarList(object_getClass(d0), &ic);
                id nameGet = observer_object(d0, "name");
                char ib[200];
                snprintf(ib, sizeof ib,
                         "ivars H684b count=%u cls=%.40s name=0x%llx", ic,
                         object_getClassName(d0),
                         (unsigned long long)(__bridge void *)nameGet);
                caller("d0", "h684", ib);
                for (unsigned i = 0; ivs && i < ic && i < 24; ++i) {
                    const char *nm = ivar_getName(ivs[i]);
                    const char *tp = ivar_getTypeEncoding(ivs[i]);
                    ptrdiff_t of = ivar_getOffset(ivs[i]);
                    uintptr_t v = 0;
                    bool ptrish = tp && (tp[0] == '@' || tp[0] == '^') &&
                        of > 0;
                    if (ptrish) {
                        memcpy(&v, (const char *)(__bridge void *)d0 + of,
                               sizeof v);
                    }
                    const char *vc = "-";
                    if (ptrish && v != 0 && tp[0] == '@' &&
                        v >= 0x100000000ULL && v <= 0x8000000000ULL) {
                        vc = object_getClassName((__bridge id)(void *)v);
                    }
                    snprintf(ib, sizeof ib,
                             "iv %.2s n=%u %.30s off=0x%lx v=0x%llx cls=%.40s",
                             tp ? tp : "??", i, nm ? nm : "-",
                             (unsigned long)of, (unsigned long long)v, vc);
                    caller("d0", "h684", ib);
                }
            }
            /* H751 MECHANISM PROBE (not the final fix): H750 published
             * IOMFBDisplayRefresh at ~329 s yet the timing ivars were still
             * 0x0 when d0 was dumped at ~471 s, so the property alone does not
             * reach CAWindowServerDisplay.  Give d0 its declared 60 Hz contract
             * through the real setters once, then re-read the offsets the H684b
             * dump showed (0x20/0x28) so the row proves both the call and the
             * stored effect.  Runs only where d0 exists (render server). */
            if (d0) {
                static bool h751Done;
                if (!h751Done) {
                    h751Done = true;
                    Class hc = object_getClass(d0);
                    SEL smin = sel_registerName("setMinimumFrameTime:");
                    SEL smax = sel_registerName("setMaximumFrameTime:");
                    bool rmin = class_respondsToSelector(hc, smin);
                    bool rmax = class_respondsToSelector(hc, smax);
                    if (rmin)
                        ((void (*)(id, SEL, unsigned long long))objc_msgSend)(d0, smin, 16666666ULL);
                    if (rmax)
                        ((void (*)(id, SEL, unsigned long long))objc_msgSend)(d0, smax, 66666666ULL);
                    unsigned long long mn = 0, mx = 0;
                    memcpy(&mn, (const char *)(__bridge void *)d0 + 0x20, sizeof mn);
                    memcpy(&mx, (const char *)(__bridge void *)d0 + 0x28, sizeof mx);
                    char i7[160];
                    snprintf(i7, sizeof i7, "inject responds=%d/%d min=0x%llx max=0x%llx",
                             rmin ? 1 : 0, rmax ? 1 : 0, mn, mx);
                    caller("d0", "h751", i7);
                }
            }
            id dctx = observer_object(d0, "context");
            id dlayer = observer_object(d0, "layer");
            const unsigned long long flags = observer_u64(srv, "rendererFlags", UINT64_MAX);
            const uint32_t d0id = observer_u32(d0, "displayId", UINT32_MAX);
            const uint32_t d0scale = observer_u32(d0, "pointScale", UINT32_MAX);
            const CGRect d0bounds = observer_rect(d0, "bounds", CGRectMake(0, 0, 0, 0));
            Class ctxCls = NSClassFromString(@"CAContext");
            static const char *const contextNames[] = {
                "contextId", "displayMask", "displayId", "layer", "renderContext"
            };
            dump_observer_encodings("CAContext", (id) ctxCls, contextNames,
                                    (unsigned) (sizeof contextNames / sizeof contextNames[0]));
            id all = observer_object((id) ctxCls, "allContexts");
            const unsigned long long nctx = observer_u64(all, "count", 0);
            char state[240];
            snprintf(state, sizeof state,
                     "%s displays=%llu d0id=0x%x d0scale=%u d0bounds=%.0fx%.0f d0ctx=%d d0ctxType=%s d0layer=%s d0layerType=%s renderer=%llu ctxs=%llu pid=%d",
                     why, n, d0id, d0scale, d0bounds.size.width, d0bounds.size.height,
                     dctx ? 1 : 0,
                     observer_encoding(d0, "context") ? observer_encoding(d0, "context") : "UNSUPPORTED",
                     dlayer ? object_getClassName(dlayer) : "-",
                     observer_encoding(d0, "layer") ? observer_encoding(d0, "layer") : "UNSUPPORTED",
                     flags, nctx, getpid());
            caller("srv", "state", state);
            /* H733: scheduler-side display state via REAL accessors (the
             * d0ctx field above is a getter artifact per H684b): update-request
             * callback registered? compositing allowed? display blanked?
             * presence/method split so a zero never reads as an absent API. */
            {
                const bool haveBlank = observer_method(d0, "isBlanked") != nil;
                const bool haveUpd = observer_method(d0, "updateRequestCallback") != nil;
                const bool haveComp = observer_method(d0, "allowsDisplayCompositing") != nil;
                char trig[170];
                snprintf(trig, sizeof trig,
                         "%s blank=%d/%d updcb=%d/%d comp=%d/%d d0id=0x%x pid=%d",
                         why, haveBlank ? 1 : 0,
                         haveBlank ? (int) observer_bool(d0, "isBlanked", false) : -1,
                         haveUpd ? 1 : 0,
                         (haveUpd && observer_object(d0, "updateRequestCallback")) ? 1 : 0,
                         haveComp ? 1 : 0,
                         haveComp ? (int) observer_bool(d0, "allowsDisplayCompositing", false) : -1,
                         d0id, getpid());
                caller("srv", "h733-state", trig);
            }
            /* H734: same-display-object identity. The h733-state row above samples
             * d0 = the server's displays[0]; if the server's own
             * -displayWithDisplayId: for the recorded id does not hand back that
             * exact object, the sampled state and the commit path describe
             * different displays. +[CADisplay mainDisplay] is cross-checked the same
             * way where the class is visible from this process. A nil is a coverage
             * statement, never a negative. Read-only. */
            {
                Class cadC = NSClassFromString(@"CADisplay");
                id mainD = nil;
                Method mById = observer_method(srv, "displayWithDisplayId:");
                const char *encById = mById ? method_getTypeEncoding(mById) : NULL;
                id byId = nil;
                @try {
                    if (mById)
                        byId = ((id (*)(id, SEL, uint32_t)) objc_msgSend)(srv,
                            @selector(displayWithDisplayId:), d0id);
                    if (cadC)
                        mainD = ((id (*)(id, SEL)) objc_msgSend)(cadC,
                            @selector(mainDisplay));
                } @catch (id exception) { /* nils stand as coverage */ }
                /* H734b: settle whether mainDisplay is the same physical
                 * display under a different wrapper: compare its own
                 * displayId and name against the server-keyed object. */
                const uint32_t mainId = mainD ? observer_u32(mainD, "displayId", 0xdeadbeefU) : 0U;
                id mainNameObj = mainD ? observer_object(mainD, "name") : nil;
                const char *mainName = (mainNameObj != nil &&
                    [(NSObject *)mainNameObj isKindOfClass:[NSString class]])
                        ? [(NSString *)mainNameObj UTF8String] : "-";
                char ident[260];
                snprintf(ident, sizeof ident,
                         "%s byId=%d enc=%.12s is_d0=%d main=%d main_is_d0=%d mainid=0x%x mainname=%.31s id=0x%x pid=%d",
                         why, byId ? 1 : 0, encById ? encById : "-",
                         (byId && byId == d0) ? 1 : 0,
                         mainD ? 1 : 0,
                         (mainD && mainD == d0) ? 1 : 0,
                         mainId, mainName,
                         d0id, getpid());
                caller("srv", "h734-identity", ident);
            }

            /* H735c: the verified chain. Offline 21H461 QC disassembly of the
             * display's OWN ObjC getters (-[CAWindowServerDisplay displayId],
             * name, isBlanked, updateRequestCallback, allowsDisplayCompositing,
             * nits) reads impl=[self+8], disp=[impl+0x40], iomfb=[disp+0x60],
             * then displayId=[iomfb+0x10], name=[iomfb+0x68], blank byte
             * [iomfb+0x290 conn]+1, comp byte [disp+0x1e3]. So iomfb is the
             * IOMFBDisplay whose C++ gates §486-488 mapped: is_enabled =
             * [iomfb+0x248] && [iomfb+0x6bcd]; is_ready = conn bytes 2/3 at
             * [iomfb+0x290]; framebuffer = [iomfb+0x6378]. Every hop is
             * null-guarded like QC's own getters; identity is RE-CHECKED
             * through the object itself (iomfb displayId equals the sampled
             * d0id and the four vtable slots agree with QC text addresses),
             * so a match row is proof, and any broken hop prints -1 without
             * dereferencing further. The bound-server list [iomfb+0x20] is
             * walked with the back-pointer identity test. */
            {
                uintptr_t impl = 0, disp = 0, obj = 0, vp = 0, node = 0, srv = 0, svp = 0, back = 0;
                memcpy(&impl, (const char *)(__bridge void *)d0 + 0x8, sizeof impl);
                uintptr_t qb = 0;
                unsigned int nic = _dyld_image_count();
                for (unsigned int ii = 0; ii < nic; ++ii) {
                    const char *nm = _dyld_get_image_name(ii);
                    if (nm && strstr(nm, "QuartzCore.framework/QuartzCore")) {
                        qb = (uintptr_t)_dyld_get_image_header(ii);
                        break;
                    }
                }
                const uintptr_t QVM = 0x189429000ULL;
                int hop = 0;
                if (impl >= 0x10000 && (impl >> 40) < 0x200) {
                    memcpy(&disp, (const char *)impl + 0x40, sizeof disp);
                    if (disp >= 0x10000 && (disp >> 40) < 0x200) {
                        memcpy(&obj, (const char *)disp + 0x60, sizeof obj);
                        if (obj >= 0x10000 && (obj >> 40) < 0x200) hop = 1;
                    }
                }
                uint32_t oid = 0xffffffffU;
                uint8_t comp = 0xff;
                uintptr_t oname = 0;
                if (hop) {
                    memcpy(&oid, (const char *)obj + 0x10, sizeof oid);
                    memcpy(&oname, (const char *)obj + 0x68, sizeof oname);
                    memcpy(&comp, (const char *)disp + 0x1e3, sizeof comp);
                    memcpy(&vp, (const char *)obj, sizeof vp);
                }
                uintptr_t s_b8 = 0, s_c0 = 0, s_c8 = 0, s_d0 = 0;
                if (vp >= 0x10000 && (vp >> 40) < 0x200) {
                    memcpy(&s_b8, (const char *)vp + 0xb8, sizeof s_b8);
                    memcpy(&s_c0, (const char *)vp + 0xc0, sizeof s_c0);
                    memcpy(&s_c8, (const char *)vp + 0xc8, sizeof s_c8);
                    memcpy(&s_d0, (const char *)vp + 0xd0, sizeof s_d0);
                }
                const int m_fbf = qb && s_b8 == qb + (0x1896d7c3cULL - QVM);
                const int m_rdy = qb && s_c0 == qb + (0x189510848ULL - QVM);
                const int m_ien = qb && s_c8 == qb + (0x189509f94ULL - QVM);
                const int m_ste = qb && s_d0 == qb + (0x189511124ULL - QVM);
                const int idok = hop && oid == d0id;
                char gate[300];
                snprintf(gate, sizeof gate,
                         "%s hop=%d obj=0x%llx oid=0x%x idok=%d oname=0x%llx "
                         "matches=%d%d%d%d comp=%d pid=%d",
                         why, hop, (unsigned long long)obj, oid, idok,
                         (unsigned long long)oname, m_fbf, m_rdy, m_ien,
                         m_ste, (unsigned)comp, getpid());
                caller("d0", "h735c-chain", gate);
                int deep = (hop && idok && m_fbf && m_rdy && m_ien && m_ste);
                uintptr_t p248 = 0, conn = 0, fb = 0, p278 = 0;
                uint8_t b6bcd = 0xff, cb1 = 0xff, cb2 = 0xff, cb3 = 0xff,
                        b6658 = 0xff, b6bd5 = 0xff;
                if (deep) {
                    const char *o = (const char *)obj;
                    memcpy(&p248, o + 0x248, sizeof p248);
                    memcpy(&b6bcd, o + 0x6bcd, sizeof b6bcd);
                    memcpy(&conn, o + 0x290, sizeof conn);
                    memcpy(&fb, o + 0x6378, sizeof fb);
                    memcpy(&p278, o + 0x278, sizeof p278);
                    memcpy(&b6658, o + 0x6658, sizeof b6658);
                    memcpy(&b6bd5, o + 0x6bd5, sizeof b6bd5);
                    if (conn >= 0x10000 && (conn >> 40) < 0x200) {
                        memcpy(&cb1, (const char *)conn + 1, sizeof cb1);
                        memcpy(&cb2, (const char *)conn + 2, sizeof cb2);
                        memcpy(&cb3, (const char *)conn + 3, sizeof cb3);
                    }
                }
                snprintf(gate, sizeof gate,
                         "%s deep=%d p248=%d b6bcd=%u ien=%d conn=0x%llx "
                         "cb=%d/%d/%d fb=%d p278=%d b6658=%u b6bd5=%u",
                         why, deep, p248 ? 1 : 0, (unsigned)b6bcd,
                         (p248 && b6bcd) ? 1 : 0, (unsigned long long)conn,
                         cb1, cb2, cb3, fb ? 1 : 0, p278 ? 1 : 0,
                         (unsigned)b6658, (unsigned)b6bd5);
                caller("d0", "h735c-gate", gate);
                uint8_t b39d = 0xff, s288ok = 0;
                uintptr_t tmr = 0;
                if (deep) {
                    memcpy(&node, (const char *)obj + 0x20, sizeof node);
                    if (node >= 0x10000 && (node >> 40) < 0x200) {
                        memcpy(&srv, (const char *)node, sizeof srv);
                        if (srv >= 0x10000 && (srv >> 40) < 0x200) {
                            memcpy(&back, (const char *)srv + 0x60, sizeof back);
                            memcpy(&svp, (const char *)srv, sizeof svp);
                            memcpy(&b39d, (const char *)srv + 0x39d, sizeof b39d);
                            memcpy(&tmr, (const char *)srv + 0x300, sizeof tmr);
                            if (svp >= 0x10000 && (svp >> 40) < 0x200) {
                                uintptr_t ss = 0;
                                memcpy(&ss, (const char *)svp + 0x288, sizeof ss);
                                s288ok = (qb && ss == qb + (0x1896b55dcULL - QVM)) ? 1 : 0;
                            }
                        }
                    }
                }
                snprintf(gate, sizeof gate,
                         "%s node=%d srv=0x%llx back=%d acc=%d b39d=0x%02x "
                         "bit1=%d tmr=%d pid=%d",
                         why, node ? 1 : 0, (unsigned long long)srv,
                         (back == obj) ? 1 : 0, (unsigned)s288ok,
                         (unsigned)b39d, (b39d >> 1) & 1, tmr ? 1 : 0, getpid());
                caller("d0", "h735c-srv", gate);
            }
            /* H735d: self-contained extended walk + server discrimination.
             * Server-class test is offline-proven on this image: the
             * IOMFBServer vtable (symbol 0x1e691a8a0, stored vptr = +0x10)
             * carries IOMFBServer::set_enabled at δ0xc0 and
             * set_next_update at δ0xb8; Server::C2 stores (display, name)
             * at +0x60/+0x68. A word w of the impl struct (the wrapper
             * _initWithCADisplayServer: fills, per §491) whose vtable
             * matches BOTH slots and whose [w+0x60] equals the IOMFBDisplay
             * object proven by the four §490 slot matches, is THE bound
             * server - every deref is guarded, no assumption beyond the
             * getter-bytecode chain of §490. conn bytes 0..3 give the
             * is_ready/isBlanked state word. */
            {
                uintptr_t impl2 = 0, xd = 0, obj3 = 0, conn3 = 0;
                int hop3 = 0;
                memcpy(&impl2, (const char *)(__bridge void *)d0 + 0x8, sizeof impl2);
                if (impl2 >= 0x10000 && (impl2 >> 40) < 0x200) {
                    memcpy(&xd, (const char *)impl2 + 0x40, sizeof xd);
                    if (xd >= 0x10000 && (xd >> 40) < 0x200) {
                        memcpy(&obj3, (const char *)xd + 0x60, sizeof obj3);
                        if (obj3 >= 0x10000 && (obj3 >> 40) < 0x200) {
                            hop3 = 1;
                            memcpy(&conn3, (const char *)obj3 + 0x290, sizeof conn3);
                        }
                    }
                }
                uintptr_t qb2 = 0;
                unsigned int nic2 = _dyld_image_count();
                for (unsigned int ii = 0; ii < nic2; ++ii) {
                    const char *nm2 = _dyld_get_image_name(ii);
                    if (nm2 && strstr(nm2, "QuartzCore.framework/QuartzCore")) {
                        qb2 = (uintptr_t)_dyld_get_image_header(ii);
                        break;
                    }
                }
                const uintptr_t QVM2 = 0x189429000ULL;
                uintptr_t s_en = qb2 ? qb2 + (0x189510768ULL - QVM2) : 0;
                uintptr_t s_nu = qb2 ? qb2 + (0x189509e40ULL - QVM2) : 0;
                uintptr_t srv2 = 0, srvv = 0;
                if (hop3 && s_en && s_nu) {
                    const uintptr_t vlo2 = qb2 + (0x1e6916020ULL - QVM2);
                    const uintptr_t vhi2 = vlo2 + 0x10000;
                    for (int k = 0; k < 10; ++k) {
                        uintptr_t w = 0;
                        memcpy(&w, (const char *)impl2 + k * 8, sizeof w);
                        if (w < obj3 - 0x40000000UL || w > obj3 + 0x40000000UL)
                            continue;
                        uintptr_t vv = 0;
                        memcpy(&vv, (const char *)w, sizeof vv);
                        if (vv < vlo2 || vv >= vhi2) continue;
                        uintptr_t c0 = 0, b8 = 0;
                        memcpy(&c0, (const char *)vv + 0xc0, sizeof c0);
                        memcpy(&b8, (const char *)vv + 0xb8, sizeof b8);
                        if (c0 == s_en && b8 == s_nu) {
                            uintptr_t dd = 0;
                            memcpy(&dd, (const char *)w + 0x60, sizeof dd);
                            if (dd == obj3) { srv2 = w; srvv = vv; break; }
                        }
                    }
                }
                char row[320];
                uint8_t bit2a1 = 0xff;
                uintptr_t xname = 0, clist = 0;
                if (hop3) {
                    memcpy(&bit2a1, (const char *)obj3 + 0x2a1, sizeof bit2a1);
                    memcpy(&xname, (const char *)xd + 0x68, sizeof xname);
                    memcpy(&clist, (const char *)obj3 + 0x20, sizeof clist);
                }
                if (srv2) {
                    uint8_t b0 = 0xff, b1 = 0xff, b2 = 0xff, b3 = 0xff;
                    uint32_t cw0 = 0;
                    uintptr_t tmr2 = 0;
                    uint8_t s39d = 0xff;
                    memcpy(&s39d, (const char *)srv2 + 0x39d, sizeof s39d);
                    memcpy(&tmr2, (const char *)srv2 + 0x300, sizeof tmr2);
                    if (conn3 >= 0x10000 && (conn3 >> 40) < 0x200) {
                        memcpy(&b0, (const char *)conn3 + 0, 1);
                        memcpy(&b1, (const char *)conn3 + 1, 1);
                        memcpy(&b2, (const char *)conn3 + 2, 1);
                        memcpy(&b3, (const char *)conn3 + 3, 1);
                        memcpy(&cw0, (const char *)conn3, sizeof cw0);
                    }
                    snprintf(row, sizeof row,
                             "%s srv=0x%llx svp=0x%llx b39d=0x%02x bit1=%d "
                             "tmr=%d connw=0x%08x cb=%d/%d/%d/%d pid=%d",
                             why, (unsigned long long)srv2,
                             (unsigned long long)srvv, (unsigned)s39d,
                             (s39d >> 1) & 1, tmr2 ? 1 : 0,
                             (unsigned)cw0, b0, b1, b2, b3, getpid());
                    caller("d0", "h735d-srv", row);
                    /* H735g: the §496 tail gates - add_vsync_source is
                     * PROVEN to have executed (its timer store at
                     * IOMFBServer+0x300 is the only writer, tmr=1); the
                     * stall sits inside its post-create chain, gated by
                     * [srv+0x398] (set_vsync_enabled entry), [srv+0x39c]
                     * (idempotence), [d+0x6c19]/[d+0x258]&0x1c00 (fb
                     * delegate), the timing shmem [d+0x6530], and the
                     * timer self-flag [timer+0xc9]. */
                    uintptr_t d60 = 0, tsh = 0;
                    uint8_t b398 = 0xff, b39c = 0xff, b6c19 = 0xff, tc9 = 0xff;
                    uint16_t w258 = 0xffff;
                    memcpy(&d60, (const char *)srv2 + 0x60, sizeof d60);
                    if (d60 >= 0x10000 && (d60 >> 40) < 0x200) {
                        memcpy(&b398, (const char *)srv2 + 0x398, sizeof b398);
                        memcpy(&b39c, (const char *)srv2 + 0x39c, sizeof b39c);
                        memcpy(&tsh, (const char *)d60 + 0x6530, sizeof tsh);
                        memcpy(&b6c19, (const char *)d60 + 0x6c19, sizeof b6c19);
                        memcpy(&w258, (const char *)d60 + 0x258, sizeof w258);
                    }
                    if (tmr2 >= 0x10000 && (tmr2 >> 40) < 0x200)
                        memcpy(&tc9, (const char *)tmr2 + 0xc9, sizeof tc9);
                    uintptr_t fbobj = 0;
                    const char *fbcls = "-";
                    char fbbuf[80];
                    if (d60 >= 0x10000 && (d60 >> 40) < 0x200)
                        memcpy(&fbobj, (const char *)d60 + 0x6378, sizeof fbobj);
                    if (fbobj >= 0x10000 && (fbobj >> 40) < 0x200) {
                        Class fc = object_getClass((__bridge id)(void *)(uintptr_t)fbobj);
                        fbcls = fc ? class_getName(fc) : "?metaless";
                    } else if (fbobj) {
                        snprintf(fbbuf, sizeof fbbuf, "raw:0x%llx",
                                 (unsigned long long)fbobj);
                        fbcls = fbbuf;
                    }
                    const char *cft = "-";
                    char cfbuf[48];
                    char i1[80], i2[80], i3[80];
                    if (fbobj >= 0x10000 && (fbobj >> 40) < 0x200) {
                        @try {
                            NSString *ds = CFBridgingRelease(
                                CFCopyTypeIDDescription(CFGetTypeID(
                                    (CFTypeRef)(void *)(uintptr_t)fbobj)));
                            const char *cs = ds ? [ds UTF8String] : NULL;
                            if (cs) {
                                snprintf(cfbuf, sizeof cfbuf, "%.40s", cs);
                                cft = cfbuf;
                            }
                        } @catch (id e) { cft = "!exc"; }
                    }
                    if (qb2) {
                        int k1 = 0, k2 = 0, k3 = 0;
                        uintptr_t slide = qb2 - QVM2;
                        uintptr_t t1 = h735j_decode(qb2 + (0x18da804e8ULL - QVM2), &k1);
                        uintptr_t t2 = h735j_decode(qb2 + (0x18da805f0ULL - QVM2), &k2);
                        uintptr_t t3 = h735j_decode(qb2 + (0x18da8083cULL - QVM2), &k3);
                        snprintf(i1, sizeof i1, "k%d:0x%llx", k1,
                                 (unsigned long long)(t1 ? t1 - slide : 0));
                        snprintf(i2, sizeof i2, "k%d:0x%llx", k2,
                                 (unsigned long long)(t2 ? t2 - slide : 0));
                        snprintf(i3, sizeof i3, "k%d:0x%llx", k3,
                                 (unsigned long long)(t3 ? t3 - slide : 0));
                    } else {
                        snprintf(i1, sizeof i1, "noqb");
                        snprintf(i2, sizeof i2, "noqb");
                        snprintf(i3, sizeof i3, "noqb");
                    }
                    snprintf(row, sizeof row,
                             "%s s=%u/%u tsh=%d m258=0x%04x c6c19=%u tc9=%d "
                             "fb=0x%llx fbcls=%.24s cf=%.40s",
                             why, (unsigned)b398, (unsigned)b39c,
                             tsh ? 1 : 0, (unsigned)(w258 & 0x1c00),
                             (unsigned)b6c19, (int)tc9,
                             (unsigned long long)fbobj, fbcls, cft);
                    caller("d0", "h735i-tail", row);
                    snprintf(row, sizeof row, "%s is1=%.56s is2=%.56s is3=%.56s",
                             why, i1, i2, i3);
                    caller("d0", "h735j-isl", row);
                    if (qb2) {
                        const uintptr_t sl = qb2 - QVM2;
                        int k4 = 0, k5 = 0, k6 = 0;
                        uintptr_t t4 = h735j_decode(0x1ba64c974ULL + sl, &k4);
                        uintptr_t t5 = h735j_decode(0x1ba64c554ULL + sl, &k5);
                        uintptr_t t6 = h735j_decode(0x1ba64c548ULL + sl, &k6);
                        snprintf(row, sizeof row,
                                 "%s i4=k%d:0x%llx i5=k%d:0x%llx i6=k%d:0x%llx",
                                 why, k4,
                                 (unsigned long long)(t4 ? t4 - sl : 0),
                                 k5,
                                 (unsigned long long)(t5 ? t5 - sl : 0),
                                 k6,
                                 (unsigned long long)(t6 ? t6 - sl : 0));
                        caller("d0", "h735k-alloc", row);
                        static const uintptr_t pool[6] = {
                            0x1ba64c56cULL, 0x1ba64c7d0ULL, 0x1ba64c5fcULL,
                            0x1ba64c518ULL, 0x1ba64c53cULL, 0x1ba64c560ULL
                        };
                        int pk[6];
                        char pp[6][24];
                        for (int q = 0; q < 6; ++q) {
                            pk[q] = 0;
                            uintptr_t tv = h735j_decode(pool[q] + sl, &pk[q]);
                            snprintf(pp[q], sizeof pp[q], "k%d:0x%llx",
                                     pk[q],
                                     (unsigned long long)(tv ? tv - sl : 0));
                        }
                        snprintf(row, sizeof row,
                                 "%s p1=%.20s p2=%.20s p3=%.20s p4=%.20s "
                                 "p5=%.20s p6=%.20s",
                                 why, pp[0], pp[1], pp[2], pp[3], pp[4], pp[5]);
                        caller("d0", "h735l-pool", row);
                        /* H735m: the framework Open-fill chain.
                         * IOMobileFramebufferOpen stores the displayed-
                         * surface struct at fb+0x7c0/0x7c8 (str sites
                         * 1b63d1804/1b63d1814); CopyLayerDisplayedSurface
                         * then reads +0x380 list/+0x388 count from it.
                         * fb+0x10 is the service object GetServiceObject
                         * returns. Five passive words, each range-guarded. */
                        uintptr_t svc = 0, o7c0 = 0, o7c8 = 0, l380 = 0;
                        uint32_t c388 = 0xffffffffU;
                        if (fbobj >= 0x10000 && (fbobj >> 40) < 0x200) {
                            memcpy(&svc, (const char *)fbobj + 0x10, sizeof svc);
                            memcpy(&o7c0, (const char *)fbobj + 0x7c0, sizeof o7c0);
                            memcpy(&o7c8, (const char *)fbobj + 0x7c8, sizeof o7c8);
                            uintptr_t base = o7c0 ? o7c0 : o7c8;
                            if (base >= 0x10000 && (base >> 40) < 0x200) {
                                memcpy(&l380, (const char *)base + 0x380, sizeof l380);
                                memcpy(&c388, (const char *)base + 0x388, sizeof c388);
                            }
                        }
                        snprintf(row, sizeof row,
                                 "%s svc=0x%llx o7c0=0x%llx o7c8=0x%llx "
                                 "list=0x%llx cnt=%u",
                                 why, (unsigned long long)svc,
                                 (unsigned long long)o7c0,
                                 (unsigned long long)o7c8,
                                 (unsigned long long)l380, (unsigned)c388);
                        caller("d0", "h735m-open", row);
                        /* H735n: the two capability-query islands */
                        {
                            int ka = 0, kb = 0;
                            uintptr_t ta = h735j_decode(0x18da80b48ULL + sl, &ka);
                            uintptr_t tb = h735j_decode(0x18da7e8f8ULL + sl, &kb);
                            snprintf(row, sizeof row,
                                     "%s q1=k%d:0x%llx q2=k%d:0x%llx",
                                     why, ka,
                                     (unsigned long long)(ta ? ta - sl : 0),
                                     kb,
                                     (unsigned long long)(tb ? tb - sl : 0));
                            caller("d0", "h735n-cap", row);
                        }
                        /* H736: runtime comparison for the capability gate.
                         * The narrowest verified site is the single QC bl to
                         * island 0x18da80b48 (= _MGGetBoolAnswer, H735n q1) at
                         * 0x189683a2c inside the dispatch_once block that is
                         * the only writer of the global capability byte.
                         * Replace that bl with mov w0,#1 (0x52800000|1<<10)
                         * so QC's own init caches true; every other MG call
                         * site stays untouched.  Raw answer measured live. */
                        {
                            uintptr_t gaddr = qb2 + (0x1ed7aba90ULL - QVM2);
                            uintptr_t site = qb2 + (0x189683a2cULL - QVM2);
                            uint32_t ins = 0;
                            memcpy(&ins, (const char *)site, sizeof ins);
                            int isbl = (ins & 0xFC000000u) == 0x94000000u;
                            const char *sp = isbl ? "no" : "skip!";
                            uint8_t b0 = 0xff, b1 = 0xff, c0 = 0xff, c1 = 0xff;
                            uint32_t m32 = 0;
                            memcpy(&b0, (const char *)gaddr, sizeof b0);
                            memcpy(&c0, (const char *)d60 + 0x6c19, sizeof c0);
                            memcpy(&m32, (const char *)d60 + 0x258, sizeof m32);
                            if (isbl) {
                                const uintptr_t pg = site & ~(uintptr_t)0x3FFF;
                                kern_return_t kr = vm_protect(
                                    mach_task_self(), (vm_address_t)pg, 0x4000,
                                    0,
                                    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                                if (kr == KERN_SUCCESS) {
                                    const uint32_t movw = 0x52800000u | (1u << 10);
                                    memcpy((char *)site, &movw, sizeof movw);
                                    vm_protect(mach_task_self(),
                                               (vm_address_t)pg, 0x4000, 0,
                                               VM_PROT_READ | VM_PROT_EXECUTE);
                                } else {
                                    sp = "vmp";
                                }
                                uint32_t ins2 = 0;
                                memcpy(&ins2, (const char *)site, sizeof ins2);
                                sp = (ins2 == (0x52800000u | (1u << 10)))
                                         ? "yes"
                                         : "wr!";
                            }
                            int kz = 0;
                            uintptr_t tz = h735j_decode(
                                0x18da80b48ULL + sl, &kz);
                            int orig = (kz != 1) ? -3 : -1;
                            @try {
                                CFStringRef kf = CFStringCreateWithCString(
                                    NULL, "DeviceSupportsFrameSynchronousBrightness",
                                    kCFStringEncodingUTF8);
                                if (kf && tz) {
                                    orig = (int)((unsigned char (*)(CFStringRef))tz)(kf);
                                    CFRelease(kf);
                                }
                            } @catch (id e) { orig = -2; }
                            memcpy(&b1, (const char *)gaddr, sizeof b1);
                            if (b1 == 0) {
                                char one = 1;
                                memcpy((char *)gaddr, &one, sizeof one);
                                memcpy(&b1, (const char *)gaddr, sizeof b1);
                            }
                            memcpy(&c1, (const char *)d60 + 0x6c19, sizeof c1);
                            if (c1 == 0) {
                                char one = 1;
                                memcpy((char *)d60 + 0x6c19, &one, sizeof one);
                                memcpy(&c1, (const char *)d60 + 0x6c19, sizeof c1);
                            }
                            int k6 = 0;
                            uintptr_t t6 = h735j_decode(
                                qb2 + (0x18da80650ULL - QVM2), &k6);
                            snprintf(row, sizeof row,
                                     "%s orig=%d site=%s ins=0x%08x "
                                     "a90=0x%02x %d>%d c6c19=0x%02x %d>%d "
                                     "m258=0x%08x isl650=k%d:0x%llx",
                                     why, orig, sp, ins,
                                     (unsigned)b0, (int)b0, (int)b1,
                                     (unsigned)c0, (int)c0, (int)c1,
                                     (unsigned)m32, k6,
                                     (unsigned long long)(t6 ? t6 - sl : 0));
                            caller("d0", "h736-cap", row);
                        }
                        /* H737: passive dispatcher-variant census on the
                         * verified fb object only.  The Enable/Disable/
                         * SetIdleBufferEvent wrappers tail-branch through
                         * [fb+0x8d8/0x8e0/0x8e8]; IOMobileFramebufferOpen
                         * installs EITHER the benchmark block
                         * (0x1b63d5be0/be8/c00) OR the kern block
                         * (0x1b63d63d0/6450/64d4, kern_EnableNotifications
                         * = the real IOConnect selector-72 sender).
                         * Also read the two bc-library prerequisites from
                         * the SetBrightnessControlCallback gate.  No call,
                         * no write: five passive range-guarded words. */
                        {
                            uintptr_t v838 = 0, v840 = 0, v8d8 = 0, v8e0 = 0, v8e8 = 0;
                            if (fbobj >= 0x10000 && (fbobj >> 40) < 0x200) {
                                memcpy(&v838, (const char *)fbobj + 0x838, sizeof v838);
                                memcpy(&v840, (const char *)fbobj + 0x840, sizeof v840);
                                memcpy(&v8d8, (const char *)fbobj + 0x8d8, sizeof v8d8);
                                memcpy(&v8e0, (const char *)fbobj + 0x8e0, sizeof v8e0);
                                memcpy(&v8e8, (const char *)fbobj + 0x8e8, sizeof v8e8);
                            }
                            snprintf(row, sizeof row,
                                     "%s fb=0x%llx 838=%d 840=%d "
                                     "8d8c=0x%llx 8e0c=0x%llx 8e8c=0x%llx "
                                     "kern=%d bench=%d",
                                     why, (unsigned long long)fbobj,
                                     v838 ? 1 : 0, v840 ? 1 : 0,
                                     (unsigned long long)(v8d8 ? v8d8 - sl : 0),
                                     (unsigned long long)(v8e0 ? v8e0 - sl : 0),
                                     (unsigned long long)(v8e8 ? v8e8 - sl : 0),
                                     (v8e0 && (v8e0 - sl) == 0x1b63d6450ULL) ? 1 : 0,
                                     (v8e0 && (v8e0 - sl) == 0x1b63d5be8ULL) ? 1 : 0);
                            caller("d0", "h737-dsp", row);
                        }
                        /* H740: five passive words separating the two
                         * remaining display-timer hypotheses.
                         * CADisplayTimerAddToRunLoop arms ONLY when
                         * vtable+0x180(srv) yields a runloop and mode is
                         * set; on arm it writes deadline [timer+0xe0],
                         * toggles [timer+0xc8] around mk_timer_arm_leeway,
                         * holds the mk_timer port name at [timer+0x78],
                         * posts [timer+0xc0] after attach;
                         * [srv+0x39d] bit1 selects timer vs Enable branch.
                         * Zero calls, zero writes. */
                        {
                            uintptr_t t78 = 0, tc0 = 0, te0 = 0;
                            uint8_t tc8 = 0xff, b39d = 0xff;
                            if (tmr2 >= 0x10000 && (tmr2 >> 40) < 0x200) {
                                memcpy(&t78, (const char *)tmr2 + 0x78, sizeof t78);
                                memcpy(&tc0, (const char *)tmr2 + 0xc0, sizeof tc0);
                                memcpy(&te0, (const char *)tmr2 + 0xe0, sizeof te0);
                                memcpy(&tc8, (const char *)tmr2 + 0xc8, sizeof tc8);
                            }
                            if (srv2 >= 0x10000 && (srv2 >> 40) < 0x200)
                                memcpy(&b39d, (const char *)srv2 + 0x39d, sizeof b39d);
                            uintptr_t r370 = 0, q6e0 = 0, q6e8 = 0, q710 = 0,
                                    q6d8 = 0;
                            if (srv2 >= 0x10000 && (srv2 >> 40) < 0x200)
                                memcpy(&r370, (const char *)srv2 + 0x370,
                                       sizeof r370);
                            if (fbobj >= 0x10000 && (fbobj >> 40) < 0x200) {
                                memcpy(&q6e0, (const char *)fbobj + 0x6e0, sizeof q6e0);
                                memcpy(&q6e8, (const char *)fbobj + 0x6e8, sizeof q6e8);
                                memcpy(&q710, (const char *)fbobj + 0x710, sizeof q710);
                                memcpy(&q6d8, (const char *)fbobj + 0x6d8, sizeof q6d8);
                            }
                            snprintf(row, sizeof row,
                                     "%s tmr=0x%llx 78=0x%llx e0=0x%llx "
                                     "c8=%u c0=0x%llx 39d=0x%02x 370=%llu "
                                     "6e0=%d 6e8=%d 710=0x%llx 6d8=0x%llx",
                                     why, (unsigned long long)tmr2,
                                     (unsigned long long)t78,
                                     (unsigned long long)te0,
                                     (unsigned)tc8, (unsigned long long)tc0,
                                     (unsigned)b39d,
                                     (unsigned long long)r370,
                                     q6e0 ? 1 : 0, q6e8 ? 1 : 0,
                                     (unsigned long long)q710,
                                     (unsigned long long)q6d8);
                            caller("d0", "h740-tmr", row);
                        }
                        /* H747c: BOUNDED metadata point-queries on the
                         * census-already-alive objects only (gate
                         * preference over full enumeration): the d0
                         * window-server display object, the fb CF
                         * object, and the plugin own queue stub as
                         * POSITIVE CONTROL. Per probe: concrete class
                         * + superclass + the real IMP (image+offset
                         * via dladdr) of commit:/present:/newCommand
                         * Buffer. No method replaced, no new thread,
                         * once per boot; pre/post checkpoints bound
                         * the blast radius. */
                        {
                            static int h747_done;
                            if (!h747_done) {
                                h747_done = 1;
                                caller("h747", "pre", "start");
                                Class pcls[3];
                                const char *pnm[3] = { "d0", "fb",
                                    "pluginq" };
                                pcls[0] = Nil; /* obj3 is C++ (vptr); class probe skipped */
                                pcls[1] = (fbobj >= 0x10000
                                    && (fbobj >> 40) < 0x200)
                                    ? object_getClass((__bridge id)(void *)(uintptr_t)fbobj)
                                    : Nil;
                                pcls[2] = gQueueInstance
                                    ? object_getClass(gQueueInstance)
                                    : Nil;
                                for (int pi = 0; pi < 3; ++pi) {
                                    char det[300];
                                    int at;
                                    Class c = pcls[pi];
                                    at = snprintf(det, sizeof det,
                                        "%s cls=%.48s sup=%.48s",
                                        pnm[pi],
                                        c ? class_getName(c) : "Nil",
                                        (c && class_getSuperclass(c))
                                            ? class_getName(
                                                class_getSuperclass(c))
                                            : "-");
                                    if (!c) {
                                        caller("h747", "probe", det);
                                        continue;
                                    }
                                    SEL sels[3] = { @selector(commit),
                                        @selector(present),
                                        @selector(newCommandBuffer) };
                                    const char *sn[3] = { "commit",
                                        "present", "ncb" };
                                    for (int mi = 0; mi < 3; ++mi) {
                                        Method mm =
                                            class_getInstanceMethod(c,
                                                sels[mi]);
                                        if (!mm) {
                                            at += snprintf(det + at,
                                                sizeof det - (size_t)at,
                                                " %s=-", sn[mi]);
                                            continue;
                                        }
                                        void *imp = (void *)
                                            method_getImplementation(mm);
                                        struct NativeDlInfo di;
                                        if (imp && dladdr(imp, &di)
                                            && di.dli_fbase)
                                            at += snprintf(det + at,
                                                sizeof det - (size_t)at,
                                                " %s=+0x%lx@%.20s",
                                                sn[mi],
                                                (unsigned long)
                                                    ((uintptr_t)imp
                                                     - (uintptr_t)
                                                        di.dli_fbase),
                                                di.dli_fname
                                                    ? (strrchr(
                                                        di.dli_fname,
                                                        (char)47)
                                                        ? strrchr(
                                                            di.dli_fname,
                                                            (char)47)
                                                            + 1
                                                        : di.dli_fname)
                                                    : "?");
                                        else
                                            at += snprintf(det + at,
                                                sizeof det - (size_t)at,
                                                " %s=?", sn[mi]);
                                    }
                                    caller("h747", "probe", det);
                                    char edet[220];
                                    int eat = snprintf(edet, sizeof edet,
                                        "%s:", pnm[pi]);
                                    for (int mi = 0; mi < 3; ++mi) {
                                        Method mm2 =
                                            class_getInstanceMethod(c,
                                                sels[mi]);
                                        const char *te = mm2
                                            ? method_getTypeEncoding(mm2)
                                            : NULL;
                                        eat += snprintf(edet + (eat > 0 ? eat : 0),
                                            sizeof edet - (size_t)(eat > 0 ? eat : 0),
                                            " %s=%.10s", sn[mi],
                                            te ? te : "-");
                                    }
                                    caller("h747", "enc", edet);
                                }
                                {
                                    void *h = dlopen(
                                        "/System/Library/Frameworks/IOSurface.framework/IOSurface",
                                        1);
                                    unsigned long tidv = 0;
                                    uint32_t sidv = 0;
                                    int ok = 0;
                                    if (h) {
                                        unsigned long (*gt)(void) =
                                            (unsigned long(*)(void))
                                                dlsym(h, "IOSurfaceGetTypeID");
                                        unsigned (*gi)(const void*) =
                                            (unsigned(*)(const void*))
                                                dlsym(h, "IOSurfaceGetID");
                                        if (gt && gi && fbobj >= 0x10000
                                            && (fbobj >> 40) < 0x200) {
                                            tidv = gt();
                                            if (CFGetTypeID((CFTypeRef)
                                                (void *)(uintptr_t)fbobj)
                                                == (CFTypeID)tidv) {
                                                sidv = gi((const void*)
                                                    (uintptr_t)fbobj);
                                                ok = 1;
                                            }
                                        }
                                    }
                                    char sd[120];
                                    snprintf(sd, sizeof sd,
                                        "fb tid=%lu match=%d id=%u",
                                        tidv, ok, sidv);
                                    caller("h747", "sid", sd);
                                }
                                caller("h747", "post", "done");
                            }
                        }
                    }
                }
                snprintf(row, sizeof row,
                         "%s hop=%d srv2=%d obj=0x%llx 2a1=0x%02x "
                         "oname=0x%llx clist=0x%llx",
                         why, hop3, srv2 ? 1 : 0,
                         (unsigned long long)obj3, (unsigned)bit2a1,
                         (unsigned long long)xname,
                         (unsigned long long)clist);
                caller("d0", "h735d-ctx", row);
            }
            /* H292: the display has no context while two exist.  Describe each one:
             * its id, client port, layer class, layer bounds, sublayer count and whether
             * the layer already carries contents.  Read-only. */
            for (unsigned long long i = 0; all && i < nctx && i < 3; ++i) {
                id ctx = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(all, @selector(objectAtIndex:), i);
                const uint32_t cid = observer_u32(ctx, "contextId", UINT32_MAX);
                const uint32_t ctxDisplayId = observer_u32(ctx, "displayId", UINT32_MAX);
                const uint32_t displayMask = observer_u32(ctx, "displayMask", UINT32_MAX);
                id clay = observer_object(ctx, "layer");
                id renderContext = observer_object(ctx, "renderContext");
                const unsigned long long subs = observer_u64(observer_object(clay, "sublayers"), "count", 0);
                id contents = observer_object(clay, "contents");
                const CGRect cb = observer_rect(clay, "bounds", CGRectMake(0, 0, 0, 0));
                unsigned nodes_with_contents = 0;
                unsigned visited = 0;
                if (clay) {
                    dump_layer_tree(clay, 0, &visited, &nodes_with_contents);
                    /* H747F: per-dump walk coverage row (first 8 dumps):
                     * distinguishes 'tree walked, zero content nodes' from
                     * 'walk never reached content'. */
                    if (gH747WalkRows < 8) {
                        gH747WalkRows++;
                        char wd[96];
                        snprintf(wd, sizeof wd,
                            "walk#%u ctx=0x%x visited=%u contents=%u",
                            gH747WalkRows, cid, visited,
                            nodes_with_contents);
                        caller("h747", "walk", wd);
                    }
                }
                observe_context_state(why, srv, cid, ctxDisplayId, displayMask,
                                      (uintptr_t) clay, (unsigned) subs,
                                      visited, nodes_with_contents);
                char line[240];
                snprintf(line, sizeof line,
                         "ctx[%llu] id=0x%x displayId=0x%x mask=0x%x layer=%.28s subs=%llu rootContents=%.28s renderContext=%.24s bounds=%.0fx%.0f",
                         i, cid, ctxDisplayId, displayMask, clay ? object_getClassName(clay) : "-", subs,
                         contents ? object_getClassName(contents) : "-",
                         renderContext ? object_getClassName(renderContext) : "-",
                         cb.size.width, cb.size.height);
                caller("srv", "ctx", line);
            }
            /* H659: the same inventory, shaped for this log channel.
             *
             * H658 emitted up to 25 ordinary lines in one burst and none of them arrived
             * while the channel was dropping with reason=4. This puts the whole answer in
             * one priority line, which uses a reserved slot, and repeats it on the first
             * three passes so at least one lands inside the retained window. */
            {
                /* H669: memory only.  This block runs from the bundle constructor, before the
                 * accelerator connection exists, so anything printed here is dropped.  The
                 * numbers are read out on the Q path's srvpub line instead, and the strncat
                 * name building goes with it, which removes the underflow risk in its length
                 * arithmetic. */
                if (!gEInventoryRan) {
                    gEInventoryRan = 1;
                    sample_class_inventory(&gEInventoryTotal, &gEInventoryMatched,
                                           &gEInventoryList);
                }
            }
            /* H294's setContext: attempt is intentionally retired.  H416 is an
             * observation-only candidate and must not bind a context, mutate the
             * display, create a layer or synthesize a submission. */
            /* H296: the bind failed because setContext: does not exist on the display.
             * Dump the display and CAContext method tables once and ask the server what it
             * thinks of each context id, so the next attempt uses a real selector. */
            static bool tablesDumped;
            if (!tablesDumped && d0) {
                tablesDumped = true;
                dump_class("d0", d0);
                static const char *bindWords[] = {
                    "ontext", "isplay", "erver", "ayer", "ttach", "resent", "alid", "ack"
                };
                dump_methods("d0", object_getClass(d0), bindWords,
                             (unsigned) (sizeof bindWords / sizeof bindWords[0]));
                if (all && nctx > 0) {
                    id c0 = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(all, @selector(objectAtIndex:), 0);
                    if (c0) {
                        dump_class("c0", c0);
                        dump_methods("c0", object_getClass(c0), bindWords,
                                     (unsigned) (sizeof bindWords / sizeof bindWords[0]));
                    }
                }
            }
            caller("srv", "bind", "skipped-observer-only");
        }
        caller("disp", "observe-only", why);
        return;

#if 0
        /* Retired diagnostic renderer.  Kept in history for auditability, but
         * compiled out so it cannot create layers, fill IOSurfaces or present. */
        id layer = ((id (*)(id, SEL)) objc_msgSend)(((id (*)(id, SEL)) objc_msgSend)(layerClass, @selector(alloc)), @selector(init));
        if (!layer) {
            caller("disp", why, "layer=nil");
            return;
        }
        if (device) {
            ((void (*)(id, SEL, id)) objc_msgSend)(layer, @selector(setDevice:), device);
        }
        const SEL setScale = NSSelectorFromString(@"setContentsScale:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setScale)) {
            ((void (*)(id, SEL, double)) objc_msgSend)(layer, setScale, 3.0);
        }
        /* The layer has to cover the display in the display's own coordinates.  Those
         * are pixels (1080x1920 measured), while CAMetalLayer geometry is points, and
         * drawableSize = bounds x contentsScale.  With scale 3 that would ask for a
         * 3240x5760 drawable, so the pixel size is pinned explicitly instead. */
        const CGRect frame = bounds.size.width > 0 ? bounds : CGRectMake(0, 0, 360, 640);
        const SEL setFrame = NSSelectorFromString(@"setFrame:");
        const SEL setBounds = NSSelectorFromString(@"setBounds:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setFrame)) {
            ((void (*)(id, SEL, CGRect)) objc_msgSend)(layer, setFrame, frame);
        } else if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setBounds)) {
            ((void (*)(id, SEL, CGRect)) objc_msgSend)(layer, setBounds, CGRectMake(0, 0, frame.size.width, frame.size.height));
        }
        const SEL setOpaque = NSSelectorFromString(@"setOpaque:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setOpaque)) {
            ((void (*)(id, SEL, BOOL)) objc_msgSend)(layer, setOpaque, YES);
        }
        const SEL setGravity = NSSelectorFromString(@"setContentsGravity:");
        if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setGravity)) {
            ((void (*)(id, SEL, id)) objc_msgSend)(layer, setGravity, @"resizeAspect");
        }
        /* Pin the pixel size so contentsScale cannot inflate it (H272o bug 1). */
        const SEL setDrawable = NSSelectorFromString(@"setDrawableSize:");
        const BOOL hasDrawableSize = ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setDrawable);
        if (hasDrawableSize) {
            ((void (*)(id, SEL, CGSize)) objc_msgSend)(layer, setDrawable, CGSizeMake(1080, 1920));
        }

        /* Attach.  addSublayer: on the display's own layer is preferred: the context's
         * -setLayer: would replace the root and is the more invasive of the two. */
        bool attached = false;
        const SEL addSublayer = NSSelectorFromString(@"addSublayer:");
        if (root && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(root, @selector(respondsToSelector:), addSublayer)) {
            @try { ((void (*)(id, SEL, id)) objc_msgSend)(root, addSublayer, layer); attached = true; }
            @catch (NSException *exception) { caller("disp", "sublayer", "exception"); }
        }
        if (!attached && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(context, @selector(respondsToSelector:), NSSelectorFromString(@"setLayer:"))) {
            @try { ((void (*)(id, SEL, id)) objc_msgSend)(context, NSSelectorFromString(@"setLayer:"), layer); attached = true; }
            @catch (NSException *exception) { caller("disp", "setLayer", "exception"); }
        }
        snprintf(detail, sizeof detail, "%s attached=%d frame=%.0fx%.0f opaque=1", why, attached ? 1 : 0,
                 frame.size.width, frame.size.height);
        caller("disp", "attach", detail);
        if (attached) {
            attachedOnce = true;
        }
        if (!attached) {
            /* H272m: keep going anyway.  presentSurface: does not need a layer, so a
             * failed attach must not stop the direct-present path below. */
            caller("disp", "attach", "none, continue");
        }

        /* H272o bug 2: a nil drawable must not end the walk - allContexts below needs no
         * drawable at all, and one failed nextDrawable would otherwise hide both new
         * paths again (exactly what cost H272m a round). */
        id drawable = nil;
        @try { drawable = ((id (*)(id, SEL)) objc_msgSend)(layer, @selector(nextDrawable)); }
        @catch (NSException *exception) { caller("disp", "drawable", "exception"); }
        if (!drawable) {
            caller("disp", "drawable", "nil, continue");
        }
        id texture = nil;
        const SEL textureSel = NSSelectorFromString(@"texture");
        if (drawable && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(drawable, @selector(respondsToSelector:), textureSel)) {
            texture = ((id (*)(id, SEL)) objc_msgSend)(drawable, textureSel);
        }
        void *surface = NULL;
        if (texture && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(texture, @selector(respondsToSelector:), @selector(iosurface))) {
            surface = (void *) (uintptr_t) [texture iosurface];
        }
        unsigned long long filled = 0;
        void *(*surfaceBase)(void *) = (void *(*)(void *)) dlsym(RTLD_DEFAULT, "IOSurfaceGetBaseAddress");
        size_t (*surfaceAlloc)(void *) = (size_t (*)(void *)) dlsym(RTLD_DEFAULT, "IOSurfaceGetAllocSize");
        if (surface && surfaceBase && surfaceAlloc) {
            void *base = surfaceBase(surface);
            const size_t bytes = surfaceAlloc(surface);
            if (base && bytes) {
                /* H272o bug 3: 0x80 per byte is alpha=0x80.  Fill 0xFF808080 words:
                 * RGB symmetric, alpha always 0xFF.
                 * H272p: 1 MiB chunks, one line per chunk.  The whole 8 MiB took 6.5 s
                 * (device memory speed), so the chunk timeline shows whether a block
                 * stalls and where, instead of a single opaque timestamp. */
                uint32_t *words = (uint32_t *) base;
                const size_t count = bytes / 4;
                const size_t chunk = (1024u * 1024u) / 4u;
                unsigned chunkNo = 0;
                for (size_t i = 0; i < count; i += chunk) {
                    const size_t end = (i + chunk < count) ? i + chunk : count;
                    for (size_t k = i; k < end; k++) {
                        words[k] = 0xFF404040u;
                    }
                    if (chunkNo < 10) {
                        snprintf(detail, sizeof detail, "%s chunk=%u off=%u", why, chunkNo,
                                 (unsigned) (i * 4u));
                        caller("disp", "fillchunk", detail);
                    }
                    chunkNo++;
                }
                filled = (unsigned long long) bytes;
            }
        }
        const CGSize filledSize = ((CGSize (*)(id, SEL)) objc_msgSend)(layer, @selector(drawableSize));
        snprintf(detail, sizeof detail, "%s surface=%d bytes=%llu ds=%.0fx%.0f",
                 why, surface ? 1 : 0, filled, filledSize.width, filledSize.height);
        caller("disp", "fill", detail);
        /* H272x: route the same surface through the display driver's GPU hand-off
         * (sheng-fb-gpu=1).  It is the existing 0x7000 MODE / 0x7001 PRESENT pair that
         * the bridge plugin already uses; here it runs from the display walk. */
        if (surface) {
            offer_surface_to_display(surface, "gpu");
        }

        /* H272m path 1: hand the filled surface straight to the display.  This is the
         * shortest route to the panel and does not involve any CA context, layer tree
         * or compositor pass.  Options are passed as an empty dictionary first; the
         * answer (accepted / exception / no-such-selector) is the whole point. */
        phase_fill(surface, 0xFFA0A0A0u, "after-enter");
        caller("disp", "presentsurface", "enter");
        if (surface) {
            const SEL presentSel = NSSelectorFromString(@"presentSurface:withOptions:");
            if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(display, @selector(respondsToSelector:), presentSel)) {
                @try {
                    ((void (*)(id, SEL, id, id)) objc_msgSend)(display, presentSel, (__bridge id) surface, @{});
                    caller("disp", "presentsurface", "sent");
                } @catch (NSException *exception) {
                    char reason[110];
                    snprintf(reason, sizeof reason, "exception %.90s",
                             exception.reason ? [exception.reason UTF8String] : "?");
                    caller("disp", "presentsurface", reason);
                }
            } else {
                caller("disp", "presentsurface", "no-selector");
            }
        } else {
            caller("disp", "presentsurface", "no-surface");
        }

        /* Phase colour 3: everything after the present returned. */
        phase_fill(surface, 0xFFF0F0F0u, "after-present");

        /* H272m path 2: enumerate existing contexts.  +allContexts answers whether the
         * render server keeps any client context at all; if one exists, its -layer is a
         * real mount point even though the display object has none. */
        {
            Class ctxClass = NSClassFromString(@"CAContext");
            const SEL allSel = NSSelectorFromString(@"allContexts");
            id all = nil;
            if (ctxClass && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(ctxClass, @selector(respondsToSelector:), allSel)) {
                @try { all = ((id (*)(id, SEL)) objc_msgSend)(ctxClass, allSel); }
                @catch (id ignored) { all = nil; }
            }
            const unsigned long long n = all ? ((unsigned long long (*)(id, SEL)) objc_msgSend)(all, @selector(count)) : 0;
            snprintf(detail, sizeof detail, "%s allctx=%llu cls=%d sel=%d", why, all ? n : 0ULL,
                     ctxClass ? 1 : 0,
                     (ctxClass && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(ctxClass, @selector(respondsToSelector:), allSel)) ? 1 : 0);
            caller("disp", "allcontexts", detail);
            for (unsigned long long i = 0; all && i < n && i < 2; i++) {
                id ctx = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(all, @selector(objectAtIndex:), i);
                id root = nil;
                const SEL layerSel = NSSelectorFromString(@"layer");
                if (ctx && ((BOOL (*)(id, SEL, SEL)) objc_msgSend)(ctx, @selector(respondsToSelector:), layerSel)) {
                    root = ((id (*)(id, SEL)) objc_msgSend)(ctx, layerSel);
                }
                snprintf(detail, sizeof detail, "%s ctx[%llu]=%d root=%d rootcls=%.30s", why, i,
                         ctx ? 1 : 0, root ? 1 : 0, root ? object_getClassName(root) : "-");
                caller("disp", "allcontexts", detail);
                if (root) {
                    const SEL sublayersSel = NSSelectorFromString(@"sublayers");
                    id sublayers = nil;
                    if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(root, @selector(respondsToSelector:), sublayersSel)) {
                        @try { sublayers = ((id (*)(id, SEL)) objc_msgSend)(root, sublayersSel); }
                        @catch (NSException *exception) { sublayers = nil; }
                    }
                    const unsigned long long have = sublayers
                        ? ((unsigned long long (*)(id, SEL)) objc_msgSend)(sublayers, @selector(count)) : 0;
                    CGRect rb = CGRectMake(0, 0, 0, 0);
                    const SEL boundsSel = NSSelectorFromString(@"bounds");
                    if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(root, @selector(respondsToSelector:), boundsSel)) {
                        rb = ((CGRect (*)(id, SEL)) objc_msgSend)(root, boundsSel);
                    }
                    snprintf(detail, sizeof detail, "%s ctx[%llu] sublayers=%llu bounds=%.0fx%.0f", why, i,
                             have, rb.size.width, rb.size.height);
                    caller("disp", "allcontexts", detail);
                }
            }
        }

        /* Two paths to the panel: the drawable's own present, and -setContents: with the
         * surface, which is what a plain CALayer would use.  Either landing on the panel
         * answers the question. */
        @try {
            ((void (*)(id, SEL)) objc_msgSend)(drawable, @selector(present));
            caller("disp", "present", "sent");
        } @catch (NSException *exception) {
            caller("disp", "present", "exception");
        }
        if (surface) {
            const SEL setContents = NSSelectorFromString(@"setContents:");
            if (((BOOL (*)(id, SEL, SEL)) objc_msgSend)(layer, @selector(respondsToSelector:), setContents)) {
                @try {
                    ((void (*)(id, SEL, id)) objc_msgSend)(layer, setContents, (__bridge id) surface);
                    caller("disp", "contents", "set");
                } @catch (NSException *exception) {
                    caller("disp", "contents", "exception");
                }
            }
        }
#endif
    } @catch (NSException *exception) {
        char detail[170];
        snprintf(detail, sizeof detail, "%s exception %.80s: %.50s", why,
                 exception.name ? [exception.name UTF8String] : "?",
                 exception.reason ? [exception.reason UTF8String] : "?");
        caller("disp", why, detail);
    }
}

/* H272f: drive the display walk from bundle load, not from device init.  The last
 * three runs died at ~157-209 s while the Metal device was only built at 213-289 s,
 * so a device-init-scheduled probe can never be reached.  Five attempts, 30 s apart,
 * all before the death window. */
/* H754 file-scope state. H753 lesson: the want-index print hid which names ACTUALLY
 * matched - class_getInstanceMethod(start) then proved start absent on both classes, so the
 * H752 reading was wrong. H754 (a) dumps the COMPLETE own-selector lists and (b) hooks every
 * own method whose selector is in the entry-point set through one generic trampoline that
 * dispatches by _cmd against a captured table; log-then-forward, per-entry cap 8, max 8 entries. */
struct H754Entry { Class cls; SEL sel; IMP orig; volatile unsigned hits; } gH754[8];
static unsigned gH754Count;
static void h754_tramp(id self, SEL _cmd)
{
    for (unsigned i = 0; i < gH754Count; ++i) {
        if (gH754[i].sel != _cmd) continue;
        if (gH754[i].hits < 8u) {
            gH754[i].hits++;
            char b[160];
            snprintf(b, sizeof b, "enter n=%u self=%p cls=%.40s",
                     (unsigned)gH754[i].hits, (__bridge void *)self,
                     object_getClassName(self));
            caller("h754", sel_getName(_cmd), b);
        }
        if (gH754[i].orig)
            ((void (*)(id, SEL))gH754[i].orig)(self, _cmd);
        return;
    }
}
static bool h754_wanted(SEL s)
{
    const char *n = sel_getName(s);
    if (!n) return false;
    static const char *exact[] = {"start", "setPaused:", "setEnabled:",
                                  "addToRunLoop:forMode:", "setFrameInterval:",
                                  "setPreferredFramesPerSecond:", "_start", "startAnimation"};
    for (unsigned k = 0; k < 8; ++k) if (!strcmp(n, exact[k])) return true;
    return !strncmp(n, "start", 5) && (n[5] == 0 || n[5] == ':' || (unsigned)(n[5] - 'a') < 26u);
}
/* H756: CAWindowServer update-request callback census + hook.
 * Static selector refs are unresolvable in this DSC extraction (chained fixups), so
 * discovery is RUNTIME: method presence + type encoding (return v/id and third-element
 * @ vs raw pointer decide the safe forwarder), then log-then-forward. A getter read at
 * install records the CURRENT callback value. */
struct H756Slot { SEL sel; IMP orig; volatile unsigned hits; bool argIsObject; } gH756[4];
static unsigned gH756Count;
static void h756_void1(id self, SEL _cmd, void *a1)
{
    for (unsigned i = 0; i < gH756Count; ++i) {
        if (gH756[i].sel != _cmd || !gH756[i].orig) continue;
        if (gH756[i].hits < 6u) {
            gH756[i].hits++;
            char b[200];
            int u = snprintf(b, sizeof b, "set n=%u self=%p arg=%p",
                             (unsigned)gH756[i].hits, (__bridge void *)self, a1);
            if (gH756[i].argIsObject && a1 && (uintptr_t)a1 >= 0x100000000ULL
                && (uintptr_t)a1 <= 0x8000000000ULL)
                snprintf(b + u, sizeof b - u, " argcls=%.40s",
                         object_getClassName((__bridge id)a1));
            caller("h756", sel_getName(_cmd), b);
        }
        ((void (*)(id, SEL, void *))gH756[i].orig)(self, _cmd, a1);
        return;
    }
}

/* H758: the modern sync-wiring surface on CAWindowServerDisplay, discovered live in H757
 * (own=243, registerForSyncNotifications:withBlock: in the head rows). Hooks are installed
 * ONLY after the runtime type encoding matches the expected shape, so forwarding signatures
 * are never guessed: v16@0:8 -> void0; v24@0:8d16 -> double; v24@0:8@16 -> object1;
 * v32@0:8@16@?24 -> object1+block. Log-then-forward, cap 6/entry. _impl ivar scan at install
 * times the CURRENT sync state to bound the pre-load blind window (d0 exists by 358s, load ~365s). */
struct H758Slot { SEL sel; int kind; IMP orig; volatile unsigned hits; } gH758[6];
static unsigned gH758Count;
static void h758_fire(int slot, id self, void *a1, void *a2)
{
    if (gH758[slot].hits < 6u) {
        gH758[slot].hits++;
        char b[200];
        int u = snprintf(b, sizeof b, "fire n=%u self=%p", (unsigned)gH758[slot].hits,
                         (__bridge void *)self);
        if (gH758[slot].kind >= 2 && a1 && (uintptr_t)a1 >= 0x100000000ULL
            && (uintptr_t)a1 <= 0x8000000000ULL)
            u += snprintf(b + u, sizeof b - u, " a1=%.30s", object_getClassName((__bridge id)a1));
        if (gH758[slot].kind == 4 && a2 && (uintptr_t)a2 >= 0x100000000ULL
            && (uintptr_t)a2 <= 0x8000000000ULL)
            snprintf(b + u, sizeof b - u, " blk=%.30s", object_getClassName((__bridge id)a2));
        caller("h758", sel_getName(gH758[slot].sel), b);
    }
}
static void h758_t0(id self, SEL _cmd)
{
    for (unsigned i = 0; i < gH758Count; ++i) if (gH758[i].sel == _cmd) {
        h758_fire((int)i, self, NULL, NULL);
        if (gH758[i].orig) ((void (*)(id, SEL))gH758[i].orig)(self, _cmd);
        return;
    }
}
static void h758_td(id self, SEL _cmd, double d)
{
    for (unsigned i = 0; i < gH758Count; ++i) if (gH758[i].sel == _cmd) {
        if (gH758[i].hits < 6u) { gH758[i].hits++;
            char b[160]; snprintf(b, sizeof b, "fire n=%u self=%p d=%.6f",
                (unsigned)gH758[i].hits, (__bridge void *)self, d);
            caller("h758", sel_getName(gH758[i].sel), b); }
        if (gH758[i].orig) ((void (*)(id, SEL, double))gH758[i].orig)(self, _cmd, d);
        return;
    }
}
static void h758_t1(id self, SEL _cmd, void *a1)
{
    for (unsigned i = 0; i < gH758Count; ++i) if (gH758[i].sel == _cmd) {
        h758_fire((int)i, self, a1, NULL);
        if (gH758[i].orig) ((void (*)(id, SEL, void *))gH758[i].orig)(self, _cmd, a1);
        return;
    }
}
static void h758_t2(id self, SEL _cmd, void *a1, void *a2)
{
    for (unsigned i = 0; i < gH758Count; ++i) if (gH758[i].sel == _cmd) {
        h758_fire((int)i, self, a1, a2);
        if (gH758[i].orig) ((void (*)(id, SEL, void *, void *))gH758[i].orig)(self, _cmd, a1, a2);
        return;
    }
}
static void h758_hook(Class cls, const char *name)
{
    unsigned n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned i = 0; ms && i < n && gH758Count < 6; ++i) {
        const char *sn = sel_getName(method_getName(ms[i]));
        if (!sn || strcmp(sn, name)) continue;
        const char *enc = method_getTypeEncoding(ms[i]);
        unsigned nargs = (unsigned)method_getNumberOfArguments(ms[i]);
        int kind = -1; IMP tramp = NULL;
        if (enc && nargs == 2 && !strncmp(enc, "v16@0:8", 7)) { kind = 0; tramp = (IMP)h758_t0; }
        else if (enc && nargs == 3 && !strncmp(enc, "v24@0:8d", 8)) { kind = 1; tramp = (IMP)h758_td; }
        else if (enc && nargs == 3 && !strncmp(enc, "v24@0:8@", 8)) { kind = 2; tramp = (IMP)h758_t1; }
        else if (enc && nargs == 4 && !strncmp(enc, "v32@0:8@", 8)) { kind = 4; tramp = (IMP)h758_t2; }
        char rb[200];
        if (kind < 0) { snprintf(rb, sizeof rb, "skip enc=%.24s nargs=%u", enc ? enc : "?", nargs);
            caller("h758", name, rb); break; }
        IMP old = method_setImplementation(ms[i], tramp);
        gH758[gH758Count].sel = method_getName(ms[i]);
        gH758[gH758Count].kind = kind; gH758[gH758Count].orig = old; gH758[gH758Count].hits = 0;
        ++gH758Count;
        snprintf(rb, sizeof rb, "install kind=%d old=%p verify=%d enc=%.24s",
                 kind, (void *)old, (int)(method_getImplementation(ms[i]) == tramp), enc ? enc : "?");
        caller("h758", name, rb);
        break;
    }
    if (ms) free(ms);
}

/* H755: creation census. Two generic forwarders chosen by method arity (verified via
 * method_getNumberOfArguments before replacing, so forwarding never mis-counts):
 * h755_ret1 = (self,_cmd,arg) -> id; h755_ret2 = (self,_cmd,arg1,arg2) -> id.
 * Factory +displayLinkWithTarget:selector: lives on the METACLASS (4 args incl.
 * hidden self/_cmd); its second argument is a selector, first is the target object
 * whose class name we log - that names WHO asked for a link. All rows log-then-forward. */
struct H755Entry { SEL sel; unsigned arity; IMP orig; volatile unsigned hits; } gH755[8];
static unsigned gH755Count;
static id h755_ret1(id self, SEL _cmd, void *a1)
{
    id r = nil;
    for (unsigned i = 0; i < gH755Count; ++i) {
        if (gH755[i].sel != _cmd || gH755[i].arity != 3 || !gH755[i].orig) continue;
        if (gH755[i].hits < 6u) {
            gH755[i].hits++;
            char b[160];
            snprintf(b, sizeof b, "create n=%u self=%p a1=%p cls=%.40s",
                     (unsigned)gH755[i].hits, (__bridge void *)self, a1,
                     object_getClassName(self));
            caller("h755", sel_getName(_cmd), b);
        }
        r = ((id (*)(id, SEL, void *))gH755[i].orig)(self, _cmd, a1);
        return r;
    }
    return nil;
}
static id h755_ret2(id self, SEL _cmd, void *a1, void *a2)
{
    id r = nil;
    for (unsigned i = 0; i < gH755Count; ++i) {
        if (gH755[i].sel != _cmd || gH755[i].arity != 4 || !gH755[i].orig) continue;
        if (gH755[i].hits < 6u) {
            gH755[i].hits++;
            char b[200];
            snprintf(b, sizeof b, "create n=%u recv=%p target=%.40s sel=%.40s",
                     (unsigned)gH755[i].hits, (__bridge void *)self,
                     a1 ? object_getClassName((__bridge id)a1) : "-",
                     a2 ? sel_getName((SEL)a2) : "-");
            caller("h755", sel_getName(_cmd), b);
        }
        r = ((id (*)(id, SEL, void *, void *))gH755[i].orig)(self, _cmd, a1, a2);
        return r;
    }
    return nil;
}
static void h755_dump_list(const char *tag, Class k, bool metaclass)
{
    Class mc = metaclass ? object_getClass(k) : k;
    unsigned n = 0;
    Method *ms = class_copyMethodList(mc, &n);
    char ab[240];
    for (unsigned part = 0; true; ++part) {
        int used = snprintf(ab, sizeof ab, "%s n=%u part%u:", metaclass ? "cls" : "inst", n, part);

        for (unsigned i = 0; ms && i < n; ++i) {
            if (part > 0 && (int)i < ((int)n + 1) / 2) continue;
            if (part == 0 && (int)i >= ((int)n + 1) / 2) continue;
            const char *sn = sel_getName(method_getName(ms[i]));
            if (!sn) continue;
            if (used + (int)strlen(sn) + 2 < (int)sizeof(ab) - 2)
                used += snprintf(ab + used, sizeof(ab) - used, " %s", sn);

        }
        caller("h755", tag, ab);
        if (part > 0 || n <= 1) break;
    }
    if (ms) free(ms);
}
static void h755_hook(Class mc, const char *name, unsigned wantArity)
{
    unsigned n = 0;
    Method *ms = class_copyMethodList(mc, &n);
    for (unsigned i = 0; ms && i < n && gH755Count < 8; ++i) {
        SEL s = method_getName(ms[i]);
        const char *sn = sel_getName(s);
        if (!sn || strcmp(sn, name)) continue;
        unsigned arity = (unsigned)method_getNumberOfArguments(ms[i]);
        if (arity != wantArity) { char b[120]; snprintf(b, sizeof b, "install arity-mismatch=%u", arity); caller("h755", sn, b); break; }
        IMP old = method_setImplementation(ms[i], (IMP)(void *)(arity == 3 ? (void *)h755_ret1 : (void *)h755_ret2));
        gH755[gH755Count].sel = s; gH755[gH755Count].arity = arity;
        gH755[gH755Count].orig = old; gH755[gH755Count].hits = 0;
        ++gH755Count;
        char b[140];
        snprintf(b, sizeof b, "install old=%p verify=%d arity=%u", (void *)old,
                 (int)(method_getImplementation(ms[i]) == (IMP)(void *)(arity == 3 ? (void *)h755_ret1 : (void *)h755_ret2)), arity);
        caller("h755", sn, b);
        break;
    }
    if (ms) free(ms);
}

__attribute__((constructor)) static void a540_early_display_probe(void)
{
    /* H272g: no process gate.  +[CAWindowServer serverIfRunning] already returns nil
     * outside the render server, so the name check was redundant - and it was the
     * reason H272f produced five silent early returns (NSProcessInfo is not reliable
     * this early).  getprogname() is pure libc and works at construction time.
     * Every path logs: a zero-line round must never be ambiguous again. */
    const char *name = getprogname();
    char detail[120];
    snprintf(detail, sizeof detail, "comm=%s observe_seconds=0,30,120,300", name ? name : "?");
    caller("builder", "load", detail);
    /* H295: the addon is written into the Data volume only when the kernel thinks its
     * content differs, and H294 ran an older bundle without any trace of that.  Print a
     * build id maintained by hand so every boot says which plugin is actually loaded. */
    caller("builder", "build", "H758");
    /* H752 OBSERVATION ONLY: runtime ABI audit of the display-link classes.
     * Static QC metadata was unreadable through chained fixups and the two
     * frame-time selector strings behaved dead (responds=0/0 on d0, §579), so
     * class existence + method lists are read LIVE here, once per process,
     * in the two processes that could own a link (render server, SpringBoard).
     * CAWindowServerDisplay + NSObject are the positive controls: their rows
     * must show a non-trivial method list, else the audit itself is void.
     * No hooks, no writes. */
    if (name && (!strcmp(name, "backboardd") || !strcmp(name, "SpringBoard"))) {
        static const char *h752Classes[] = {"CADisplayLink", "CAMetalDisplayLink",
                                           "CAWindowServerDisplay", "NSObject"};
        for (unsigned ci = 0; ci < 4; ++ci) {
            Class k = objc_getClass(h752Classes[ci]);
            char ab[248];
            int used = snprintf(ab, sizeof ab, "cls=%d", k ? 1 : 0);
            if (k) {
                unsigned mc = 0;
                Method *ms = class_copyMethodList(k, &mc);
                used += snprintf(ab + used, sizeof ab - used, " methods=%u", mc);
                static const char *want[] = {"start", "invalidate", "setPreferredFramesPerSecond:",
                                            "initWithDisplay:", "display", "isRunning"};
                for (unsigned w = 0; w < 6 && used < (int)sizeof(ab) - 24; ++w) {
                    for (unsigned mi = 0; ms && mi < mc; ++mi) {
                        SEL s = method_getName(ms[mi]);
                        const char *sn = sel_getName(s);
                        if (sn && !strcmp(sn, want[w])) {
                            used += snprintf(ab + used, sizeof ab - used, " %d", w);
                            break;
                        }
                    }
                }
                if (ms) free(ms);
            }
            caller("abi", h752Classes[ci], ab);
        }
    }
    /* H753: install the two call-through START hooks (own-methods proven by the
     * H752 audit). Install row carries the captured original IMP and a live-verify
     * bit (row self=1 means the class now dispatches start: through us). */
    if (name && !strcmp(name, "backboardd")) {
        static const char *h754Classes[] = {"CADisplayLink", "CAMetalDisplayLink"};
        for (int ci = 0; ci < 2; ++ci) {
            Class k = objc_getClass(h754Classes[ci]);
            if (!k) { caller("h754", h754Classes[ci], "cls-missing"); continue; }
            unsigned mc = 0;
            Method *ms = class_copyMethodList(k, &mc);
            char ab[240];
            int used = snprintf(ab, sizeof ab, "list n=%u:", mc);
            for (unsigned mi = 0; ms && mi < mc; ++mi) {
                const char *sn = sel_getName(method_getName(ms[mi]));
                if (!sn) continue;
                if (used + (int)strlen(sn) + 2 < (int)sizeof(ab) - 1)
                    used += snprintf(ab + used, sizeof(ab) - used, " %s", sn);
            }
            caller("h754", h754Classes[ci], ab);
            for (unsigned mi = 0; ms && mi < mc && gH754Count < 8; ++mi) {
                SEL s = method_getName(ms[mi]);
                if (!h754_wanted(s)) continue;
                IMP old = method_setImplementation(ms[mi], (IMP)h754_tramp);
                gH754[gH754Count].cls = k; gH754[gH754Count].sel = s;
                gH754[gH754Count].orig = old; gH754[gH754Count].hits = 0;
                ++gH754Count;
                char ib[200];
                snprintf(ib, sizeof ib, "install old=%p verify=%d",
                         (void *)old, (int)(method_getImplementation(ms[mi]) == (IMP)h754_tramp));
                caller("h754", sel_getName(s), ib);
            }
            if (ms) free(ms);
        }
        /* H755: creation census in the same bb gate. Complete instance+metaclass
         * lists (2 parts each), factory +displayLinkWithTarget:selector: on the
         * metaclass (arity-4 incl. self/_cmd; logs the TARGET's class = who asked),
         * and _initWithDisplayLinkItem: (arity-3 designated init). init-family names
         * not yet listed stay unhooked until the dump lands (no blind arities). */
        Class h755dl = objc_getClass("CADisplayLink");
        Class h755mdl = objc_getClass("CAMetalDisplayLink");
        if (h755dl) {
            h755_dump_list("CADisplayLink", h755dl, false);
            h755_dump_list("CADisplayLink", h755dl, true);
            h755_hook(object_getClass(h755dl), "displayLinkWithTarget:selector:", 4);
            h755_hook(h755dl, "_initWithDisplayLinkItem:", 3);
        }
        if (h755mdl) {
            h755_dump_list("CAMetalDisplayLink", h755mdl, false);
            h755_dump_list("CAMetalDisplayLink", h755mdl, true);
            h755_hook(h755mdl, "_initWithMetalLinkItem:", 3);
            h755_hook(h755mdl, "initWithMetalLayer:", 3);
        }
        /* H756: CAWindowServer update-request callback. */
        Class cws = objc_getClass("CAWindowServer");
        if (!cws) { caller("h756", "CAWindowServer", "cls-missing"); }
        else {
            unsigned cn = 0;
            Method *cms = class_copyMethodList(cws, &cn);
            Method setter = NULL; Method getter = NULL;
            for (unsigned i = 0; cms && i < cn; ++i) {
                const char *sn = sel_getName(method_getName(cms[i]));
                if (sn && !strcmp(sn, "setUpdateRequestCallback:")) setter = cms[i];
                if (sn && !strcmp(sn, "updateRequestCallback")) getter = cms[i];
            }
            char cb[220];
            snprintf(cb, sizeof cb, "probe methods=%u setter=%d getter=%d", cn,
                     setter ? 1 : 0, getter ? 1 : 0);
            if (setter) {
                const char *enc = method_getTypeEncoding(setter);
                snprintf(cb + strlen(cb), sizeof(cb) - strlen(cb), " enc=%.40s", enc ? enc : "?");
                bool argObj = enc && enc[0] == 'v' && strchr(enc + 1, '@') != NULL;
                unsigned nargs = (unsigned)method_getNumberOfArguments(setter);
                if (enc && enc[0] == 'v' && nargs == 3 && gH756Count < 4) {
                    IMP old = method_setImplementation(setter, (IMP)h756_void1);
                    gH756[gH756Count].sel = method_getName(setter);
                    gH756[gH756Count].orig = old;
                    gH756[gH756Count].hits = 0;
                    gH756[gH756Count].argIsObject = argObj;
                    ++gH756Count;
                    snprintf(cb + strlen(cb), sizeof(cb) - strlen(cb),
                             " install old=%p verify=%d argobj=%d", (void *)old,
                             (int)(method_getImplementation(setter) == (IMP)h756_void1),
                             argObj ? 1 : 0);
                } else {
                    snprintf(cb + strlen(cb), sizeof(cb) - strlen(cb),
                             " install skipped arity=%u ret=%.1s", nargs, enc ? enc : "?");
                }
            }
            caller("h756", "CAWindowServer", cb);
            if (getter) {
                id srv = nil;
                @try { srv = ((id (*)(id, SEL))objc_msgSend)(
                            object_getClass(cws), sel_registerName("serverIfRunning")); }
                @catch (id e) { srv = nil; }
                char gb[160];
                if (srv) {
                    void *cv = nil;
                    @try { cv = ((void *(*)(id, SEL))objc_msgSend)(srv, method_getName(getter)); }
                    @catch (id e) { cv = (void *)0xdead; }
                    snprintf(gb, sizeof gb, "getvalue srv=%p cb=%p", (__bridge void *)srv, cv);
                } else snprintf(gb, sizeof gb, "getvalue srv=nil");
                caller("h756", "serverIfRunning", gb);
            }
            if (cms) free(cms);
        }
        /* H757 READ-ONLY INVENTORY: the wiring caller-side surface. Timeline says bb boots 164 s,
         * d0 exists by ~358 s (hook install), so early pre-hook wiring cannot be ruled out by hook
         * zeros alone; the getter census (NULL late) does cover it, provided the getter reads the
         * real store. Inventory CAWindowServer(+Impl), CAWindowServerDisplay(+Impl), CARenderServer
         * instance+metaclass method tables and mark setter/getter presence per class. No hooks, no
         * writes beyond the existing H754/H755/H756 installs. */
        static const char *h757Classes[] = {"CAWindowServerImpl", "CAWindowServerDisplayImpl",
                                            "CARenderServer", "CAWindowServerDisplay"};
        for (int ki = 0; ki < 4; ++ki) {
            Class kc = objc_getClass(h757Classes[ki]);
            if (!kc) { caller("h757", h757Classes[ki], "cls-missing"); continue; }
            unsigned kn = 0;
            Method *km = class_copyMethodList(kc, &kn);
            int hasSet = 0, hasGet = 0, hasCad = 0;
            for (unsigned i = 0; km && i < kn; ++i) {
                const char *sn = sel_getName(method_getName(km[i]));
                if (!sn) continue;
                if (!strcmp(sn, "setUpdateRequestCallback:")) hasSet = 1;
                if (!strcmp(sn, "updateRequestCallback")) hasGet = 1;
                if (!strcmp(sn, "setCadisplay:")) hasCad = 1;
            }
            if (km) free(km);
            char fb[160];
            snprintf(fb, sizeof fb, "cls own=%u updset=%d updget=%d cadisplay=%d",
                     kn, hasSet, hasGet, hasCad);
            caller("h757", h757Classes[ki], fb);
            h755_dump_list(h757Classes[ki], kc, false);
        }
        /* H758 install + pre-load state bound. d0 is fetched the same way the H291 census
         * does (serverIfRunning -> displays[0]); its _impl ivars are scanned ONCE for
         * names containing sync/notif/callback/update to state whether a sync registration
         * ALREADY existed at plugin load (bounds the 164-365 s blind window). */
        Class dispCls = objc_getClass("CAWindowServerDisplay");
        id srv8 = nil;
        @try { srv8 = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("CAWindowServer"), sel_registerName("serverIfRunning")); }
        @catch (id e) { srv8 = nil; }
        id d08 = nil;
        if (srv8) {
            id disp8 = nil;
            @try { disp8 = ((id (*)(id, SEL))objc_msgSend)(srv8, sel_registerName("displays")); }
            @catch (id e) { disp8 = nil; }
            unsigned long long cnt8 = disp8 ? ((unsigned long long (*)(id, SEL))objc_msgSend)(
                disp8, sel_registerName("count")) : 0;
            if (disp8 && cnt8 > 0)
                d08 = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(
                    disp8, sel_registerName("objectAtIndex:"), 0);
        }
        char sb[200];
        int us = snprintf(sb, sizeof sb, "state d0=%p", d08 ? (__bridge void *)d08 : NULL);
        if (d08) {
            void *implp = NULL;
            memcpy(&implp, (const char *)(__bridge void *)d08 + 0x8, sizeof implp);
            if (implp && (uintptr_t)implp >= 0x100000000ULL && (uintptr_t)implp <= 0x8000000000ULL) {
                Class ic = object_getClass((__bridge id)implp);
                unsigned in = 0;
                Ivar *ivs = class_copyIvarList(ic, &in);
                us += snprintf(sb + us, sizeof sb - us, " impl=%.30s iv=%u",
                               ic ? object_getClassName(ic) : "-", in);
                for (unsigned i = 0; ivs && i < in && us < (int)sizeof(sb) - 40; ++i) {
                    const char *nm = ivar_getName(ivs[i]);
                    if (!nm) continue;
                    if (strstr(nm, "sync") || strstr(nm, "Sync") || strstr(nm, "notif")
                        || strstr(nm, "callback") || strstr(nm, "update")) {
                        ptrdiff_t of = ivar_getOffset(ivs[i]);
                        uintptr_t v = 0;
                        memcpy(&v, (const char *)implp + of, sizeof v);
                        us += snprintf(sb + us, sizeof sb - us, " %.14s=0x%llx", nm, (unsigned long long)v);
                    }
                }
                if (ivs) free(ivs);
            } else us += snprintf(sb + us, sizeof sb - us, " impl-bad");
        }
        caller("h758", "preload-state", sb);
        if (dispCls) {
            h758_hook(dispCls, "registerForSyncNotifications:withBlock:");
            h758_hook(dispCls, "setMaximumRefreshRate:");
            h758_hook(dispCls, "willUnblank");
        }
    }
    /* H272j: dump the menus synchronously here.  The queues flush once the
     * accelerator connection exists, so these lines survive even when the boot dies
     * before the first timer would have fired (191-215 s in the last two runs). */
    Class serverClass = NSClassFromString(@"CAWindowServer");
    Class ctxClass = NSClassFromString(@"CAContext");
    install_server_ca_event_hooks();
    snprintf(detail, sizeof detail, "early server=%d ctx=%d", serverClass ? 1 : 0, ctxClass ? 1 : 0);
    caller("builder", "early", detail);
    if (serverClass) {
        dump_class("server", (id) serverClass);
        dump_methods("server", serverClass, NULL, 0);
        id srv = nil;
        @try { srv = ((id (*)(id, SEL)) objc_msgSend)(serverClass, @selector(serverIfRunning)); }
        @catch (id ignored) { srv = nil; }
        if (srv) {
            id list = nil;
            @try { list = ((id (*)(id, SEL)) objc_msgSend)(srv, @selector(displays)); }
            @catch (id ignored) { list = nil; }
            const unsigned long long n = list ? ((unsigned long long (*)(id, SEL)) objc_msgSend)(list, @selector(count)) : 0;
            snprintf(detail, sizeof detail, "early srv=1 displays=%llu", n);
            caller("builder", "early", detail);
            if (n) {
                id display = ((id (*)(id, SEL, unsigned long long)) objc_msgSend)(list, @selector(objectAtIndex:), 0ULL);
                dump_class("disp", display);
                /* H649: the full list, not the filtered subset. H647 and H648 both reported
                 * count disp total=243 matched=33 filter=on, so every reasoning about what the
                 * display can do was built on 33 of 243 selectors. The desktop context is now
                 * proven to exist in the server table yet never appears at a display position,
                 * and deciding what to ask about that needs the real selector list, not a guess
                 * from a word filter chosen for a different question. */
                dump_methods("disp", object_getClass(display), NULL, 0);
            }
        } else {
            caller("builder", "early", "srv=nil");
        }
    }
    if (ctxClass) {
        dump_class("ctxcls", (id) ctxClass);
        dump_methods("ctxmaker", object_getClass((id) ctxClass), NULL, 0);
        /* H644: the existing dump used the metaclass, so it listed CAContext class methods only.
         * The transaction paths are instance methods, and they have never been listed. */
        dump_methods("ctxinst", (Class) ctxClass, NULL, 0);
    }
    /* H646: the position probe gets its own blocks. In H645 it was called immediately after the
     * census inside the same block, and the 664 s round stopped after the census encoding lines,
     * so the probe never ran and the round tested nothing. Both probe rounds had already finished
     * by 521.8 s, 61 s before SpringBoard created its context at 582.99 s, so the schedule also
     * needs rounds that land after that point. These blocks are queued on the same utility queue
     * as the census blocks but registered before them, so they are independent of anything the
     * census does afterwards. */
    /* H647: repeat the position probe every 60 s out to 900 s.
     *
     * H646 could not be read at all. The iOS USB device controller came up but the host's
     * GET_DESCRIPTOR failed, so there was no CDC, no adb and no fastboot, and the ring cannot be
     * read without restarting into recovery, which needs a button press. By the time a channel
     * could exist again the ring had rotated: it holds 247 slots and the flush advances roughly one
     * slot every two seconds, so retention is about 494 s. Four one-shot probe rounds at 382/472/
     * 652/832 s simply fall out of the window.
     *
     * A repeating probe fixes that without depending on the live channel: whatever the newest
     * result is, it is always inside the retained window, so any later ring pull reads it. It also
     * keeps sampling after SpringBoard creates its context (582.99 s in H645) instead of stopping
     * 61 s before. Load is bounded: 15 blocks, each capped by the rounds guard, each doing at most
     * 4 positions times 4 exclusion steps. */
    double positionDelays[30];
    for (unsigned i = 0; i < 30; ++i) {
        positionDelays[i] = 60.0 * (double) (i + 1);
    }
    for (double delay : positionDelays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * 1e9)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            Class serverClass = NSClassFromString(@"CAWindowServer");
            id srv = nil;
            if (serverClass) {
                @try { srv = ((id (*)(id, SEL)) objc_msgSend)(serverClass, @selector(serverIfRunning)); }
                @catch (id ignored) { srv = nil; }
            }
            probe_display_context_positions("position", srv);
        });
    }
    const double delays[] = {30.0, 120.0, 300.0, 480.0, 900.0, 1200.0, 1500.0,
                          1900.0, 2300.0, 2700.0, 3100.0}; /* H733: cover the wave */
    for (double delay : delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * 1e9)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            probe_displays("observer");
            probe_display_frame("observer");
            /* H642: the census must never run from the bundle constructor. In H641 it was called
             * there and the constructor stopped before the observation schedule was registered, so
             * draw# and disp# were absent for the entire boot. It now only runs from these blocks,
             * which exist only because the schedule was registered first. */
            id srv_now = nil;
            @try { srv_now = ((id (*)(id, SEL)) objc_msgSend)(serverClass, @selector(serverIfRunning)); }
            @catch (id ignored) { srv_now = nil; }
            census_server_context_table("observer", srv_now);
            /* H634: the render encoders report binds=0 draws=0 dispatch=0 and
             * -newTextureWithDescriptor:iosurface:plane: is never called, so
             * the open question is whether a drawable can be obtained at all.
             * This asks the layer directly and only reports what comes back. */
            probe_drawable("observer");
            const char *process = getprogname();
            if (process && !strcmp(process, "SpringBoard"))
                probe_scenes("observer");
        });
    }
}

static void schedule_display_probes(void)
{
    /* The bundle constructor owns the only fixed observation schedule.  Do not
     * add device-init probes: they historically duplicated reads, invoked
     * unrelated userland synchronization and made the schedule boot-dependent. */
    static bool noted;
    if (!noted) {
        noted = true;
        caller("builder", "device-init", "observer-schedule-owned-by-constructor");
    }
}

/** H236hi/H426: Metal assertions and uncaught exceptions are invisible on the
 *  platform processes' stderr.  The crash path is observed at three boundaries:
 *  libobjc's throw preprocessor (first throw), Foundation's uncaught handler
 *  (exception escaped), and std::terminate/signal (fatal endpoint).  Every hook
 *  saves and calls the previous handler, and all stacks are fixed at 16 frames. */

static objc_exception_preprocessor gPreviousExceptionPreprocessor;
static NSUncaughtExceptionHandler *gPreviousUncaughtExceptionHandler;
static std::terminate_handler gPreviousTerminateHandler;
static const unsigned kSignalActionSlots = 64;
static struct sigaction gPreviousSignalActions[kSignalActionSlots];
static volatile sig_atomic_t gSignalActionSaved[kSignalActionSlots];
static volatile sig_atomic_t gInSignalReport;
static thread_local bool gInExceptionReport;
static thread_local bool gInTerminateReport;
static unsigned gExceptionReportCount;

static bool exception_process_enabled(void)
{
    const char *name = getprogname();
    return name && (!strcmp(name, "backboardd") || !strcmp(name, "mediaserverd") ||
                    !strcmp(name, "SpringBoard"));
}

static void bounded_exception_text(id value, char *out, size_t size)
{
    if (!out || !size) return;
    out[0] = 0;
    if (!value) {
        snprintf(out, size, "<nil>");
        return;
    }
    @try {
        if ([value isKindOfClass:[NSString class]]) {
            const char *text = [(NSString *) value UTF8String];
            snprintf(out, size, "%s", text ? text : "<null-utf8>");
        } else {
            Class cls = object_getClass(value);
            snprintf(out, size, "<%s>", cls ? class_getName(cls) : "unknown");
        }
    } @catch (id ignored) {
        snprintf(out, size, "<read-exception>");
    }
}

static void bounded_exception_field(id exception, bool reason, char *out, size_t size)
{
    if (!out || !size) return;
    out[0] = 0;
    if (!exception) {
        snprintf(out, size, "<nil>");
        return;
    }
    @try {
        bounded_exception_text(reason ? ((NSException *) exception).reason :
                                       ((NSException *) exception).name, out, size);
    } @catch (id ignored) {
        snprintf(out, size, "<field-exception>");
    }
}

struct ExceptionFrames {
    uintptr_t pc[16];
    unsigned count;
};

static _Unwind_Reason_Code collect_exception_frame(struct _Unwind_Context *context, void *opaque)
{
    ExceptionFrames *frames = (ExceptionFrames *) opaque;
    const uintptr_t pc = _Unwind_GetIP(context);
    if (pc) frames->pc[frames->count++] = pc;
    if (frames->count == sizeof frames->pc / sizeof frames->pc[0]) return _URC_END_OF_STACK;
    return _URC_NO_REASON;
}

static void report_unwind_stack(const char *tag)
{
    ExceptionFrames frames = {};
    _Unwind_Backtrace(collect_exception_frame, &frames);
    char line[192];
    snprintf(line, sizeof line, "stack=%s frames=%u depth_limit=16", tag, frames.count);
    emit_priority(line);
    for (unsigned index = 0; index < frames.count; ++index) {
        const uintptr_t pc = frames.pc[index];
        NativeDlInfo info = {};
        if (!dladdr((const void *) pc, &info) || !info.dli_fbase) {
            snprintf(line, sizeof line, "%s_frame%u pc=0x%llx state=unmapped",
                     tag, index, (unsigned long long) pc);
            emit_priority(line);
            continue;
        }
        const char *file = info.dli_fname ? info.dli_fname : "-";
        const char *slash = strrchr(file, '/');
        const char *symbol = info.dli_sname ? info.dli_sname : "-";
        const uintptr_t base = (uintptr_t) info.dli_fbase;
        const unsigned long long offset = pc >= base ? pc - base : 0;
        snprintf(line, sizeof line,
                 "%s_frame%u pc=0x%llx image=%.32s off=0x%llx symbol=%.40s",
                 tag, index, (unsigned long long) pc, slash ? slash + 1 : file,
                 offset, symbol);
        emit_priority(line);
    }
}

static void report_exception_event(const char *phase, id exception, void *returnAddress)
{
    if (!exception_process_enabled() || gInExceptionReport) return;
    if (__atomic_fetch_add(&gExceptionReportCount, 1, __ATOMIC_RELAXED) >= 32) return;
    gInExceptionReport = true;
    char type[48], name[56], reason[72];
    Class cls = exception ? object_getClass(exception) : Nil;
    snprintf(type, sizeof type, "%s", cls ? class_getName(cls) : "<nil>");
    bounded_exception_field(exception, false, name, sizeof name);
    bounded_exception_field(exception, true, reason, sizeof reason);
    char line[190];
    snprintf(line, sizeof line, "class=%.44s name=%.48s reason=%.68s", type, name, reason);
    caller_priority("exc", phase, line);
    snprintf(line, sizeof line, "ra=0x%llx next=chain", (unsigned long long) (uintptr_t) returnAddress);
    caller_priority("exc", "throw_ra", line);
    report_unwind_stack(phase);
    gInExceptionReport = false;
}

static id a540_exception_preprocessor(id exception)
{
    report_exception_event("throw", exception, __builtin_return_address(0));
    if (gPreviousExceptionPreprocessor && gPreviousExceptionPreprocessor != a540_exception_preprocessor)
        return gPreviousExceptionPreprocessor(exception);
    return exception;
}

static void a540_uncaught_exception(NSException *exception)
{
    report_exception_event("uncaught", exception, __builtin_return_address(0));
    if (gPreviousUncaughtExceptionHandler &&
        gPreviousUncaughtExceptionHandler != a540_uncaught_exception)
        gPreviousUncaughtExceptionHandler(exception);
}

static void a540_terminate_handler(void) noexcept
{
    if (exception_process_enabled() && !gInTerminateReport) {
        gInTerminateReport = true;
        const std::type_info *type = abi::__cxa_current_exception_type();
        char line[160];
        snprintf(line, sizeof line, "current=1 type=%s",
                 type && type->name() ? type->name() : "<foreign-or-none>");
        caller_priority("exc", "terminate", line);
        report_unwind_stack("terminate");
        gInTerminateReport = false;
    }
    if (gPreviousTerminateHandler && gPreviousTerminateHandler != a540_terminate_handler)
        gPreviousTerminateHandler();
    abort();
}

static void install_exception_reporters(void)
{
    static bool installed;
    if (installed) return;
    installed = true;
    gPreviousExceptionPreprocessor = objc_setExceptionPreprocessor(a540_exception_preprocessor);
    gPreviousUncaughtExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(a540_uncaught_exception);
    gPreviousTerminateHandler = std::set_terminate(a540_terminate_handler);
}

static void report_signal_image(const char *tag, unsigned long long pc)
{
    if (!pc) return;
    NativeDlInfo info = {};
    char line[384];
    if (!dladdr((const void *)(uintptr_t)pc, &info) || !info.dli_fbase) {
        snprintf(line, sizeof line, "image=%s pc=0x%llx state=unmapped", tag, pc);
        emit_priority(line);
        return;
    }
    const uintptr_t base = (uintptr_t)info.dli_fbase;
    const unsigned long long slide =
        (unsigned long long)_dyld_get_image_vmaddr_slide(0);
    const char *file = info.dli_fname ? info.dli_fname : "-";
    const char *slash = strrchr(file, '/');
    const char *symbol = info.dli_sname ? info.dli_sname : "-";
    const unsigned long long symbol_off = info.dli_saddr ?
        pc - (unsigned long long)(uintptr_t)info.dli_saddr : 0;
    snprintf(line, sizeof line,
             "image=%s pc=0x%llx slide=0x%llx base=0x%llx off=0x%llx symbol=%s symoff=0x%llx",
             slash ? slash + 1 : file, pc, slide, (unsigned long long)base,
             pc >= base ? pc - base : 0, symbol, symbol_off);
    emit_priority(line);
}

static void report_return_site(const char *tag, id receiver, SEL selector, id result,
                               void *returnAddress)
{
    Method method = receiver ? class_getInstanceMethod(object_getClass(receiver), selector) : NULL;
    const char *types = method ? method_getTypeEncoding(method) : "?";
    Class resultClass = result ? object_getClass(result) : Nil;
    char line[184];
    snprintf(line, sizeof line, "sel=%s types=%.32s result=%d class=%.44s",
             selector ? sel_getName(selector) : "?", types, result ? 1 : 0,
             resultClass ? class_getName(resultClass) : "nil");
    caller_priority("return", tag, line);
    report_signal_image("return_ra", (unsigned long long) (uintptr_t) returnAddress);
}

static void report_signal(int number, siginfo_t *info, void *context)
{
    if (gInSignalReport) {
        signal(number, SIG_DFL);
        raise(number);
        _exit(128 + number);
    }
    gInSignalReport = 1;
    ucontext_t *state = (ucontext_t *) context;
    char line[184];
    unsigned long long pc = state ? (unsigned long long) state->uc_mcontext->__ss.__pc : 0;
    unsigned long long lr = state ? (unsigned long long) state->uc_mcontext->__ss.__lr : 0;
    unsigned long long sp = state ? (unsigned long long) state->uc_mcontext->__ss.__sp : 0;
    unsigned long long fp = state ? (unsigned long long) state->uc_mcontext->__ss.__fp : 0;
    snprintf(line, sizeof line, "signal=%d addr=0x%llx pc=0x%llx lr=0x%llx sp=0x%llx",
             number, (unsigned long long) (info ? (unsigned long long) (uintptr_t) info->si_addr : 0), pc, lr, sp);
    emit_priority(line);
    report_signal_image("pc", pc);
    report_signal_image("lr", lr);
    for (unsigned depth = 0; depth < 16 && fp; ++depth) {
        const unsigned long long *frame = (const unsigned long long *) (uintptr_t) fp;
        const unsigned long long ret = frame ? (unsigned long long) frame[1] : 0;
        snprintf(line, sizeof line, "frame%d fp=0x%llx ret=0x%llx", depth, fp, ret);
        emit_priority(line);
        {
            char tag[16];
            snprintf(tag, sizeof tag, "ret%d", depth);
            report_signal_image(tag, ret);
        }
        fp = frame ? frame[0] : 0;
        if ((fp & 7) || (sp && (fp < sp || fp - sp > 0x40000))) break;
    }
    if (number > 0 && (unsigned) number < kSignalActionSlots && gSignalActionSaved[number]) {
        const struct sigaction previous = gPreviousSignalActions[number];
        sigaction(number, &previous, NULL);
    } else {
        signal(number, SIG_DFL);
    }
    raise(number);
    _exit(128 + number);
}

static void install_crash_reporter(void)
{
    static bool installed;
    if (installed) return;
    installed = true;
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = report_signal;
    action.sa_flags = SA_SIGINFO | SA_NODEFER;
    const int signals[] = {SIGABRT, SIGSEGV, SIGILL};
    for (unsigned index = 0; index < sizeof signals / sizeof signals[0]; ++index) {
        const int number = signals[index];
        if (sigaction(number, NULL, &gPreviousSignalActions[number]) == 0)
            gSignalActionSaved[number] = 1;
        sigaction(number, &action, NULL);
    }
}

/* H272x: hand-off methods (0x7000..0x7003) are only served on a connection opened with
 * NativeAdrenoHandoffOpenType (0x4148). The normal connection opens with type 0 and gets
 * kIOReturnUnsupported (measured rc=0xe00002c7), so a second dedicated connection carries
 * the display hand-off traffic. */
static io_connect_t gHandoff;
static uint32_t gHandoffSelector;
static bool connectHandoff(void)
{
    if (gHandoff) return true;
    /* H272aa: IOServiceMatching() matches class names, but "NativeAdrenoGpu" is the
     * registry *name* NativeAdrenoPublish gives its service (setName), so a direct match
     * fails (measured: op=match cls=- ok=0).  Enumerate the accelerator services and pick
     * the entry whose name is NativeAdrenoGpu. */
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"), &iterator) != KERN_SUCCESS) return false;
    io_service_t service = 0;
    io_service_t candidate = 0;
    while ((candidate = IOIteratorNext(iterator))) {
        io_name_t name;
        memset(name, 0, sizeof name);
        if (IORegistryEntryGetName(candidate, name) == KERN_SUCCESS && strcmp(name, "NativeAdrenoGpu") == 0) {
            service = candidate;
            break;
        }
        IOObjectRelease(candidate);
    }
    IOObjectRelease(iterator);
    if (!service) return false;
    io_connect_t connection = 0;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0x4148u, &connection);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS || !connection) return false;
    uint32_t probe[2] = { kTunnelMagic, 0xffffffffu };
    for (uint32_t selector = 0; selector < 256; ++selector) {
        if (IOConnectCallStructMethod(connection, selector, probe, sizeof probe, NULL, NULL) == KERN_SUCCESS) {
            gHandoff = connection; gHandoffSelector = selector; return true;
        }
    }
    IOServiceClose(connection);
    return false;
}
static uint32_t handoff_call(uint32_t method, const void *input, size_t inputSize, void *output, size_t outputSize)
{
    if (!connectHandoff()) { caller("disp", "handoff", "open-failed"); return 0xe00002c6u; }
    uint8_t buffer[512];
    if (inputSize > sizeof buffer - 8) return 0xe00002c6u;
    uint32_t header[2] = { kTunnelMagic, method };
    memcpy(buffer, header, sizeof header);
    if (input && inputSize) memcpy(buffer + 8, input, inputSize);
    size_t outSize = outputSize;
    kern_return_t status = IOConnectCallStructMethod(gHandoff, gHandoffSelector, buffer, inputSize + 8, output, &outSize);
    return (uint32_t) status;
}

static bool connectAccelerator(void)
{
    if (gConnection) return true;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault,
        IOServiceMatching("IOAcceleratorES"));
    if (!service) return false;
    io_connect_t connection = 0;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS || !connection) return false;
    gConnection = connection;
    uint32_t probe[2] = { kTunnelMagic, 0xffffffffu };
    for (uint32_t selector = 0; selector < 256; ++selector) {
        if (IOConnectCallStructMethod(connection, selector, probe, sizeof probe, NULL, NULL) == KERN_SUCCESS) {
            gSelector = selector;
            return true;
        }
    }
    return false;
}

/* H236hb: the plugin's own path to the GPU.  This is the first half of C6a:
 *  the device Metal builds has to be able to allocate, map, submit and fence
 *  real work through the native Adreno ABI from inside the hosting process
 *  (backboardd), under its sandbox.  The sequence mirrors the userspace test
 *  that runs from the probe daemon, but every step reports its own failure so
 *  the kernel log shows exactly where it stops. */
static uint32_t abi_call_rc(uint32_t method, const void *input, size_t inputSize, void *output, size_t outputSize)
{
    struct { uint32_t magic, method; uint8_t payload[512]; } request;
    if (inputSize > sizeof request.payload) return 0xe00002c2u; /* kIOReturnBadArgument */
    memset(&request, 0, sizeof request);
    request.magic = kTunnelMagic;
    request.method = method;
    if (inputSize) memcpy(request.payload, input, inputSize);
    size_t size = outputSize;
    return (uint32_t) IOConnectCallStructMethod(gConnection, gSelector, &request, 8 + inputSize, output, &size);
}

static int abi_call(uint32_t method, const void *input, size_t inputSize, void *output, size_t outputSize)
{
    return abi_call_rc(method, input, inputSize, output, outputSize) == KERN_SUCCESS ? 0 : -1;
}

/* H610: the A5xx PM4 type-7 header is 0x70000000 and carries odd-parity bits
 * (H236as); the old 0xC0000000 type-3 form with no parity produced a malformed
 * CP_MEM_WRITE that faulted the CP and poisoned every later submit. Match the
 * kernel NativeA540C3 type7() exactly. */
static uint32_t pm4_parity(uint32_t value)
{
    value ^= value >> 16; value ^= value >> 8; value ^= value >> 4;
    value ^= value >> 2; value ^= value >> 1;
    return (~value) & 1u;
}
static uint32_t pm4_type7(uint32_t opcode, uint32_t count)
{
    return 0x70000000u | (count & 0x3fffu) | (pm4_parity(count) << 15) |
           ((opcode & 0x7fu) << 16) | (pm4_parity(opcode) << 23);
}

static void __attribute__((unused)) gpu_selftest(void)
{
    char line[160];
    NativeAdrenoAbiParams params;
    if (abi_call(NativeAdrenoMethodQuery, NULL, 0, &params, sizeof params)) { caller("gpu", "query", "failed"); return; }
    snprintf(line, sizeof line, "abi=0x%x in=%u out=%u maxbo=%llu", params.abi_version,
             params.input_bits, params.output_bits, (unsigned long long) params.max_bo_bytes);
    caller("gpu", "query", line);

    NativeAdrenoAbiDeviceInfo info;
    if (abi_call(NativeAdrenoMethodGetDeviceInfo, NULL, 0, &info, sizeof info)) { caller("gpu", "info", "failed"); return; }
    snprintf(line, sizeof line, "chip=0x%x gmem=%u va=0x%llx+0x%llx",
             info.chip_id, info.gmem_bytes, (unsigned long long) info.va_start, (unsigned long long) info.va_size);
    caller("gpu", "info", line);

    NativeAdrenoAbiBoAlloc request = { 4096, 12, 0 };
    NativeAdrenoAbiBoAllocReply ib, target;
    uint32_t rcIb = abi_call_rc(NativeAdrenoMethodBoAlloc, &request, sizeof request, &ib, sizeof ib);
    if (rcIb != KERN_SUCCESS) { snprintf(line, sizeof line, "rc=0x%x", rcIb); caller("gpu", "boalloc-ib", line); return; }
    uint32_t rcTg = abi_call_rc(NativeAdrenoMethodBoAlloc, &request, sizeof request, &target, sizeof target);
    if (rcTg != KERN_SUCCESS) { snprintf(line, sizeof line, "rc=0x%x", rcTg); caller("gpu", "boalloc-target", line); return; }

    const uint64_t ibIova = info.va_start;
    const uint64_t targetIova = info.va_start + 0x1000;
    NativeAdrenoAbiBoMap mapIb = { ib.handle, ibIova, 1, 0, 2, 0 };
    NativeAdrenoAbiBoMap mapTarget = { target.handle, targetIova, 3, 0, 2, 0 };
    NativeAdrenoAbiBoMapReply mapped;
    if (abi_call(NativeAdrenoMethodBoMap, &mapIb, sizeof mapIb, &mapped, sizeof mapped)) { caller("gpu", "bomap-ib", "failed"); return; }
    if (abi_call(NativeAdrenoMethodBoMap, &mapTarget, sizeof mapTarget, &mapped, sizeof mapped)) { caller("gpu", "bomap-target", "failed"); return; }

    NativeAdrenoAbiBoCpuMap cpuIb = { ib.handle }, cpuTarget = { target.handle };
    NativeAdrenoAbiBoCpuMapReply tokenIb, tokenTarget;
    if (abi_call(NativeAdrenoMethodBoCpuMap, &cpuIb, sizeof cpuIb, &tokenIb, sizeof tokenIb)) { caller("gpu", "cpumap-ib", "failed"); return; }
    if (abi_call(NativeAdrenoMethodBoCpuMap, &cpuTarget, sizeof cpuTarget, &tokenTarget, sizeof tokenTarget)) { caller("gpu", "cpumap-target", "failed"); return; }

    mach_vm_address_t ibAddress = 0, targetAddress = 0;
    mach_vm_size_t ibLength = 0, targetLength = 0;
    // The driver hands back an uncached view of the BO's raw spans, which is
    // what the userspace test maps: kIOMapAnywhere | kIOMapInhibitCache.
    const IOOptionBits mapOptions = kIOMapAnywhere | kIOMapInhibitCache;
    kern_return_t mapStatus = IOConnectMapMemory64(gConnection, tokenIb.token, mach_task_self(), &ibAddress, &ibLength, mapOptions);
    if (mapStatus != KERN_SUCCESS) {
        snprintf(line, sizeof line, "kr=0x%x options=0x%x", mapStatus, (unsigned) mapOptions);
        caller("gpu", "map-ib", line);
        return;
    }
    mapStatus = IOConnectMapMemory64(gConnection, tokenTarget.token, mach_task_self(), &targetAddress, &targetLength, mapOptions);
    if (mapStatus != KERN_SUCCESS) {
        snprintf(line, sizeof line, "kr=0x%x options=0x%x", mapStatus, (unsigned) mapOptions);
        caller("gpu", "map-target", line);
        return;
    }
    snprintf(line, sizeof line, "ib=%llu target=%llu", (unsigned long long) ibLength, (unsigned long long) targetLength);
    caller("gpu", "mapped", line);

    volatile uint32_t *targetWords = (volatile uint32_t *) (uintptr_t) targetAddress;
    volatile uint32_t *ibWords = (volatile uint32_t *) (uintptr_t) ibAddress;
    for (unsigned i = 0; i < 1024; ++i) targetWords[i] = 0xdeadbeefu;

    const uint32_t values[3] = { 0x0adc0de1u, 0xfeed0002u, 0x600d0003u };
    unsigned w = 0;
    for (unsigned i = 0; i < 3; ++i) {
        ibWords[w++] = pm4_type7(0x3d /* CP_MEM_WRITE */, 3);
        ibWords[w++] = (uint32_t) (targetIova + i * 4);
        ibWords[w++] = (uint32_t) ((targetIova + i * 4) >> 32);
        ibWords[w++] = values[i];
    }
    __asm__ volatile("dsb sy" ::: "memory");   // the mapping is non-cacheable; the GPU is an outer-shareable observer

    NativeAdrenoAbiSubmit submit;
    memset(&submit, 0, sizeof submit);
    submit.buffer_count = 1;
    submit.buffers[0].handle = ib.handle;
    submit.buffers[0].iova = ibIova;
    submit.buffers[0].bytes = w * 4;
    NativeAdrenoAbiSubmitReply reply;
    if (abi_call(NativeAdrenoMethodSubmit, &submit, sizeof submit, &reply, sizeof reply)) { caller("gpu", "submit", "failed"); return; }

    NativeAdrenoAbiTimestamp before, after;
    const bool haveBefore = abi_call(NativeAdrenoMethodGetTimestamp, NULL, 0, &before, sizeof before) == 0;
    NativeAdrenoAbiWaitFence wait = { reply.fence, 200000000ull };
    if (abi_call(NativeAdrenoMethodWaitFence, &wait, sizeof wait, NULL, 0)) {
        // A fence that never completes means the CP did not run the buffer.
        // The GPU clock and the fault counters say whether the CP is alive at
        // all (NaN: the timestamp method itself is unsupported).
        const bool haveAfter = abi_call(NativeAdrenoMethodGetTimestamp, NULL, 0, &after, sizeof after) == 0;
        NativeAdrenoAbiStatus status = { 0, 0 };
        abi_call(NativeAdrenoMethodGetStatus, NULL, 0, &status, sizeof status);
        snprintf(line, sizeof line, "fence=%llu ticks=%llu->%llu faults=%llu suspends=%llu",
                 (unsigned long long) reply.fence,
                 (unsigned long long) (haveBefore ? before.ticks : 0),
                 (unsigned long long) (haveAfter ? after.ticks : 0),
                 (unsigned long long) status.faults, (unsigned long long) status.suspends);
        caller("gpu", "fence", line);
        return;
    }

    __asm__ volatile("dsb sy" ::: "memory");
    const unsigned hits = (targetWords[0] == values[0]) + (targetWords[1] == values[1]) +
                          (targetWords[2] == values[2]) + (targetWords[3] == 0xdeadbeefu);
    snprintf(line, sizeof line, "hits=%u/%u fence=%llu t0=%08x t3=%08x", hits, 4u,
             (unsigned long long) reply.fence, targetWords[0], targetWords[3]);
    caller("gpu", "selftest", line);
}

static id trace_object(const char *kind);
static id trace_object_of(const char *className, const char *kind);

/** H236gt: the abandon point is newCommandQueue, so the queue itself has to be
 *  traced too.  It is an opaque object for Metal (a plugin builds both), and
 *  every selector the renderer sends that is not implemented is reported. */
@interface A540TraceQueue : NSObject
- (BOOL)setGPUPriority:(NSUInteger)priority;
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority;
- (NSUInteger)getGPUPriority;
- (NSUInteger)getBackgroundGPUPriority;
@end

/* Private initialiser of _MTLCommandBuffer (Metal 0x187A7C318): the only place
 * that writes _queue, without which -commit is a silent no-op. */
@interface NSObject (A540TraceCommandBufferInit)
- (id)initWithQueue:(id)queue retainedReferences:(BOOL)retained synchronousDebugMode:(BOOL)synchronous;
@end

@implementation A540TraceQueue

/** H236hq: the base _MTLCommandBuffer writes _queue only in
 *  -initWithQueue:retainedReferences:synchronousDebugMode: (Metal 0x187A7C318);
 *  without it -commit/-enqueue are silent no-ops and -waitUntilCompleted waits
 *  forever (0x187AC6180).  The queue hands out buffers created through that
 *  initialiser and answers the two messages the base -commit sends. */
- (id)commandBuffer
{
    /* H236hq: the private initialiser dereferences Metal state at +0x30 that only
     * a real _MTLCommandBuffer owns, so calling it on a runtime subclass
     * segfaults (addr=0x30 right after this method).  The self-completing stub
     * that kept ho's composition path alive is therefore kept; -commit's
     * semantics can only be exercised once a real buffer exists. */
    id buffer = trace_object_of("_MTLCommandBuffer", "cmdbuf");
    caller("queue", "commandBuffer", "self-completing");
    return buffer;
}

- (void)enqueueCommandBuffer:(id)buffer
{
    caller("queue", "enqueueCommandBuffer:", buffer ? "buffer=1" : "buffer=0");
}

- (void)commitCommandBuffer:(id)buffer wake:(BOOL)wake
{
    caller("queue", "commitCommandBuffer:wake:", wake ? "wake=1" : "wake=0");
    if ([buffer respondsToSelector:@selector(commandBufferDidComplete:startTime:completionTime:error:)])
        [self commandBufferDidComplete:buffer startTime:0 completionTime:0 error:nil];
}

/* Signature confirmed from Metal 0x187A8A380: the two times arrive in x3/x4,
 * i.e. uint64_t, not double. */
- (void)commandBufferDidComplete:(id)buffer
                       startTime:(unsigned long long)start
                  completionTime:(unsigned long long)completion
                           error:(id)error
{
    char detail[96];
    snprintf(detail, sizeof detail, "buffer=%d start=%llu end=%llu",
             buffer ? 1 : 0, start, completion);
    caller("queue", "commandBufferDidComplete:", detail);
}

/** H236hl: Metal sends a stream of private void setters (setSubmissionQueue:,
 *  setCompletionQueue:, setGPUPriority:, …).  Answering one by letting
 *  -doesNotRecognizeSelector: return leaves the caller with a value it does not
 *  expect and CoreFoundation traps (SIGILL right after setGPUPriority:), so a
 *  generic void setter forwarder answers all of them and logs the name. */
/** H236hn: after the depth/stencil state the renderer's stream is not only
 *  `set…:` (the blit pass sends copyFromTexture:…).  Every unimplemented
 *  selector with arguments is answered as a void method taking that many
 *  objects — the colon count is the argument count — and logged. */
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector
{
    static char types[16][64];
    static unsigned slot;
    const char *name = sel_getName(selector);
    unsigned arguments = 0;
    for (const char *cursor = name; *cursor; ++cursor)
        if (*cursor == ':') ++arguments;
    if (arguments && arguments <= 12) {
        char *text = types[slot++ & 15];
        unsigned at = 0;
        text[at++] = 'v';
        text[at++] = '@';
        text[at++] = ':';
        for (unsigned index = 0; index < arguments; ++index) text[at++] = '@';
        text[at] = 0;
        char detail[96];
        snprintf(detail, sizeof detail, "sel=%s args=%u types=%s", name, arguments + 2, text);
        caller("queue", "signature", detail);
        return [NSMethodSignature signatureWithObjCTypes:text];
    }
    return [super methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
    caller("queue", "forward:", sel_getName([invocation selector]));
}

- (void)doesNotRecognizeSelector:(SEL)selector
{
    caller("queue", "doesNotRecognize:", sel_getName(selector));
}

- (id)newCommandBuffer { caller("queue", "newCommandBuffer", ""); return trace_object_of("_MTLCommandBuffer", "cmdbuf"); }
- (id)commandBufferWithDescriptor:(id)descriptor
{
    caller("queue", "commandBufferWithDescriptor:", descriptor ? "descriptor=1" : "descriptor=0");
    return trace_object_of("_MTLCommandBuffer", "cmdbuf");
}
- (void)setLabel:(id)label { caller("queue", "setLabel:", label ? "label=1" : "label=0"); }
- (id)device { caller("queue", "device", ""); return gDeviceInstance; }
- (unsigned long long)maxCommandBufferCount { caller("queue", "maxCommandBufferCount", ""); return 64; }

/* H427: CMMTLCommandQueue forwards private queue-priority selectors to this
 * object through forwardingTargetForSelector:.  The generic void-signature
 * shim below is not sufficient because forwardingTargetForSelector: first asks
 * the target whether it responds.  These four exact methods make the wrapper's
 * forwarding contract valid; priorities are recorded as scheduling hints and
 * do not alter command-buffer behavior. */
- (BOOL)setGPUPriority:(NSUInteger)priority
{
    gTraceGPUPriority = priority;
    value("queue", "setGPUPriority:", "priority", priority);
    return YES;
}

- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority
{
    gTraceBackgroundGPUPriority = priority;
    value("queue", "setBackgroundGPUPriority:", "priority", priority);
    return YES;
}

- (NSUInteger)getGPUPriority
{
    caller("queue", "getGPUPriority", "");
    return gTraceGPUPriority;
}

- (NSUInteger)getBackgroundGPUPriority
{
    caller("queue", "getBackgroundGPUPriority", "");
    return gTraceBackgroundGPUPriority;
}
/** H236gv: after -setLabel: Metal hands the queue its IO submission queue
 *  through this private setter; returning nil here (unimplemented) is exactly
 *  where it gave up.  The argument is recorded, nothing else. */
- (void)setSubmissionQueue:(id)submission
{
    caller("queue", "setSubmissionQueue:", submission ? "submission=1" : "submission=0");
}

/** H236gw: the renderer installs the queue's IO mailboxes one setter at a time
 *  (submission queue, then completion queue); each unimplemented one ends the
 *  attempt.  Every void setter is accepted and recorded in one place. */
- (void)setCompletionQueue:(id)completion
{
    caller("queue", "setCompletionQueue:", completion ? "completion=1" : "completion=0");
}

- (void)setCommandBufferQueue:(id)value { caller("queue", "setCommandBufferQueue:", value ? "value=1" : "value=0"); }
- (void)setPriority:(id)value { caller("queue", "setPriority:", value ? "value=1" : "value=0"); }
- (void)setPurgeableState:(id)value { caller("queue", "setPurgeableState:", value ? "value=1" : "value=0"); }

- (void)insertDebugCaptureBoundary { caller("queue", "insertDebugCaptureBoundary", ""); }
- (void)dealloc { caller("queue", "dealloc", ""); }

@end

/** H236ha: every creation call must answer an object.  The published bridge
 *  device does the same (nmb_* handles) and Metal then carries on to its device
 *  information queries; answering nil instead makes Metal dereference NULL in
 *  its own bookkeeping (gz: SIGSEGV 38 ms after the depth/stencil state). */
/* H236hp: the stub objects derive from the real Metal classes but cannot carry
 * our own ivars, so their scalar answers live in a side table filled from the
 * descriptors they were created with.  Without this, -width/-pixelFormat/etc.
 * run the real (uninitialised) implementations and return garbage with no log
 * line, which is what made CoreAnimation drop every frame in ho. */
struct TraceStorage {
    __unsafe_unretained id object;
    unsigned long long length, width, height, pixelFormat, textureType, storageMode;
    unsigned long long mipmaps, samples, usage, arrayLength, gpuAddress;
    void *contents;
    void *iosurface;             /* H236hs: the drawable's surface, when there is one */
    unsigned long long plane, bytesPerRow;
};

static struct TraceStorage gStorage[512];
static unsigned gStorageCount;

static struct TraceStorage *storage_for(id object, bool create)
{
    for (unsigned index = 0; index < gStorageCount; ++index)
        if (gStorage[index].object == object) return &gStorage[index];
    if (!create || gStorageCount >= 512) return NULL;
    struct TraceStorage *entry = &gStorage[gStorageCount++];
    memset(entry, 0, sizeof *entry);
    entry->object = object;
    return entry;
}

/* H236hs: the presentable surface.  CoreAnimation hands the render server a
 * drawable only through -newTextureWithDescriptor:iosurface:plane:, and the
 * surface behind it is what a present would put on the panel.  The plugin
 * records the surface on the texture it made, and offers it once to the display
 * hand-off (boot-arg sheng-fb-gpu=1) so the log answers whether the plugin can
 * reach the panel at all.  The IOSurface queries are resolved by name: this
 * bundle links no IOSurface framework. */
typedef struct __IOSurface *A540Surface;
typedef size_t (*A540SurfaceQuery)(A540Surface);

static A540SurfaceQuery gSurfaceWidth, gSurfaceHeight, gSurfaceRowBytes, gSurfaceAllocSize;
static void *(*gSurfaceBase)(A540Surface);
static uint32_t (*gSurfaceID)(A540Surface);

static void load_surface_queries(void)
{
    static bool tried;
    if (tried) return;
    tried = true;
    gSurfaceWidth = (A540SurfaceQuery) dlsym(RTLD_DEFAULT, "IOSurfaceGetWidth");
    gSurfaceHeight = (A540SurfaceQuery) dlsym(RTLD_DEFAULT, "IOSurfaceGetHeight");
    gSurfaceRowBytes = (A540SurfaceQuery) dlsym(RTLD_DEFAULT, "IOSurfaceGetBytesPerRow");
    gSurfaceAllocSize = (A540SurfaceQuery) dlsym(RTLD_DEFAULT, "IOSurfaceGetAllocSize");
    gSurfaceBase = (void *(*)(A540Surface)) dlsym(RTLD_DEFAULT, "IOSurfaceGetBaseAddress");
    gSurfaceID = (uint32_t (*)(A540Surface)) dlsym(RTLD_DEFAULT, "IOSurfaceGetID");
}

/* One attempt per boot: whether the display driver's GPU hand-off answers on this
 * connection decides whether a presented surface can reach the panel from here. */
static void offer_surface_to_display(void *surface, const char *sel)
{
    if (!surface) { caller("cmdbuf", sel, "display=no-surface"); return; }
    static bool probed;
    if (probed) return;
    probed = true;
    load_surface_queries();
    if (!gSurfaceBase || !gSurfaceWidth || !gSurfaceHeight || !gSurfaceRowBytes || !gSurfaceAllocSize) {
        caller("cmdbuf", sel, "display=no-iosurface-api");
        return;
    }
    struct { uint32_t version, format; uint64_t width, height, stride, bytes; } mode;
    memset(&mode, 0, sizeof mode);
    uint32_t status = handoff_call(0x7000, NULL, 0, &mode, sizeof mode);
    char detail[180];
    if (status) {
        snprintf(detail, sizeof detail, "display=no-handoff rc=0x%x", status);
        caller("cmdbuf", sel, detail);
        return;
    }
    snprintf(detail, sizeof detail, "display mode=%ux%u stride=%llu bytes=%llu fmt=%u",
             (unsigned) mode.width, (unsigned) mode.height, mode.stride, mode.bytes, mode.format);
    caller("cmdbuf", sel, detail);
    struct { uint64_t address, bytes; uint32_t width, height, stride, format; } present;
    memset(&present, 0, sizeof present);
    present.address = (uint64_t) (uintptr_t) gSurfaceBase((A540Surface) surface);
    present.bytes = (uint64_t) gSurfaceAllocSize((A540Surface) surface);
    present.width = (uint32_t) gSurfaceWidth((A540Surface) surface);
    present.height = (uint32_t) gSurfaceHeight((A540Surface) surface);
    present.stride = (uint32_t) gSurfaceRowBytes((A540Surface) surface);
    present.format = 1;   /* NGP_BGRX8888 */
    struct { uint64_t sequence, bytes; } transfer;
    memset(&transfer, 0, sizeof transfer);
    status = handoff_call(0x7001, &present, sizeof present, &transfer, sizeof transfer);
    snprintf(detail, sizeof detail, "display present rc=0x%x seq=%llu bytes=%llu src=%ux%u stride=%u",
             status, transfer.sequence, transfer.bytes, present.width, present.height, present.stride);
    caller("cmdbuf", sel, detail);
}

/* The drawable is CoreAnimation's object: its texture is the surface's texture. */
static void present_drawable(id drawable, const char *sel)
{
    char detail[180];
    if (!drawable) { caller("cmdbuf", sel, "drawable=0"); return; }
    id texture = [drawable respondsToSelector:@selector(texture)] ? [drawable texture] : nil;
    void *surface = nil;
    if (texture && [texture respondsToSelector:@selector(iosurface)])
        surface = (void *) (uintptr_t) [texture iosurface];
    load_surface_queries();
    if (!surface) {
        snprintf(detail, sizeof detail, "drawable=1 texture=%d surface=0", texture ? 1 : 0);
        caller("cmdbuf", sel, detail);
        return;
    }
    snprintf(detail, sizeof detail, "drawable=1 texture=%d surface=1 id=%u %llux%llu stride=%llu bytes=%llu",
             texture ? 1 : 0, gSurfaceID ? gSurfaceID((A540Surface) surface) : 0,
             gSurfaceWidth ? (unsigned long long) gSurfaceWidth((A540Surface) surface) : 0,
             gSurfaceHeight ? (unsigned long long) gSurfaceHeight((A540Surface) surface) : 0,
             gSurfaceRowBytes ? (unsigned long long) gSurfaceRowBytes((A540Surface) surface) : 0,
             gSurfaceAllocSize ? (unsigned long long) gSurfaceAllocSize((A540Surface) surface) : 0);
    caller("cmdbuf", sel, detail);
    offer_surface_to_display(surface, sel);
}

@interface A540TraceObject : NSObject
{
@public
    const char *kind;
}
@end

@implementation A540TraceObject

- (unsigned long long)width { struct TraceStorage *e = storage_for(self, false); return e ? e->width : 0; }
- (unsigned long long)height { struct TraceStorage *e = storage_for(self, false); return e ? e->height : 0; }
- (unsigned long long)depth { return 1; }
- (unsigned long long)pixelFormat { struct TraceStorage *e = storage_for(self, false); return e ? e->pixelFormat : 0; }
- (unsigned long long)textureType { struct TraceStorage *e = storage_for(self, false); return e ? e->textureType : 0; }
- (unsigned long long)storageMode { struct TraceStorage *e = storage_for(self, false); return e ? e->storageMode : 0; }
- (unsigned long long)mipmapLevelCount { struct TraceStorage *e = storage_for(self, false); return (e && e->mipmaps) ? e->mipmaps : 1; }
- (unsigned long long)sampleCount { struct TraceStorage *e = storage_for(self, false); return (e && e->samples) ? e->samples : 1; }
- (unsigned long long)usage { struct TraceStorage *e = storage_for(self, false); return e ? e->usage : 0; }
- (unsigned long long)arrayLength { struct TraceStorage *e = storage_for(self, false); return (e && e->arrayLength) ? e->arrayLength : 1; }
- (unsigned long long)length { struct TraceStorage *e = storage_for(self, false); return e ? e->length : 0; }
- (unsigned long long)gpuAddress { struct TraceStorage *e = storage_for(self, false); return e ? e->gpuAddress : 0; }
- (void *)contents { struct TraceStorage *e = storage_for(self, false); return e ? e->contents : NULL; }
- (void *)iosurface { struct TraceStorage *e = storage_for(self, false); return e ? e->iosurface : NULL; }
- (unsigned long long)iosurfacePlane { struct TraceStorage *e = storage_for(self, false); return e ? e->plane : 0; }
- (unsigned long long)bytesPerRow { struct TraceStorage *e = storage_for(self, false); return e ? e->bytesPerRow : 0; }
- (unsigned long long)bufferOffset { return 0; }
- (unsigned long long)bufferBytesPerRow { struct TraceStorage *e = storage_for(self, false); return e ? e->bytesPerRow : 0; }

/* H260: backboardd asks the render command encoder for its tile geometry every
 * frame (-tileWidth/-tileHeight/-tileDepth; CoreFoundation ____forwarding___
 * + 0x520 with x0=0 was the SIGTRAP that killed it 11 times per boot).  Apple's
 * TBDR tile is 32x32; the values are also logged on first use. */
/* H277: the encoders are instances of the real _MTLRenderCommandEncoder subclassed with
 * these methods, so the base class answers -setRenderPipelineState: and the draw selectors
 * silently and nothing appears in the trace.  Measured here instead, so "CA never draws"
 * stops being an inference from missing log lines. */
static unsigned gPipelineBinds, gPipelineBindLogged, gDispatchCalls;

- (void)setRenderPipelineState:(id)state
{
    ++gPipelineBinds;
    if (gPipelineBindLogged < 8)
    {
        ++gPipelineBindLogged;
        caller(kind, "setRenderPipelineState", state ? "state=1" : "state=0");
    }
}

- (void)dispatchThreads:(MTLSize)threads threadsPerThreadgroup:(MTLSize)group
{
    ++gDispatchCalls;
    char detail[128];
    snprintf(detail, sizeof detail, "threads=%llux%llux%llu group=%llux%llux%llu",
             (unsigned long long) threads.width, (unsigned long long) threads.height,
             (unsigned long long) threads.depth, (unsigned long long) group.width,
             (unsigned long long) group.height, (unsigned long long) group.depth);
    if (gDispatchCalls <= 4) caller(kind, "dispatchThreads", detail);
}

- (unsigned long long)tileWidth
{
    static unsigned logged;
    if (logged < 4) { logged++; caller("tile", "tileWidth", "32"); }
    return 32;
}
- (unsigned long long)tileHeight
{
    static unsigned logged;
    if (logged < 4) { logged++; caller("tile", "tileHeight", "32"); }
    return 32;
}
/* H268: the draw path is where "a frame exists" becomes measurable.  Count
 * every draw the renderer issues and log the first few plus a summary on commit. */
static unsigned gDrawCalls;
static unsigned long long gDrawPrimitives;

- (void)drawPrimitives:(NSUInteger)type vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount
{
    char detail[80];
    gDrawCalls++;
    gDrawPrimitives += (unsigned long long)vertexCount;
    if (gDrawCalls <= 8 || (gDrawCalls % 32) == 0) {
        snprintf(detail, sizeof detail, "type=%llu count=%llu total=%u prims=%llu",
                 (unsigned long long)type, (unsigned long long)vertexCount,
                 gDrawCalls, gDrawPrimitives);
        caller(kind, "drawPrimitives:vertexStart:vertexCount:", detail);
    }
}

- (void)drawPrimitives:(NSUInteger)type vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount instanceCount:(NSUInteger)instanceCount
{
    char detail[80];
    gDrawCalls++;
    gDrawPrimitives += (unsigned long long)vertexCount;
    if (gDrawCalls <= 8 || (gDrawCalls % 32) == 0) {
        snprintf(detail, sizeof detail, "type=%llu count=%llu inst=%llu total=%u",
                 (unsigned long long)type, (unsigned long long)vertexCount,
                 (unsigned long long)instanceCount, gDrawCalls);
        caller(kind, "drawPrimitives:...instanceCount:", detail);
    }
}

- (void)drawIndexedPrimitives:(NSUInteger)type indexCount:(NSUInteger)indexCount indexType:(NSUInteger)indexType indexBuffer:(id)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset
{
    char detail[80];
    gDrawCalls++;
    gDrawPrimitives += (unsigned long long)indexCount;
    if (gDrawCalls <= 8 || (gDrawCalls % 32) == 0) {
        snprintf(detail, sizeof detail, "type=%llu idx=%llu total=%u prims=%llu",
                 (unsigned long long)type, (unsigned long long)indexCount,
                 gDrawCalls, gDrawPrimitives);
        caller(kind, "drawIndexedPrimitives:...", detail);
    }
}

- (void)drawIndexedPrimitives:(NSUInteger)type indexCount:(NSUInteger)indexCount indexType:(NSUInteger)indexType indexBuffer:(id)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset instanceCount:(NSUInteger)instanceCount
{
    char detail[80];
    gDrawCalls++;
    gDrawPrimitives += (unsigned long long)indexCount;
    if (gDrawCalls <= 8 || (gDrawCalls % 32) == 0) {
        snprintf(detail, sizeof detail, "type=%llu idx=%llu inst=%llu total=%u",
                 (unsigned long long)type, (unsigned long long)indexCount,
                 (unsigned long long)instanceCount, gDrawCalls);
        caller(kind, "drawIndexedPrimitives:...instanceCount:", detail);
    }
}

- (unsigned long long)tileDepth
{
    static unsigned logged;
    if (logged < 4) { logged++; caller("tile", "tileDepth", "1"); }
    return 1;
}

/** H236hl: Metal sends a stream of private void setters (setSubmissionQueue:,
 *  setCompletionQueue:, setGPUPriority:, …).  Answering one by letting
 *  -doesNotRecognizeSelector: return leaves the caller with a value it does not
 *  expect and CoreFoundation traps (SIGILL right after setGPUPriority:), so a
 *  generic void setter forwarder answers all of them and logs the name. */
/** H236hn: after the depth/stencil state the renderer's stream is not only
 *  `set…:` (the blit pass sends copyFromTexture:…).  Every unimplemented
 *  selector with arguments is answered as a void method taking that many
 *  objects — the colon count is the argument count — and logged. */
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector
{
    static char types[16][64];
    static unsigned slot;
    const char *name = sel_getName(selector);
    unsigned arguments = 0;
    for (const char *cursor = name; *cursor; ++cursor)
        if (*cursor == ':') ++arguments;
    if (arguments && arguments <= 12) {
        char *text = types[slot++ & 15];
        unsigned at = 0;
        text[at++] = 'v';
        text[at++] = '@';
        text[at++] = ':';
        for (unsigned index = 0; index < arguments; ++index) text[at++] = '@';
        text[at] = 0;
        return [NSMethodSignature signatureWithObjCTypes:text];
    }
    return [super methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
    caller("kind", "forward:", sel_getName([invocation selector]));
}

- (void)doesNotRecognizeSelector:(SEL)selector
{
    caller(kind, "doesNotRecognize:", sel_getName(selector));
}

/** H236hm: the render path itself.  After the depth/stencil state and the
 *  textures, CA asks the command buffer for a render command encoder; answering
 *  nothing there ended the run.  The encoders are stubs and the encoding
 *  setters are answered by the generic forwarder, so the first frame reaches
 *  -commit, which is where the driver's own submission will go. */
- (id)renderCommandEncoderWithDescriptor:(id)descriptor
{
    caller(kind, "renderCommandEncoderWithDescriptor:", descriptor ? "descriptor=1" : "descriptor=0");
    return trace_object_of("_MTLRenderCommandEncoder", "encoder");
}

- (id)computeCommandEncoderWithDescriptor:(id)descriptor
{
    caller(kind, "computeCommandEncoderWithDescriptor:", descriptor ? "descriptor=1" : "descriptor=0");
    return trace_object_of("_MTLComputeCommandEncoder", "encoder");
}

- (id)blitCommandEncoder
{
    caller(kind, "blitCommandEncoder", "");
    return trace_object_of("_MTLBlitCommandEncoder", "encoder");
}

- (id)parallelRenderCommandEncoderWithDescriptor:(id)descriptor
{
    caller(kind, "parallelRenderCommandEncoderWithDescriptor:", descriptor ? "descriptor=1" : "descriptor=0");
    return trace_object_of("_MTLParallelRenderCommandEncoder", "encoder");
}

- (void)endEncoding { caller(kind, "endEncoding", ""); }
/** H236hs: the present point.  The drawable's surface is recorded, offered to
 *  the display hand-off, and the frame is completed through the queue, whose
 *  -commandBufferDidComplete: takes uint64_t times (Metal 0x187A8A380: x3/x4). */
- (void)presentDrawable:(id)drawable
{
    present_drawable(drawable, "presentDrawable:");
    if (gQueueInstance && [gQueueInstance respondsToSelector:@selector(commandBufferDidComplete:startTime:completionTime:error:)])
        [gQueueInstance commandBufferDidComplete:self startTime:0 completionTime:0 error:nil];
}
- (void)presentDrawable:(id)drawable atTime:(double)time
{
    char detail[64];
    snprintf(detail, sizeof detail, "at=%llu", (unsigned long long) (time * 1e9));
    caller(kind, "presentDrawable:atTime:", detail);
    [self presentDrawable:drawable];
}
- (void)presentDrawable:(id)drawable afterMinimumDuration:(double)duration
{
    char detail[64];
    snprintf(detail, sizeof detail, "after=%llu", (unsigned long long) (duration * 1e9));
    caller(kind, "presentDrawable:afterMinimumDuration:", detail);
    [self presentDrawable:drawable];
}
/* H236ho: Metal's own -commit/-waitUntilCompleted are unusable here.  The base
 * _MTLCommandBuffer keeps _queue only if -initWithQueue:retainedReferences:
 * synchronousDebugMode: ran, and without a queue -commit is a silent no-op
 * while -waitUntilCompleted blocks forever on _status (Metal 0x187AC6180), which
 * is exactly the silent stop after the third render encoder.  The stub is
 * therefore self-completing: it reports status 2 and returns immediately, so the
 * frame pipeline keeps running and the draw path is exercised. */
- (void)commit
{
    caller(kind, "commit", "self-completed");
}

- (void)waitUntilCompleted { caller(kind, "waitUntilCompleted", "immediate"); }
- (void)waitUntilScheduled { caller(kind, "waitUntilScheduled", "immediate"); }
- (unsigned long long)status { caller(kind, "status", "completed"); return 2; }
- (id)error { return nil; }
- (id)device { return gDeviceInstance; }
- (id)commandQueue { return gDeviceInstance ? (id) gQueueInstance : nil; }

- (void)dealloc
{
    char detail[128];
    snprintf(detail, sizeof detail, "binds=%u draws=%llu dispatch=%u", gPipelineBinds,
             gDrawPrimitives, gDispatchCalls);
    caller(kind, "dealloc", detail);
}

@end

static id trace_object(const char *kind)
{
    A540TraceObject *object = [[A540TraceObject alloc] init];
    object->kind = kind;
    return object;
}

/** H236hh: Metal's own objects are class-gated (the device itself had to pass
 *  `isSubclassOfClass:`), so a plain NSObject handed back from a creation call
 *  is refused with an assertion (backboardd SIGABRT right after the depth/
 *  stencil state was made).  The stub is therefore built as a runtime subclass
 *  of the real class Metal expects, with the logging methods copied over. */
static id trace_object_of(const char *className, const char *kind)
{
    static struct { const char *name; Class cls; } cache[24];
    static unsigned cached;
    Class base = objc_getClass(className);
    if (!base) return trace_object(kind);
    Class cls = Nil;
    for (unsigned i = 0; i < cached; ++i)
        if (!strcmp(cache[i].name, className)) { cls = cache[i].cls; break; }
    if (!cls) {
        char name[96];
        snprintf(name, sizeof name, "A540Trace_%s", className);
        cls = objc_allocateClassPair(base, name, 0);
        if (!cls) return trace_object(kind);
        unsigned count = 0;
        Method *methods = class_copyMethodList([A540TraceObject class], &count);
        for (unsigned index = 0; index < count; ++index)
            class_addMethod(cls, method_getName(methods[index]),
                            method_getImplementation(methods[index]), method_getTypeEncoding(methods[index]));
        free(methods);
        objc_registerClassPair(cls);
        if (cached < sizeof cache / sizeof cache[0]) { cache[cached].name = className; cache[cached].cls = cls; ++cached; }
    }
    A540TraceObject *object = [[cls alloc] init];
    object->kind = kind;
    return object;
}

/** H236hk: the abort came from +[MTLLoader sliceIDForDevice:...] line 666,
 *  which is `MTLReportFailure` after `[device targetDeviceArchitecture]`
 *  returned nil (Metal +0xa3e4 -> +0x14ef54 = _MTLReportFailure.cold.1).
 *  CA loads a pre-compiled metallib (MTLBinaryArchive) and needs that
 *  architecture object to pick a slice.  The plugin supplies one. */
@interface A540TraceArchitecture : NSObject
@end

@implementation A540TraceArchitecture

- (unsigned)cpuType { caller("arch", "cpuType", ""); return 0x0100000Cu; } /* CPU_TYPE_ARM64 */
- (unsigned)subType { caller("arch", "subType", ""); return 0; }
- (unsigned long long)driverVersion { caller("arch", "driverVersion", ""); return 0; }
- (unsigned)versionCombined { caller("arch", "versionCombined", ""); return 0; }
- (void)doesNotRecognizeSelector:(SEL)selector { caller("arch", "doesNotRecognize:", sel_getName(selector)); }
- (void)dealloc { caller("arch", "dealloc", ""); }

@end

static id trace_architecture(void)
{
    static Class cls;
    static bool tried;
    if (!tried) {
        tried = true;
        Class base = objc_getClass("MTLTargetDeviceArchitecture");
        if (base) {
            cls = objc_allocateClassPair(base, "A540TraceArch", 0);
            if (cls) {
                unsigned count = 0;
                Method *methods = class_copyMethodList([A540TraceArchitecture class], &count);
                for (unsigned index = 0; index < count; ++index)
                    class_addMethod(cls, method_getName(methods[index]),
                                    method_getImplementation(methods[index]), method_getTypeEncoding(methods[index]));
                free(methods);
                objc_registerClassPair(cls);
            }
        }
    }
    id object = cls ? [[cls alloc] init] : [[A540TraceArchitecture alloc] init];
    caller("dev", "targetDeviceArchitecture", cls ? "real-base" : "plain-base");
    return object;
}

@interface A540TraceDevice : _MTLDevice
@end

@implementation A540TraceDevice

/** H236gu: an empty featureProfile dictionary makes Metal reject the device
 *  before it asks anything else (gt), so the selector is left unimplemented:
 *  it reaches -doesNotRecognizeSelector:, returns nil, and Metal carries on to
 *  -maxBufferLength and -newCommandQueue (gs). */

/** Runs when the image is loaded: the only proof that the bundle was accepted.
 *  It must not call the ABI (+load did, and backboardd aborted each time). */
+ (void)load
{
    gLoaded = true;
    install_exception_reporters();
    install_crash_reporter();
    // The crash address is only meaningful with the ASLR slide: every image in
    // the process (shared cache included) is moved by the same amount.
    {
        char line[96];
        snprintf(line, sizeof line, "slide=0x%llx", (unsigned long long) _dyld_get_image_vmaddr_slide(0));
        emit(line);
    }
    // H236gs: Metal's device registration asserts that the plugin's device
    // conforms to MTLDevice and to the private MTLDeviceSPI.  The target's own
    // drivers inherit that from their IOGPU base; a plugin class has to declare
    // it, and without it the assertion aborts the hosting process (gl).
    class_addProtocol(self, @protocol(MTLDevice));
    if (Protocol *spi = objc_getProtocol("MTLDeviceSPI")) class_addProtocol(self, spi);
}

+ (void)initialize
{
    if (self != [A540TraceDevice class]) return;
    caller("dev", "initialize", gLoaded ? "loaded=1" : "loaded=0");
}

+ (id)alloc
{
    caller("cls", "alloc", "");
    return [super alloc];
}

/** Report instead of aborting: the message Metal sends when it gives up is the
 *  most valuable line of the whole inventory. */
- (void)doesNotRecognizeSelector:(SEL)selector
{
    caller("dev", "doesNotRecognize:", sel_getName(selector));
}

+ (void)doesNotRecognizeSelector:(SEL)selector
{
    caller("cls", "doesNotRecognize:", sel_getName(selector));
}

/** H236hl: Metal sends a stream of private void setters (setSubmissionQueue:,
 *  setCompletionQueue:, setGPUPriority:, …).  Answering one by letting
 *  -doesNotRecognizeSelector: return leaves the caller with a value it does not
 *  expect and CoreFoundation traps (SIGILL right after setGPUPriority:), so a
 *  generic void setter forwarder answers all of them and logs the name. */
/** H236hn: after the depth/stencil state the renderer's stream is not only
 *  `set…:` (the blit pass sends copyFromTexture:…).  Every unimplemented
 *  selector with arguments is answered as a void method taking that many
 *  objects — the colon count is the argument count — and logged. */
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector
{
    static char types[16][64];
    static unsigned slot;
    const char *name = sel_getName(selector);
    unsigned arguments = 0;
    for (const char *cursor = name; *cursor; ++cursor)
        if (*cursor == ':') ++arguments;
    if (arguments && arguments <= 12) {
        char *text = types[slot++ & 15];
        unsigned at = 0;
        text[at++] = 'v';
        text[at++] = '@';
        text[at++] = ':';
        for (unsigned index = 0; index < arguments; ++index) text[at++] = '@';
        text[at] = 0;
        return [NSMethodSignature signatureWithObjCTypes:text];
    }
    return [super methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
    caller("dev", "forward:", sel_getName([invocation selector]));
}


- (instancetype)init
{
    caller("dev", "init", "");
    return self;
}

- (instancetype)initWithAcceleratorPort:(unsigned)port
{
    char detail[64];
    snprintf(detail, sizeof detail, "port=0x%x", port);
    caller("dev", "initWithAcceleratorPort:", detail);
    // H236hg: _MTLDevice -init (0x187ACF7C8) is the scaffolding every later
    // library/pipeline path dereferences without a null check: it creates
    // _libraryBuilder (0x178), _pipelineLibraryBuilder (0x180), the three
    // dispatch queues (0x118/0x120/0x128) and _progressTrackBufferStack.
    // Without it Metal segfaults (exc=1 code=1) right after the MSAA and
    // depth-stencil-texture gates, with no further message to the device.
    id base = [super init];
    if (!base) {
        caller("dev", "initWithAcceleratorPort:", "super-init-nil");
        return nil;
    }
    self = base;
    if (!connectAccelerator()) caller("dev", "initWithAcceleratorPort:", "no-tunnel");
    // H236go: _MTLDevice has no -initWithAcceleratorPort: of its own (gn proved
    // it); the plugin builds the device.  H236gq: the class must be a registered
    // _MTLDevice subclass that conforms to MTLDevice and MTLDeviceSPI, which is
    // what trace_device_class() builds.
    // H236gm showed that handing this instance back aborts Metal's registration;
    // H236gs adds the MTLDeviceSPI conformance the assertion asks for, so the
    // instance is offered again and the inventory follows if it is accepted.
    gDeviceInstance = self;
    caller("dev", "initWithAcceleratorPort:", "device=returned");
    /* H601: run the real GPU self-test once as a labelled component test (C6a
     * first half). Its submit/fence/readback is attributed to "gpu selftest",
     * never to CoreAnimation; CA draw/commit remain separately observed. */
    {
        static bool gGpuSelftestDone = false;
        if (!gGpuSelftestDone && gConnection) { gGpuSelftestDone = true; gpu_selftest(); }
    }
    schedule_display_probes();
    return self;
}

/** H236hd: disassembly of the target's Metal (see the subagent report,
 *  build-environment §45.32) settles what this protocol actually is:
 *
 *  - `featureProfile` is an NSUInteger profile bitmask, not a dictionary:
 *    Metal has no implementation of it, the plugin supplies it, and
 *    initLimits/initFeatureQueries/initGPUFamilySupport all read it.
 *  - `-[_MTLDevice supportsFamily:]` walks an inline std::vector at ivar
 *    +0x110 with `ldp` and NO null check, so it crashes (SIGSEGV) unless
 *    initFeatureQueries built that vector: gz's empty overrides were the bug.
 *  - initWorkarounds is a bare `ret`.
 *
 *  So the profile is provided and the base implementations are left alone. */
- (NSUInteger)featureProfile
{
    caller("dev", "featureProfile", "profile=1");
    return 1;
}


- (NSString *)name { caller("dev", "name", ""); return @"A540Trace"; }
- (uint64_t)registryID { caller("dev", "registryID", ""); return 0x540; }
- (unsigned long long)maxBufferLength { caller("dev", "maxBufferLength", ""); return 256ull << 20; }
- (BOOL)isHeadless { caller("dev", "isHeadless", ""); return NO; }
- (BOOL)isLowPower { caller("dev", "isLowPower", ""); return NO; }
- (BOOL)isRemovable { caller("dev", "isRemovable", ""); return NO; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { caller("dev", "depth24", ""); return YES; }

- (BOOL)supportsFeatureSet:(unsigned long long)featureSet
{
    value("dev", "supportsFeatureSet:", "fs", featureSet);
    return YES;
}

/** H236gy: with _MTLDevice as the base, Metal dereferences the base class's
 *  internal state right after -supportsFamily: and dies with SIGSEGV
 *  (NATIVE_TRAP sig=11).  A base that owns no Metal state cannot do that, so
 *  the class is plain NSObject again — this time with the protocol
 *  conformance that go/gp lacked, which is what made Metal skip +alloc then. */

/** H236gx: answering YES to Apple1 sent Metal into a path only a real device
 *  has and killed backboardd.  The stub now reports that it supports no GPU
 *  family, so the renderer takes its compatibility branch and keeps asking
 *  questions instead of dying. */
/** H236hg: no override here.  With featureProfile=1 the base class already
 *  keeps a valid _supportedGPUFamilies vector (Apple1/2/4/5/6/7, Mac1,
 *  Common1-3, MacCat1) and answering NO to everything only hides the data
 *  Metal uses to choose its fallbacks. */

- (id)targetDeviceArchitecture
{
    return trace_architecture();
}

- (unsigned long long)recommendedMaxWorkingSetSize { caller("dev", "recommendedMaxWorkingSetSize", ""); return 0; }
- (unsigned long long)currentAllocatedSize { caller("dev", "currentAllocatedSize", ""); return 0; }

- (id)newCommandQueue
{
    void *returnAddress = __builtin_return_address(0);
    A540TraceQueue *queue = [[A540TraceQueue alloc] init];
    gQueueInstance = queue;
    report_return_site("newCommandQueue", self, _cmd, queue, returnAddress);
    {
        const bool conforms = class_conformsToProtocol(object_getClass(queue), @protocol(MTLCommandQueue));
        char line[96];
        snprintf(line, sizeof line, "class=%s commandQueueProtocol=%d",
                 object_getClass(queue) ? class_getName(object_getClass(queue)) : "nil",
                 conforms ? 1 : 0);
        caller_priority("return", "queue_protocol", line);
    }
    char detail[64];
    snprintf(detail, sizeof detail, "process=%s", [[[NSProcessInfo processInfo] processName] UTF8String]);
    caller("dev", "newCommandQueue", detail);
    return queue;
}

- (id)newCommandQueueWithMaxCommandBufferCount:(unsigned long long)count
{
    void *returnAddress = __builtin_return_address(0);
    value("dev", "newCommandQueueWithMaxCommandBufferCount:", "count", count);
    report_return_site("newCommandQueueWithMaxCommandBufferCount:", self, _cmd, nil, returnAddress);
    return nil;
}

- (id)newBufferWithLength:(unsigned long long)length options:(unsigned long long)options
{
    char detail[64];
    snprintf(detail, sizeof detail, "length=%llu options=%llu", length, options);
    caller("dev", "newBufferWithLength:options:", detail);
    id buffer = trace_object_of("_MTLBuffer", "buffer");
    struct TraceStorage *store = storage_for(buffer, true);
    if (store) store->length = length;
    return buffer;
}

/* H428: CMMTLDevice forwards this standard Metal factory to the underlying
 * device.  The wrapper raises NSInvalidArgumentException when the target does
 * not respond, so return a traced _MTLBuffer and preserve the initial bytes
 * for the stub's -contents query. */
- (id)newBufferWithBytes:(const void *)pointer
                  length:(NSUInteger)length
                 options:(NSUInteger)options
{
    void *copy = NULL;
    if (pointer && length) {
        copy = malloc((size_t) length);
        if (copy) memcpy(copy, pointer, (size_t) length);
    }
    char detail[160];
    snprintf(detail, sizeof detail, "ptr=0x%llx length=%llu options=%llu copied=%d",
             (unsigned long long) (uintptr_t) pointer, (unsigned long long) length,
             (unsigned long long) options, copy ? 1 : 0);
    caller("dev", "newBufferWithBytes:length:options:", detail);
    id buffer = trace_object_of("_MTLBuffer", "buffer");
    struct TraceStorage *store = storage_for(buffer, true);
    if (store) {
        store->length = length;
        store->contents = copy;
    }
    return buffer;
}

/* H429: CMImaging also asks the wrapped device for a Metal heap.  Returning a
 * traced non-nil `_MTLHeap` keeps the standard factory contract and lets the
 * next concrete selector, if any, identify the remaining heap surface. */
- (id)newHeapWithDescriptor:(id)descriptor
{
    char detail[96];
    snprintf(detail, sizeof detail, "descriptor=%d class=%.48s",
             descriptor ? 1 : 0, descriptor ? object_getClassName(descriptor) : "nil");
    caller("dev", "newHeapWithDescriptor:", detail);
    return trace_object_of("_MTLHeap", "heap");
}

/* H236hs: both texture entry points record the same descriptor fields; the
 * surface one also keeps the surface, which is what -iosurface answers and what
 * a present would hand to the display. */
static void capture_texture(id texture, id descriptor)
{
    struct TraceStorage *store = storage_for(texture, true);
    if (!store || !descriptor) return;
    MTLTextureDescriptor *d = (MTLTextureDescriptor *) descriptor;
    store->width = [d width];
    store->height = [d height];
    store->pixelFormat = [d pixelFormat];
    store->textureType = [d textureType];
    store->storageMode = [d storageMode];
    store->mipmaps = [d mipmapLevelCount];
    store->samples = [d sampleCount];
    store->usage = [d usage];
    store->arrayLength = [d arrayLength];
}

- (id)newTextureWithDescriptor:(id)descriptor
{
    id texture = trace_object_of("_MTLTexture", "texture");
    struct TraceStorage *store = storage_for(texture, true);
    if (store && descriptor) {
        capture_texture(texture, descriptor);
        char detail[128];
        snprintf(detail, sizeof detail, "%llux%llu fmt=%llu type=%llu samples=%llu mips=%llu usage=0x%llx",
                 store->width, store->height, store->pixelFormat, store->textureType,
                 store->samples, store->mipmaps, store->usage);
        caller("dev", "newTextureWithDescriptor:", detail);
    } else {
        caller("dev", "newTextureWithDescriptor:", descriptor ? "no-storage" : "descriptor=0");
    }
    return texture;
}

/** H236hs: the drawable's texture.  CoreAnimation reaches this only with a
 *  surface it owns; until it does, no drawable exists and nothing can be
 *  presented.  The surface is recorded so -iosurface answers it and a present
 *  can offer it to the display. */
- (id)newTextureWithDescriptor:(id)descriptor iosurface:(void *)surface plane:(NSUInteger)plane
{
    id texture = trace_object_of("_MTLTexture", "texture");
    struct TraceStorage *store = storage_for(texture, true);
    if (store) {
        capture_texture(texture, descriptor);
        store->iosurface = surface;
        store->plane = plane;
        load_surface_queries();
        char detail[180];
        snprintf(detail, sizeof detail, "iosurface %llux%llu fmt=%llu plane=%llu id=%u stride=%llu bytes=%llu",
                 store->width, store->height, store->pixelFormat, store->plane,
                 (surface && gSurfaceID) ? gSurfaceID((A540Surface) surface) : 0,
                 (surface && gSurfaceRowBytes) ? (unsigned long long) gSurfaceRowBytes((A540Surface) surface) : 0,
                 (surface && gSurfaceAllocSize) ? (unsigned long long) gSurfaceAllocSize((A540Surface) surface) : 0);
        caller("dev", "newTextureWithDescriptor:iosurface:plane:", detail);
    }
    return texture;
}

- (id)newRenderPipelineStateWithDescriptor:(id)descriptor error:(id *)error
{
    char detail[160];
    if (descriptor) {
        MTLRenderPipelineDescriptor *pipelineDescriptor = (MTLRenderPipelineDescriptor *) descriptor;
        id vertex = [pipelineDescriptor vertexFunction], fragment = [pipelineDescriptor fragmentFunction];
        id attachments = [pipelineDescriptor colorAttachments];
        // colorAttachments is an MTLRenderPipelineColorAttachmentDescriptorArray:
        // its first entry answers pixelFormat.
        unsigned long long format = 0;
        if ([attachments respondsToSelector:@selector(objectAtIndexedSubscript:)])
            format = [[attachments objectAtIndexedSubscript:0] pixelFormat];
        const char *vertexName = vertex ? [[vertex name] UTF8String] : NULL;
        const char *fragmentName = fragment ? [[fragment name] UTF8String] : NULL;
        snprintf(detail, sizeof detail, "vs=%s fs=%s fmt0=%llu samples=%llu",
                 vertexName ? vertexName : "nil", fragmentName ? fragmentName : "nil",
                 format, (unsigned long long) [pipelineDescriptor rasterSampleCount]);
    } else {
        snprintf(detail, sizeof detail, "descriptor=0");
    }
    caller("dev", "newRenderPipelineStateWithDescriptor:error:", detail);
    return trace_object_of("_MTLRenderPipelineState", "pipeline");
}

- (id)newDepthStencilStateWithDescriptor:(id)descriptor
{
    caller("dev", "newDepthStencilStateWithDescriptor:", descriptor ? "descriptor=1" : "descriptor=0");
    return trace_object_of("_MTLDepthStencilState", "state");
}

- (id)newSamplerStateWithDescriptor:(id)descriptor
{
    caller("dev", "newSamplerStateWithDescriptor:", descriptor ? "descriptor=1" : "descriptor=0");
    return trace_object_of("_MTLSamplerState", "sampler");
}

- (id)newDefaultLibrary { caller("dev", "newDefaultLibrary", ""); return trace_object_of("_MTLLibrary", "library"); }
- (id)newFence { caller("dev", "newFence", ""); return trace_object_of("_MTLFence", "fence"); }
- (id)newEvent { caller("dev", "newEvent", ""); return trace_object_of("_MTLEvent", "event"); }
- (void)dealloc { caller("dev", "dealloc", ""); }

@end
