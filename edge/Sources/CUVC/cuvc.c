#include "cuvc.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <mach/mach_error.h>
#include <stdlib.h>
#include <string.h>

struct cuvc_device {
    IOUSBDeviceInterface **interface;
    int opened;  // set if we had to fall back to USBDeviceOpen
};

static int read_u16(io_service_t service, CFStringRef key, uint16_t *out) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (ref == NULL) return 0;
    int ok = 0;
    if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
        int32_t value = 0;
        ok = CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt32Type, &value);
        *out = (uint16_t)value;
    }
    CFRelease(ref);
    return ok;
}

static void read_name(io_service_t service, char *buffer, size_t size) {
    buffer[0] = '\0';
    CFTypeRef ref = IORegistryEntryCreateCFProperty(service, CFSTR("USB Product Name"),
                                                    kCFAllocatorDefault, 0);
    if (ref != NULL) {
        if (CFGetTypeID(ref) == CFStringGetTypeID()) {
            CFStringGetCString((CFStringRef)ref, buffer, (CFIndex)size, kCFStringEncodingUTF8);
        }
        CFRelease(ref);
    }
    if (buffer[0] == '\0') {
        io_name_t name;
        if (IORegistryEntryGetName(service, name) == KERN_SUCCESS) {
            strlcpy(buffer, name, size);
        }
    }
}

static kern_return_t usb_devices(io_iterator_t *iterator) {
    return IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                        iterator);
}

int32_t cuvc_list_devices(cuvc_device_cb callback, void *context) {
    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = usb_devices(&iterator);
    if (kr != KERN_SUCCESS) return kr;

    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        uint16_t vendor = 0, product = 0;
        char name[256];
        read_u16(service, CFSTR("idVendor"), &vendor);
        read_u16(service, CFSTR("idProduct"), &product);
        read_name(service, name, sizeof name);
        callback(vendor, product, name, context);
        IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    return 0;
}

// IOUSBDeviceInterface is the long-standing user-space API for control
// transfers on the default pipe and still works for this on current macOS.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static IOUSBDeviceInterface **device_interface(io_service_t service, int32_t *error) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(
        service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    if (kr != KERN_SUCCESS || plugin == NULL) {
        if (error) *error = kr != KERN_SUCCESS ? kr : kIOReturnError;
        return NULL;
    }
    IOUSBDeviceInterface **interface = NULL;
    HRESULT result = (*plugin)->QueryInterface(
        plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&interface);
    IODestroyPlugInInterface(plugin);
    if (result != S_OK || interface == NULL) {
        if (error) *error = kIOReturnUnsupported;
        return NULL;
    }
    return interface;
}

cuvc_device *cuvc_open(uint16_t vendor_id, uint16_t product_id, int32_t *error) {
    if (error) *error = CUVC_ERROR_NOT_FOUND;
    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = usb_devices(&iterator);
    if (kr != KERN_SUCCESS) {
        if (error) *error = kr;
        return NULL;
    }

    cuvc_device *device = NULL;
    io_service_t service;
    while (device == NULL && (service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        uint16_t vendor = 0, product = 0;
        if (read_u16(service, CFSTR("idVendor"), &vendor) &&
            read_u16(service, CFSTR("idProduct"), &product) && vendor == vendor_id &&
            product == product_id) {
            IOUSBDeviceInterface **interface = device_interface(service, error);
            if (interface != NULL) {
                device = calloc(1, sizeof *device);
                device->interface = interface;
                if (error) *error = 0;
            }
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    return device;
}

void cuvc_close(cuvc_device *device) {
    if (device == NULL) return;
    if (device->opened) (*device->interface)->USBDeviceClose(device->interface);
    (*device->interface)->Release(device->interface);
    free(device);
}

int32_t cuvc_request(cuvc_device *device, uint8_t bm_request_type, uint8_t request,
                     uint16_t value, uint16_t index, void *data, uint16_t length,
                     uint32_t *transferred) {
    IOUSBDevRequest req = {
        .bmRequestType = bm_request_type,
        .bRequest = request,
        .wValue = value,
        .wIndex = index,
        .wLength = length,
        .pData = data,
        .wLenDone = 0,
    };
    IOReturn kr = (*device->interface)->DeviceRequest(device->interface, &req);
    if (kr == kIOReturnNotOpen && !device->opened) {
        // Some systems require the device to be opened first. This is not
        // exclusive of the video stream on macOS's UVC driver.
        IOReturn open = (*device->interface)->USBDeviceOpen(device->interface);
        if (open == kIOReturnSuccess) {
            device->opened = 1;
            req.wLenDone = 0;
            kr = (*device->interface)->DeviceRequest(device->interface, &req);
        }
    }
    if (transferred) *transferred = req.wLenDone;
    return kr;
}

#pragma clang diagnostic pop

const char *cuvc_error_string(int32_t error) {
    if (error == CUVC_ERROR_NOT_FOUND) return "device not found";
    return mach_error_string(error);
}
