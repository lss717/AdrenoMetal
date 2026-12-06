// SPDX-License-Identifier: MIT
// H859: bounded backboardd display-service registration observer.
//
// This dylib is loaded only into backboardd through an added LC_LOAD_DYLIB.
// It uses Dyld symbol interposition, never inline executable-page patching.
// The intercepted threads only append fixed-size records and wake a reporter;
// console I/O is intentionally kept off the registration and dispatch paths.

#include <fcntl.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/message.h>
#include <poll.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

extern "C" const char *getprogname(void);

namespace {

constexpr const char kBuild[] = "H877_BBSVC";
constexpr const char kService[] = "com.apple.backboard.display.services";
constexpr uint32_t kTargetMessageId = 0x5b9173;
constexpr uint32_t kRingCapacity = 32;

enum EventKind : uint32_t {
    kEventLoad = 1,
    kEventRegisterEnter = 2,
    kEventRegisterReturn = 3,
    kEventConnectEnter = 4,
    kEventConnectReturn = 5,
    kEventDemuxEnter = 6,
    kEventDemuxReturn = 7,
    kEventUserEvent = 8,
};

constexpr uint32_t kH877Loaded = 1u << 0;
constexpr uint32_t kH877NoteHookResolved = 1u << 1;
constexpr uint32_t kH877NoteCalled = 1u << 2;

struct Event {
    volatile uint32_t published;
    uint32_t sequence;
    uint32_t kind;
    int32_t pid;
    uint32_t tid_lo;
    uint64_t time_ns;
    uint64_t elapsed_ns;
    uint64_t port;
    uint32_t message_id;
    uint32_t message_bits;
    uint32_t message_size;
    uint32_t service_port_match;
    int32_t result;
    char service[64];
};

static Event gEvents[kRingCapacity];
static volatile uint32_t gNextEvent;
static volatile uint32_t gDroppedEvents;
static volatile uint32_t gOutputFailures;
static volatile uint32_t gRegisteredServicePort;
static volatile int gWakeRead = -1;
static volatile int gWakeWrite = -1;
static volatile uint32_t gH877Mask;
static void (*gH877NoteOriginal)(void *);

static uint64_t now_ns(void)
{
    mach_timebase_info_data_t timebase = {};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS ||
        !timebase.numer || !timebase.denom) return 0;
    return (uint64_t)(((__uint128_t)mach_absolute_time() *
                       timebase.numer) / timebase.denom);
}

static uint64_t current_tid(void)
{
    uint64_t tid = 0;
    (void)pthread_threadid_np(nullptr, &tid);
    return tid;
}

static void copy_text(char *output, size_t size, const char *input)
{
    if (!size) return;
    if (!input) {
        output[0] = 0;
        return;
    }
    size_t index = 0;
    while (index + 1 < size && input[index]) {
        output[index] = input[index];
        ++index;
    }
    output[index] = 0;
}

static void wake_reporter(void)
{
    const int fd = __atomic_load_n(&gWakeWrite, __ATOMIC_ACQUIRE);
    if (fd < 0) return;
    const char byte = 'H';
    (void)write(fd, &byte, 1);
}

static void report_setup_failure(const char *reason)
{
    char line[160];
    const int length = snprintf(line, sizeof line,
                                "%s: event=reporter_unavailable pid=%d reason=%s\n",
                                kBuild, getpid(), reason);
    if (length <= 0) return;
    int output = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
    if (output >= 0) {
        (void)write(output, line, (size_t)length < sizeof line
                    ? (size_t)length : sizeof line - 1);
        close(output);
    }
    (void)write(STDERR_FILENO, line, (size_t)length < sizeof line
                ? (size_t)length : sizeof line - 1);
}

static void record_event(uint32_t kind, const char *service, uint64_t start_ns,
                         uint64_t port,
                         uint32_t message_id, uint32_t message_bits,
                         uint32_t message_size, uint32_t service_port_match,
                         int result)
{
    const uint32_t sequence = __atomic_fetch_add(&gNextEvent, 1, __ATOMIC_RELAXED);
    if (sequence >= kRingCapacity) {
        __atomic_fetch_add(&gDroppedEvents, 1, __ATOMIC_RELAXED);
        return;
    }
    Event *event = &gEvents[sequence];
    __atomic_store_n(&event->published, 0, __ATOMIC_RELAXED);
    event->sequence = sequence + 1;
    event->kind = kind;
    event->pid = getpid();
    event->tid_lo = (uint32_t)current_tid();
    event->time_ns = now_ns();
    event->elapsed_ns = start_ns && event->time_ns >= start_ns
        ? event->time_ns - start_ns : 0;
    event->port = port;
    event->message_id = message_id;
    event->message_bits = message_bits;
    event->message_size = message_size;
    event->service_port_match = service_port_match;
    event->result = result;
    copy_text(event->service, sizeof event->service, service);
    __atomic_store_n(&event->published, sequence + 1, __ATOMIC_RELEASE);
    wake_reporter();
}

