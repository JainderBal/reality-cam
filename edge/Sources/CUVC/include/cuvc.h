// Minimal USB access for UVC camera controls on macOS (IOKit).
//
// Sends class-specific control requests on the device's default control pipe
// while the camera keeps streaming video to other apps; no exclusive open
// or root is needed for this.
#ifndef CUVC_H
#define CUVC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cuvc_device cuvc_device;

/// Called once per USB device by cuvc_list_devices.
typedef void (*cuvc_device_cb)(uint16_t vendor_id, uint16_t product_id, const char *name,
                               void *context);

/// Enumerate USB devices. Returns 0 on success or an IOKit error code.
int32_t cuvc_list_devices(cuvc_device_cb callback, void *context);

/// Open the first device with this vendor/product ID. Returns NULL and sets
/// *error (if non-NULL) when it is not found or cannot be accessed.
cuvc_device *cuvc_open(uint16_t vendor_id, uint16_t product_id, int32_t *error);

void cuvc_close(cuvc_device *device);

/// Send a raw control request on the default pipe. For device-to-host
/// requests (bm_request_type bit 7 set) `data` receives up to `length`
/// bytes and *transferred holds the count. Returns 0 or an IOKit error code.
int32_t cuvc_request(cuvc_device *device, uint8_t bm_request_type, uint8_t request,
                     uint16_t value, uint16_t index, void *data, uint16_t length,
                     uint32_t *transferred);

/// Make macOS drop and re-detect the device, as if it were unplugged and
/// plugged back in, without touching the cable. Used to recover a camera
/// whose video stream has stalled. The handle is unusable afterwards.
/// Returns 0 or an IOKit error code.
int32_t cuvc_reenumerate(cuvc_device *device);

/// Human-readable message for an IOKit error code.
const char *cuvc_error_string(int32_t error);

/// Error returned when no device matched.
#define CUVC_ERROR_NOT_FOUND ((int32_t)-1)

#ifdef __cplusplus
}
#endif

#endif
