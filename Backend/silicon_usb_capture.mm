// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHost.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/USB.h>
#include <libusb.h>
#include <unistd.h>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <algorithm>

struct SiliconUSBSession {
  IOUSBHostDevice *__strong device = nil;
  IOUSBHostInterface *__strong interface = nil;
  IOUSBHostPipe *__strong input = nil;
  IOUSBHostPipe *__strong output = nil;
  uint8_t inputAddress = 0, outputAddress = 0, interfaceNumber = 0;
  char error[512] = {};
};

static int silicon_host_error(SiliconUSBSession *s, NSError *e) {
  snprintf(s->error, sizeof(s->error), "%s (%ld)", e.localizedDescription.UTF8String ?: "unknown USB-host error", (long)e.code);
  switch ((IOReturn)e.code) {
    case kIOReturnUnderrun: return LIBUSB_SUCCESS;
    case kIOUSBPipeStalled:
    case kUSBHostReturnPipeStalled: return LIBUSB_ERROR_PIPE;
    case kIOReturnNotPermitted:
    case kIOReturnNotPrivileged:
    case kIOReturnExclusiveAccess: return LIBUSB_ERROR_ACCESS;
    case kIOReturnNoDevice:
    case kIOReturnNotOpen: return LIBUSB_ERROR_NO_DEVICE;
    case kIOReturnTimeout: return LIBUSB_ERROR_TIMEOUT;
    default: return LIBUSB_ERROR_IO;
  }
}

extern "C" const char *silicon_usb_last_error(void *capture) {
  return capture ? static_cast<SiliconUSBSession *>(capture)->error : "";
}

extern "C" void silicon_usb_release_capture(void *capture) {
  if (!capture) return;
  @autoreleasepool {
    auto *s = static_cast<SiliconUSBSession *>(capture);
    s->input = nil; s->output = nil;
    [s->interface destroy]; s->interface = nil;
    // DeviceCapture destroy resets the device and registers normal drivers.
    [s->device destroy]; s->device = nil;
    delete s;
  }
}

// Native capture and I/O avoid the legacy call's mass-storage exception.
extern "C" void *silicon_usb_capture(uint32_t location, int vendor, int product,
    int configuration, int interfaceNumber, int alternate, uint8_t input, uint8_t output,
    char *message, size_t capacity) {
  @autoreleasepool {
    if (geteuid() != 0) {
      snprintf(message, capacity, "USB capture requires administrator authorization"); return nullptr;
    }
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    if (!matching) { snprintf(message, capacity, "Cannot construct USB matching dictionary"); return nullptr; }
    NSDictionary *properties = @{ @"locationID": @(location), @"idVendor": @(vendor), @"idProduct": @(product) };
    CFDictionarySetValue(matching, CFSTR("IOPropertyMatch"), (__bridge CFDictionaryRef)properties);
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (!service) { snprintf(message, capacity, "The selected enclosure disconnected before capture"); return nullptr; }
    auto *s = new SiliconUSBSession;
    s->inputAddress = input; s->outputAddress = output; s->interfaceNumber = (uint8_t)interfaceNumber;
    NSError *error = nil;
    s->device = [[IOUSBHostDevice alloc] initWithIOService:service options:IOUSBHostObjectInitOptionsDeviceCapture queue:nil error:&error interestHandler:nil];
    IOObjectRelease(service);
    auto fail = [&](const char *stage) -> void * {
      snprintf(message, capacity, "%s: %s (%ld)", stage, error.localizedDescription.UTF8String ?: "USB interface unavailable", (long)error.code);
      silicon_usb_release_capture(s); return nullptr;
    };
    if (!s->device) return fail("Apple USB-host capture");
    if (![s->device configureWithValue:configuration matchInterfaces:NO error:&error]) return fail("Configure captured USB device");
    io_registry_entry_t selected = 0;
    // Configure publishes children asynchronously. Poll only discovery, not I/O.
    for (int attempt = 0; attempt < 40 && !selected; ++attempt) {
      io_iterator_t iterator = 0;
      if (IORegistryEntryCreateIterator(s->device.ioService, kIOServicePlane, kIORegistryIterateRecursively, &iterator) == KERN_SUCCESS) {
        io_registry_entry_t child;
        while ((child = IOIteratorNext(iterator))) {
          if (IOObjectConformsTo(child, "IOUSBHostInterface")) {
            CFTypeRef number = IORegistryEntryCreateCFProperty(child, CFSTR("bInterfaceNumber"), 0, 0);
            int value = -1;
            if (number && CFGetTypeID(number) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)number, kCFNumberIntType, &value);
            if (number) CFRelease(number);
            if (value == interfaceNumber) { selected = child; break; }
          }
          IOObjectRelease(child);
        }
        IOObjectRelease(iterator);
      }
      if (!selected) usleep(50000);
    }
    if (!selected) return fail("Discover captured USB interface");
    s->interface = [[IOUSBHostInterface alloc] initWithIOService:selected options:IOUSBHostObjectInitOptionsNone queue:nil error:&error interestHandler:nil];
    IOObjectRelease(selected);
    if (!s->interface) return fail("Open captured USB interface");
    if (s->interface.interfaceDescriptor->bAlternateSetting != alternate && ![s->interface selectAlternateSetting:alternate error:&error]) return fail("Select Bulk-Only alternate setting");
    const IOUSBInterfaceDescriptor *d = s->interface.interfaceDescriptor;
    if (d->bInterfaceClass != 8 || d->bInterfaceSubClass != 6 || d->bInterfaceProtocol != 0x50 || s->interface.configurationDescriptor->bNumInterfaces != 1) return fail("Validate captured Bulk-Only interface");
    s->input = [s->interface copyPipeWithAddress:input error:&error];
    if (!s->input) return fail("Open USB input pipe");
    s->output = [s->interface copyPipeWithAddress:output error:&error];
    if (!s->output) return fail("Open USB output pipe");
    if ((s->input.descriptors->descriptor.bmAttributes & 3) != 2 || (s->output.descriptors->descriptor.bmAttributes & 3) != 2) return fail("Validate USB bulk endpoints");
    return s;
  }
}

