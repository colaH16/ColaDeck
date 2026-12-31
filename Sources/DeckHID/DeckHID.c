// DeckHID.c - link with IOKit and CoreFoundation.
#include "DeckHID.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDLib.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { kVendor = 0x0fd9, kProduct = 0x0080, kKeys = 15,
       kMaxReport = 1024, kSlots = 32, kFeatureLen = 32, kOutputLen = 1024,
       kBrightness = 8 };

struct CDHID {
    IOHIDManagerRef manager; // kept alive: it owns internal device callbacks
    IOHIDDeviceRef device;
    CFRunLoopRef loop;
    uint8_t *input;
    CFIndex inputSize;
    uint64_t entryID; // of the registry service; never reused until a reboot
    uint64_t parentID; // of the selected USB device; 0 if none was selected
    bool opened, scheduled, failed, removed;
    bool suspect; // an error that a pending removal could explain
    int head, count;
    int lengths[kSlots];
    uint64_t timestamps[kSlots];
    uint8_t fifo[kSlots][kMaxReport];
};

static void onInput(void *ctx, IOReturn result, void *sender, IOHIDReportType type,
                    uint32_t reportID, uint8_t *report, CFIndex length, uint64_t ticks) {
    (void)sender;
    CDHID *d = ctx;
    if (d->failed) return;
    if (result != kIOReturnSuccess) { d->failed = true; return; }
    if (type != kIOHIDReportTypeInput || reportID != 1) return;
    if (!report || length < 1 || length > d->inputSize || report[0] != 1 ||
        d->count == kSlots) { d->failed = true; return; }
    int slot = (d->head + d->count) % kSlots;
    memcpy(d->fifo[slot], report, (size_t)length);
    d->timestamps[slot] = ticks;
    d->lengths[slot] = (int)length;
    d->count++;
}

static void onRemoval(void *ctx, IOReturn result, void *sender) {
    (void)result; (void)sender;
    CDHID *d = ctx;
    d->removed = d->failed = true;
}

static bool setMatching(IOHIDManagerRef manager) {
    int vendor = kVendor, product = kProduct;
    CFNumberRef v = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vendor);
    CFNumberRef p = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &product);
    CFMutableDictionaryRef m = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    bool ok = v && p && m;
    if (ok) {
        CFDictionarySetValue(m, CFSTR(kIOHIDVendorIDKey), v);
        CFDictionarySetValue(m, CFSTR(kIOHIDProductIDKey), p);
        CFDictionarySetValue(m, CFSTR(kIOHIDTransportKey), CFSTR("USB"));
        IOHIDManagerSetDeviceMatching(manager, m);
    }
    if (m) CFRelease(m);
    if (p) CFRelease(p);
    if (v) CFRelease(v);
    return ok;
}

static bool hasNumber(io_registry_entry_t entry, CFStringRef key, int expected) {
    CFTypeRef prop = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    int value = 0;
    bool ok = prop && CFGetTypeID(prop) == CFNumberGetTypeID() &&
              CFNumberGetValue((CFNumberRef)prop, kCFNumberIntType, &value) && value == expected;
    if (prop) CFRelease(prop);
    return ok;
}

// Registry ID of the USB device that provides this HID device, or 0 if there is none
// or if it is not an MK.2 itself.
static uint64_t usbParent(IOHIDDeviceRef device) {
    io_registry_entry_t current = IOHIDDeviceGetService(device);
    if (!current || IOObjectRetain(current) != KERN_SUCCESS) return 0;
    while (!IOObjectConformsTo(current, "IOUSBHostDevice")) {
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t r = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent);
        IOObjectRelease(current);
        if (r != KERN_SUCCESS || !parent) return 0;
        current = parent;
    }
    uint64_t id = 0;
    if (!hasNumber(current, CFSTR("idVendor"), kVendor) ||
        !hasNumber(current, CFSTR("idProduct"), kProduct) ||
        IORegistryEntryGetRegistryEntryID(current, &id) != KERN_SUCCESS) id = 0;
    IOObjectRelease(current);
    return id;
}

// All matching devices. The caller frees *values and releases *set, which owns the devices.
static bool copyDevices(IOHIDManagerRef manager, CFSetRef *set, const void ***values, CFIndex *n) {
    *values = NULL;
    *set = IOHIDManagerCopyDevices(manager);
    *n = *set ? CFSetGetCount(*set) : 0;
    if (*n == 0) return true;
    if (!(*values = calloc((size_t)*n, sizeof **values))) return false;
    CFSetGetValues(*set, *values);
    return true;
}