static const char *event_name(uint32_t kind)
{
    switch (kind) {
    case kEventLoad: return "load";
    case kEventRegisterEnter: return "register_enter";
    case kEventRegisterReturn: return "register_return";
    case kEventConnectEnter: return "connect_enter";
    case kEventConnectReturn: return "connect_return";
    case kEventDemuxEnter: return "demux_enter";
    case kEventDemuxReturn: return "demux_return";
    case kEventUserEvent: return "user_event";
    default: return "unknown";
    }
}

static void drain_events(int output)
{
    static uint32_t consumed;
    const uint32_t written = __atomic_load_n(&gNextEvent, __ATOMIC_ACQUIRE);
    const uint32_t limit = written < kRingCapacity ? written : kRingCapacity;
    while (consumed < limit) {
        const Event *event = &gEvents[consumed];
        if (__atomic_load_n(&event->published, __ATOMIC_ACQUIRE) != consumed + 1) break;
        char line[320];
        const int length = snprintf(
            line, sizeof line,
            "%s: event=%s seq=%u pid=%d tid=%u t_ns=%llu dt_ns=%llu "
            "port=0x%llx id=0x%x bits=0x%x size=%u match=%u result=%d "
            "service=%s dropped=%u output_fail=%u\n",
            kBuild, event_name(event->kind), event->sequence, event->pid,
            event->tid_lo, (unsigned long long)event->time_ns,
            (unsigned long long)event->elapsed_ns,
            (unsigned long long)event->port,
            event->message_id, event->message_bits, event->message_size,
            event->service_port_match, event->result,
            event->service[0] ? event->service : "-",
            __atomic_load_n(&gDroppedEvents, __ATOMIC_RELAXED),
            __atomic_load_n(&gOutputFailures, __ATOMIC_RELAXED));
        if (length > 0 && output >= 0) {
            struct pollfd ready;
            ready.fd = output;
            ready.events = POLLOUT;
            ready.revents = 0;
            if (poll(&ready, 1, 20) > 0 && (ready.revents & POLLOUT)) {
                const size_t bytes = (size_t)length < sizeof line
                    ? (size_t)length : sizeof line - 1;
                if (write(output, line, bytes) != (ssize_t)bytes)
                    __atomic_fetch_add(&gOutputFailures, 1, __ATOMIC_RELAXED);
            } else {
                __atomic_fetch_add(&gOutputFailures, 1, __ATOMIC_RELAXED);
            }
        }
        ++consumed;
    }
}

static void *reporter_thread(void *)
{
    char stage_name[32];
    int output = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
    if (output < 0) output = STDERR_FILENO;
    for (;;) {
        snprintf(stage_name, sizeof stage_name, "H877BK-%08x",
                 __atomic_load_n(&gH877Mask, __ATOMIC_ACQUIRE));
        (void)pthread_setname_np(stage_name);
        drain_events(output);
        char wake[32];
        const int read_fd = __atomic_load_n(&gWakeRead, __ATOMIC_ACQUIRE);
        if (read_fd < 0) break;
        (void)read(read_fd, wake, sizeof wake);
    }
    return nullptr;
}

static bool wanted_service(const char *service)
{
    return service && strcmp(service, kService) == 0;
}

} // namespace

extern "C" mach_port_t GSRegisterPurpleNamedPort(const char *service);
extern "C" void dispatch_mach_connect(void *channel, mach_port_t receive,
                                       mach_port_t send, void *checkin);
extern "C" bool dispatch_mach_mig_demux(
    void *context, const struct mig_subsystem *const subsystems[],
    size_t count, void *message);
extern "C" mach_msg_header_t *dispatch_mach_msg_get_msg(void *message,
                                                         size_t *size);
extern "C" void __BKHIDNoteUserEventOccurredOnDisplay(void *display);

extern "C" mach_port_t h859_gs_register(const char *service)
{
    const bool wanted = wanted_service(service);
    const uint64_t started = wanted ? now_ns() : 0;
    if (wanted) {
        record_event(kEventRegisterEnter, service, started, 0, 0, 0, 0, 0, 0);
    }
    mach_port_t port = GSRegisterPurpleNamedPort(service);
    if (wanted) {
        const int result = port == MACH_PORT_NULL ? -1 : 0;
        record_event(kEventRegisterReturn, service, started, port, 0, 0, 0,
                     port != MACH_PORT_NULL ? 1 : 0, result);
        __atomic_store_n(&gRegisteredServicePort, (uint32_t)port,
                         __ATOMIC_RELEASE);
    }
    return port;
}

extern "C" void h859_dispatch_mach_connect(void *channel, mach_port_t receive,
                                            mach_port_t send, void *checkin)
{
    const uint32_t registered_port =
        __atomic_load_n(&gRegisteredServicePort, __ATOMIC_ACQUIRE);
    const bool wanted = receive != MACH_PORT_NULL &&
        registered_port != MACH_PORT_NULL && receive == registered_port;
    const uint64_t started = wanted ? now_ns() : 0;
    if (wanted) {
        record_event(kEventConnectEnter, kService, started, receive, 0, 0, 0, 1, 0);
    }
    dispatch_mach_connect(channel, receive, send, checkin);
    if (wanted) {
        record_event(kEventConnectReturn, kService, started, receive, 0, 0, 0, 1, 0);
    }
}