extern "C" int silicon_usb_bulk(void *capture, uint8_t endpoint, uint8_t *bytes, int length, int *actual, unsigned timeout) {
  if (!capture || length < 0 || length > 1024*1024 || !actual) return LIBUSB_ERROR_INVALID_PARAM;
  @autoreleasepool {
    auto *s = static_cast<SiliconUSBSession *>(capture);
    *actual = 0; s->error[0] = 0;
    IOUSBHostPipe *pipe = endpoint == s->inputAddress ? s->input : endpoint == s->outputAddress ? s->output : nil;
    if (!pipe) return LIBUSB_ERROR_NOT_FOUND;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)length];
    if (!(endpoint & 0x80) && length) memcpy(data.mutableBytes, bytes, length);
    NSUInteger transferred = 0; NSError *error = nil;
    BOOL ok = [pipe sendIORequestWithData:data bytesTransferred:&transferred completionTimeout:std::max(1u, timeout)/1000.0 error:&error];
    if (transferred > (NSUInteger)length) return LIBUSB_ERROR_OVERFLOW;
    *actual = (int)transferred;
    if ((endpoint & 0x80) && transferred) memcpy(bytes, data.bytes, transferred);
    return ok ? LIBUSB_SUCCESS : silicon_host_error(s, error);
  }
}

extern "C" int silicon_usb_clear_halt(void *capture, uint8_t endpoint) {
  if (!capture) return LIBUSB_ERROR_NO_DEVICE;
  @autoreleasepool {
    auto *s = static_cast<SiliconUSBSession *>(capture);
    IOUSBHostPipe *pipe = endpoint == s->inputAddress ? s->input : endpoint == s->outputAddress ? s->output : nil;
    if (!pipe) return LIBUSB_ERROR_NOT_FOUND;
    NSError *error = nil;
    return [pipe clearStallWithError:&error] ? LIBUSB_SUCCESS : silicon_host_error(s, error);
  }
}

extern "C" int silicon_usb_max_lun(void *capture, uint8_t *lun) {
  if (!capture || !lun) return LIBUSB_ERROR_INVALID_PARAM;
  @autoreleasepool {
    auto *s = static_cast<SiliconUSBSession *>(capture);
    IOUSBDeviceRequest request = {};
    request.bmRequestType = 0xa1; request.bRequest = 0xfe;
    request.wIndex = CFSwapInt16HostToLittle(s->interfaceNumber);
    request.wLength = CFSwapInt16HostToLittle(1);
    NSMutableData *data = [NSMutableData dataWithLength:1];
    NSUInteger transferred = 0; NSError *error = nil;
    if (![s->interface sendDeviceRequest:request data:data bytesTransferred:&transferred completionTimeout:2.0 error:&error]) return silicon_host_error(s, error);
    if (transferred != 1) return LIBUSB_ERROR_IO;
    *lun = ((const uint8_t *)data.bytes)[0]; return 1;
  }
}
