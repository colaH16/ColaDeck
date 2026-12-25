// DeckHID.h - call every function from one dedicated worker thread, and pump
// CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.04, true) between calls.
#ifndef DECK_HID_H
#define DECK_HID_H
#include <stdbool.h>
#include <stdint.h>

typedef struct CDHID CDHID;

// status: 0 ok, 1 no device, 2 multiple, 3 access/open denied, 4 other.
CDHID *cd_open(int *status);
// ticks receives the original IOHID Mach absolute timestamp on success.
// Report length (including ID byte), 0 if empty, -1 on removal/error/overflow
// or if capacity is too small. Removal/error/overflow is permanent: reopen.
int cd_read(CDHID *d, uint8_t *bytes, int capacity, uint64_t *ticks);
// Allowed: feature 32 bytes [3,6,key,0...] or [3,2,0...] or [3,5,0...] or
// backlight brightness [3,8,percent,0...] with percent 1...100 (0 is rejected),
// all remaining bytes zero; brightness is also rejected once d has failed;
// output 1024 bytes [2,7,key,last,lenLo,lenHi,pageLo,pageHi,data...].
bool cd_write(CDHID *d, bool feature, const uint8_t *bytes, int length);
// Frees d, even if the device close reports an error (returns false).
// Exception: on the wrong thread it returns false and leaves d untouched.
bool cd_close(CDHID *d);
#endif