// Without a parentID the device must be the only one.
static int findDevice(CDHID *d, uint64_t parentID) {
    d->loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    d->parentID = parentID;
    d->manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!d->manager || !setMatching(d->manager)) return 4;
    CFSetRef set;
    const void **values;
    CFIndex total, n = 0;
    bool ok = copyDevices(d->manager, &set, &values, &total);
    const void *match = NULL;
    for (CFIndex i = 0; ok && i < total; i++) {
        if (parentID && usbParent((IOHIDDeviceRef)values[i]) != parentID) continue;
        match = values[i];
        n++;
    }
    if (n == 1) d->device = (IOHIDDeviceRef)CFRetain(match);
    free(values);
    if (set) CFRelease(set);
    if (!ok) return 4;
    if (n != 1) return n == 0 ? 1 : 2;

    // Without an ID, only the removal callback can confirm a removal.
    io_service_t service = IOHIDDeviceGetService(d->device);
    if (!service || IORegistryEntryGetRegistryEntryID(service, &d->entryID) != KERN_SUCCESS)
        d->entryID = 0;
    return 0;
}

static CDHID *find(uint64_t parentID, int *status) {
    CDHID *d = calloc(1, sizeof *d);
    int s = d ? findDevice(d, parentID) : 4;
    if (s != 0 && d) { cd_close(d); d = NULL; }
    if (status) *status = s;
    return d;
}

CDHID *cd_find(int *status) { return find(0, status); }

CDHID *cd_find_parent(uint64_t parentID, int *status) {
    if (parentID) return find(parentID, status);
    if (status) *status = 4; // never fall back to the only device
    return NULL;
}

static int listParents(IOHIDManagerRef manager, uint64_t *ids, int capacity, int *count) {
    CFSetRef set;
    const void **values;
    CFIndex n;
    int s = copyDevices(manager, &set, &values, &n) && n <= capacity ? 0 : 4;
    for (CFIndex i = 0; s == 0 && i < n; i++) {
        uint64_t id = usbParent((IOHIDDeviceRef)values[i]);
        if (!id) s = 4;
        for (int j = 0; s == 0 && j < *count; j++) if (ids[j] == id) s = 2;
        if (s == 0) ids[(*count)++] = id;
    }
    free(values);
    if (set) CFRelease(set);
    return s;
}

int cd_parents(uint64_t *ids, int capacity, int *status) {
    int s = 4, count = 0;
    IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (manager && ids && capacity > 0 && setMatching(manager))
        s = listParents(manager, ids, capacity, &count);
    if (manager) CFRelease(manager);
    if (status) *status = s;
    return s == 0 ? count : -1;
}

int cd_serial(CDHID *d, uint8_t *bytes, int capacity) {
    if (!d || !d->device || !bytes || capacity <= 0) return 0;
    CFTypeRef prop = IOHIDDeviceGetProperty(d->device, CFSTR(kIOHIDSerialNumberKey));
    if (!prop || CFGetTypeID(prop) != CFStringGetTypeID()) return 0;
    CFStringRef serial = (CFStringRef)prop;
    CFIndex length = CFStringGetLength(serial), used = 0;
    if (length < 1 || length > capacity) return 0;
    CFIndex converted = CFStringGetBytes(serial, CFRangeMake(0, length), kCFStringEncodingASCII,
                                         0, false, bytes, capacity, &used);
    return converted == length && used == length ? (int)used : 0;
}

int cd_start(CDHID *d) {
    if (!d || !d->device || d->opened || d->input || !CFEqual(d->loop, CFRunLoopGetCurrent())) return 4;
    CFTypeRef prop = IOHIDDeviceGetProperty(d->device, CFSTR(kIOHIDMaxInputReportSizeKey));
    int size = 0;
    if (!prop || CFGetTypeID(prop) != CFNumberGetTypeID() ||
        !CFNumberGetValue((CFNumberRef)prop, kCFNumberIntType, &size) ||
        size < 19 || size > kMaxReport) return 4;
    d->inputSize = size;
    if (!(d->input = calloc(1, (size_t)size))) return 4;

    IOReturn r = IOHIDDeviceOpen(d->device, kIOHIDOptionsTypeNone); // never seize
    if (r == kIOReturnNotPermitted || r == kIOReturnNotPrivileged ||
        r == kIOReturnExclusiveAccess) return 3;
    if (r == kIOReturnNoDevice || r == kIOReturnNotAttached) return 1;
    if (r != kIOReturnSuccess) return 4;
    d->opened = true;
    // The selected device must still be there. The caller's cd_close closes it otherwise.
    if (d->parentID && usbParent(d->device) != d->parentID) return 1;
    IOHIDDeviceRegisterInputReportWithTimeStampCallback(d->device, d->input, d->inputSize, onInput, d);
    IOHIDDeviceRegisterRemovalCallback(d->device, onRemoval, d);
    IOHIDDeviceScheduleWithRunLoop(d->device, d->loop, kCFRunLoopDefaultMode);
    d->scheduled = true;
    return 0;
}

