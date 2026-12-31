// DeckHID.h - call every function from one dedicated worker thread, and pump
// CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.04, true) between calls.
#ifndef DECK_HID_H
#define DECK_HID_H
#include <stdbool.h>
#include <stdint.h>

typedef struct CDHID CDHID;

// Opening takes two steps, so the caller can check the serial in between. Both use
// the same device object: one plugged in later can never take its place.
// status: 0 ok, 1 no device, 2 multiple, 3 access/open denied, 4 other.

// Finds the only connected device without opening it. Release it with cd_close.
CDHID *cd_find(int *status);
// Lists the USB devices of all connected decks without opening anything, by registry
// ID. An ID is valid only until the device is unplugged. Returns the number of IDs
// (0 without a device) or -1 with a status if the list would be incomplete or unclear.
// Safe on any thread.
int cd_parents(uint64_t *ids, int capacity, int *status);
// Like cd_find, but only for the deck on this USB device; others are ignored.
// cd_start then checks the USB device again after opening.
CDHID *cd_find_parent(uint64_t parentID, int *status);
// Length of the serial copied to bytes, or 0 if it is missing, not plain ASCII or
// longer than capacity. Not terminated. Never print, log or store it.
int cd_serial(CDHID *d, uint8_t *bytes, int capacity);
// Opens the device found before and returns a status. On failure, call cd_close.
int cd_start(CDHID *d);
// ticks receives the original IOHID Mach absolute timestamp on success.
// Report length (including ID byte), 0 if empty, -1 on removal/error/overflow
// or if capacity is too small. Removal/error/overflow is permanent: reopen.
int cd_read(CDHID *d, uint8_t *bytes, int capacity, uint64_t *ticks);
// Allowed: feature 32 bytes [3,6,key,0...] or [3,2,0...] or [3,5,0...] or
// backlight brightness [3,8,percent,0...] with percent 1...100 (0 is rejected),
// all remaining bytes zero; brightness is also rejected once d has failed;
// output 1024 bytes [2,7,key,last,lenLo,lenHi,pageLo,pageHi,data...].
bool cd_write(CDHID *d, bool feature, const uint8_t *bytes, int length);
// Whether the OS has removed this very device. After a failed read or write this
// pumps the run loop for up to 0.5 s, because the removal may arrive later than
// the error. An error or overflow alone is never reported as a removal.
bool cd_removed(CDHID *d);
// Frees d, even if the device close reports an error (returns false). An error
// is ignored only if the removal is confirmed, which can take up to 0.5 s.
// Exception: on the wrong thread it returns false and leaves d untouched.
bool cd_close(CDHID *d);
#endif