extern "C" bool h859_dispatch_mach_mig_demux(
    void *context, const struct mig_subsystem *const subsystems[],
    size_t count, void *message)
{
    mach_msg_header_t *header = message
        ? dispatch_mach_msg_get_msg(message, nullptr) : nullptr;
    const bool wanted = header && header->msgh_id == kTargetMessageId;
    const uint32_t message_id = wanted ? header->msgh_id : 0;
    const uint32_t message_bits = wanted ? header->msgh_bits : 0;
    const uint32_t message_size = wanted ? header->msgh_size : 0;
    const uint64_t started = wanted ? now_ns() : 0;
    const uint32_t registered_port =
        __atomic_load_n(&gRegisteredServicePort, __ATOMIC_ACQUIRE);
    const uint32_t local_port = wanted ? header->msgh_local_port : 0;
    const uint32_t port_match = wanted && registered_port != MACH_PORT_NULL &&
        local_port == registered_port;
    if (wanted) {
        record_event(kEventDemuxEnter, kService, started, local_port,
                     message_id, message_bits, message_size, port_match, 0);
    }
    const bool result = dispatch_mach_mig_demux(context, subsystems, count, message);
    if (wanted) {
        record_event(kEventDemuxReturn, kService, started, local_port,
                     message_id, message_bits, message_size, port_match,
                     result ? 1 : 0);
    }
    return result;
}

extern "C" void h877_bkhid_note_user_event(void *display)
{
    const uint32_t previous =
        __atomic_fetch_or(&gH877Mask, kH877NoteCalled, __ATOMIC_RELEASE);
    if (!(previous & kH877NoteCalled)) {
        record_event(kEventUserEvent, "bkhid-user-event", 0,
                     (uint64_t)(uintptr_t)display, 0, 0, 0, 0, 0);
    }
    void (*original)(void *) =
        __atomic_load_n(&gH877NoteOriginal, __ATOMIC_ACQUIRE);
    if (original) original(display);
}

struct DyldInterpose {
    const void *replacement;
    const void *replacee;
};

__attribute__((used, section("__DATA,__interpose")))
static const DyldInterpose gH859Interpose[] = {
    {(const void *)h859_gs_register, (const void *)GSRegisterPurpleNamedPort},
    {(const void *)h859_dispatch_mach_connect, (const void *)dispatch_mach_connect},
    {(const void *)h859_dispatch_mach_mig_demux, (const void *)dispatch_mach_mig_demux},
    {(const void *)h877_bkhid_note_user_event,
     (const void *)__BKHIDNoteUserEventOccurredOnDisplay},
};

__attribute__((constructor(101), used)) static void h859_backboardd_observer_load(void)
{
    const char *name = getprogname();
    if (!name || strcmp(name, "backboardd") != 0) return;

    __atomic_fetch_or(&gH877Mask, kH877Loaded, __ATOMIC_RELEASE);
    void *original = dlsym(RTLD_NEXT, "__BKHIDNoteUserEventOccurredOnDisplay");
    __atomic_store_n(&gH877NoteOriginal,
                     reinterpret_cast<void (*)(void *)>(original),
                     __ATOMIC_RELEASE);
    if (original) {
        __atomic_fetch_or(&gH877Mask, kH877NoteHookResolved, __ATOMIC_RELEASE);
    }

    int wake[2] = {-1, -1};
    if (pipe(wake) == 0) {
        const int flags = fcntl(wake[1], F_GETFL, 0);
        if (flags >= 0 && fcntl(wake[1], F_SETFL, flags | O_NONBLOCK) == 0) {
            __atomic_store_n(&gWakeRead, wake[0], __ATOMIC_RELEASE);
            __atomic_store_n(&gWakeWrite, wake[1], __ATOMIC_RELEASE);
        } else {
            close(wake[0]);
            close(wake[1]);
            wake[0] = wake[1] = -1;
            report_setup_failure("pipe_nonblocking");
        }
    } else {
        report_setup_failure("pipe_create");
    }

    pthread_t thread;
    if (__atomic_load_n(&gWakeRead, __ATOMIC_ACQUIRE) >= 0) {
        if (pthread_create(&thread, nullptr, reporter_thread, nullptr) == 0) {
            (void)pthread_detach(thread);
        } else {
            report_setup_failure("reporter_thread");
            close(wake[0]);
            close(wake[1]);
            __atomic_store_n(&gWakeRead, -1, __ATOMIC_RELEASE);
            __atomic_store_n(&gWakeWrite, -1, __ATOMIC_RELEASE);
        }
    }
    record_event(kEventLoad, "-", 0, 0, 0, 0, 0, 0, 0);
}