// True only if the registry answered and no longer has the service of this device.
// A device plugged in again gets a new ID, so it cannot hide or fake a removal.
static bool serviceGone(const CDHID *d) {
    if (!d->entryID) return false;
    CFMutableDictionaryRef matching = IORegistryEntryIDMatching(d->entryID);
    if (!matching) return false;
    io_iterator_t found = IO_OBJECT_NULL;
    // Consumes `matching`.
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &found) != KERN_SUCCESS) return false;
    if (!found) return true; // success without an iterator also means no match
    io_service_t service = IOIteratorNext(found);
    bool gone = !service && IOIteratorIsValid(found);
    if (service) IOObjectRelease(service);
    IOObjectRelease(found);
    return gone;
}

// Waits only after an error, and once per error.
static bool confirmRemoval(CDHID *d) {
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 500000000ull; // 0.5 s
    while (!d->removed) {
        if (serviceGone(d)) { d->removed = d->failed = true; break; }
        if (!d->suspect || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) break;
        // Delivers a pending removal callback. Without any source it returns at once.
        if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true) == kCFRunLoopRunFinished) usleep(20000);
    }
    d->suspect = false;
    return d->removed;
}

bool cd_removed(CDHID *d) {
    if (!d || !CFEqual(d->loop, CFRunLoopGetCurrent())) return false;
    if (!d->failed && !d->suspect) return d->removed;
    return confirmRemoval(d);
}

int cd_read(CDHID *d, uint8_t *bytes, int capacity, uint64_t *ticks) {
    if (d && d->failed) d->suspect = true;
    if (!d || d->failed || !bytes || !ticks || capacity <= 0) return -1;
    if (d->count == 0) return 0;
    int length = d->lengths[d->head];
    if (length > capacity) return -1;
    *ticks = d->timestamps[d->head];
    memcpy(bytes, d->fifo[d->head], (size_t)length);
    d->head = (d->head + 1) % kSlots;
    d->count--;
    return length;
}

// Default deny: only the exact reports listed here ever reach the device.
static bool allowed(bool feature, const uint8_t *b, int length) {
    if (!b) return false;
    if (!feature)
        return length == kOutputLen && b[0] == 2 && b[1] == 7 && b[2] < kKeys &&
               b[3] <= 1 && (b[4] | (b[5] << 8)) <= kOutputLen - 8;
    if (length != kFeatureLen || b[0] != 3) return false;
    int padding;
    switch (b[1]) {
    case 2: case 5: padding = 2; break;
    case 6: if (b[2] >= kKeys) return false; padding = 3; break;
    case kBrightness: if (b[2] < 1 || b[2] > 100) return false; padding = 3; break;
    default: return false;
    }
    for (int i = padding; i < length; i++) if (b[i]) return false;
    return true;
}

bool cd_write(CDHID *d, bool feature, const uint8_t *bytes, int length) {
    if (!d || !d->opened || d->removed || !bytes || !allowed(feature, bytes, length)) return false;
    // A failed handle may still clear or restore keys, but nothing else.
    if (d->failed && (!feature || bytes[1] == kBrightness)) { d->suspect = true; return false; }
    // For numbered reports the buffer includes the leading report ID.
    bool ok = IOHIDDeviceSetReport(d->device,
        feature ? kIOHIDReportTypeFeature : kIOHIDReportTypeOutput,
        bytes[0], bytes, length) == kIOReturnSuccess;
    if (!ok) d->suspect = true;
    return ok;
}

bool cd_close(CDHID *d) {
    if (!d || !CFEqual(d->loop, CFRunLoopGetCurrent())) return false;
    bool ok = true;
    if (d->scheduled) { // same context pointer is needed to unregister
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(d->device, d->input, d->inputSize, NULL, d);
        IOHIDDeviceRegisterRemovalCallback(d->device, NULL, d);
        IOHIDDeviceUnscheduleFromRunLoop(d->device, d->loop, kCFRunLoopDefaultMode);
    }
    if (d->opened && IOHIDDeviceClose(d->device, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
        d->suspect = true;
        ok = confirmRemoval(d); // close errors are expected once unplugged, but only then
    }
    if (d->device) CFRelease(d->device);
    if (d->manager) CFRelease(d->manager);
    CFRelease(d->loop);
    free(d->input);
    free(d);
    return ok;
}
