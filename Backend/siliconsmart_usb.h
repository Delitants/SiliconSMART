// SPDX-License-Identifier: GPL-2.0-or-later
// SiliconSMART USB Bulk-Only Transport for the Darwin smartmontools backend.
// Included after dev_interface.h in os_darwin.cpp.
#include <libusb.h>
#include <sys/mount.h>
#include <unistd.h>
#include <algorithm>
#include <cstring>
#include <cstdint>

extern "C" void *silicon_usb_capture(uint32_t, int, int, int, int, int, uint8_t, uint8_t, char *, size_t);
extern "C" void silicon_usb_release_capture(void *);
extern "C" int silicon_usb_bulk(void *, uint8_t, uint8_t *, int, int *, unsigned);
extern "C" int silicon_usb_clear_halt(void *, uint8_t);
extern "C" int silicon_usb_max_lun(void *, uint8_t *);
extern "C" const char *silicon_usb_last_error(void *);

struct silicon_usb_identity {
  uint32_t location = 0;
  int vendor = 0, product = 0, version = 0;
};

static int silicon_number(io_registry_entry_t entry, CFStringRef key) {
  CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
  int result = 0;
  if (value) {
    if (CFGetTypeID(value) == CFNumberGetTypeID())
      CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &result);
    CFRelease(value);
  }
  return result;
}

static bool silicon_usb_identity_for(const char *name, silicon_usb_identity &out) {
  // Accept whole BSD disks only. Never accept a raw registry path supplied by a caller.
  const char *bsd = !strncmp(name, "/dev/", 5) ? name + 5 : name;
  if (strncmp(bsd, "disk", 4) || !bsd[4]) return false;
  for (const char *p = bsd + 4; *p; ++p) if (*p < '0' || *p > '9') return false;
  io_registry_entry_t current = IOServiceGetMatchingService(kIOMainPortDefault,
    IOBSDNameMatching(kIOMainPortDefault, 0, bsd));
  if (!current) return false;
  CFTypeRef whole = IORegistryEntryCreateCFProperty(current, CFSTR("Whole"), 0, 0);
  bool valid = whole && CFEqual(whole, kCFBooleanTrue);
  if (whole) CFRelease(whole);
  if (!valid) { IOObjectRelease(current); return false; }
  for (int i = 0; current && i < 40; ++i) {
    if (IOObjectConformsTo(current, "IOUSBHostDevice") || IOObjectConformsTo(current, "IOUSBDevice")) {
      out.location = (uint32_t)silicon_number(current, CFSTR("locationID"));
      out.vendor = silicon_number(current, CFSTR("idVendor"));
      out.product = silicon_number(current, CFSTR("idProduct"));
      out.version = silicon_number(current, CFSTR("bcdDevice"));
      IOObjectRelease(current);
      return out.location != 0;
    }
    io_registry_entry_t next = 0;
    IORegistryEntryGetParentEntry(current, kIOServicePlane, &next);
    IOObjectRelease(current); current = next;
  }
  if (current) IOObjectRelease(current);
  return false;
}

class silicon_usb_device : public scsi_device {
  libusb_context *ctx = nullptr;
  void *capture = nullptr;
  int iface = -1, alternate = 0;
  unsigned char input = 0, output = 0;
  bool claimed = false;
  uint32_t tag = 0;
  static uint32_t read32(const unsigned char *p) {
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
  }
  static void write32(unsigned char *p, uint32_t n) {
    for (int i = 0; i < 4; ++i) p[i] = (n >> (8*i)) & 255;
  }
  bool failure(int code, const char *stage) {
    return set_err(EIO, "USB %s: %s %s. Device access stopped; check that macOS remounts the disk.",
                   stage, libusb_error_name(code), silicon_usb_last_error(capture));
  }
  bool transaction(const uint8_t *cdb, size_t length, int direction, uint8_t *data,
                   size_t size, unsigned timeout, int &status, int &residue) {
    if (!capture || !claimed || length < 1 || length > 16 || size > 1024*1024)
      return set_err(EINVAL, "Unsupported USB command size");
    unsigned char cbw[31] = {};
    write32(cbw, 0x43425355); write32(cbw+4, ++tag); write32(cbw+8, (uint32_t)size);
    cbw[12] = direction == DXFER_FROM_DEVICE ? 0x80 : 0;
    cbw[14] = (unsigned char)length; memcpy(cbw+15, cdb, length);
    int actual = 0;
    int r = silicon_usb_bulk(capture, output, cbw, 31, &actual, timeout);
    if (r || actual != 31) return failure(r ? r : LIBUSB_ERROR_IO, "command transfer");
    int transferred = 0;
    if (size) {
      unsigned char ep = direction == DXFER_FROM_DEVICE ? input : output;
      r = silicon_usb_bulk(capture, ep, data, (int)size, &transferred, timeout);
      if (r == LIBUSB_ERROR_PIPE) {
        r = silicon_usb_clear_halt(capture, ep);
        if (r) return failure(r, "clear data stall");
      } else if (r) return failure(r, "data transfer");
    }
    unsigned char csw[13] = {};
    r = silicon_usb_bulk(capture, input, csw, 13, &actual, timeout);
    if (r == LIBUSB_ERROR_PIPE) {
      r = silicon_usb_clear_halt(capture, input);
      if (r) return failure(r, "clear status stall");
      r = silicon_usb_bulk(capture, input, csw, 13, &actual, timeout);
    }
    if (r) return failure(r, "status transfer");
    if (actual != 13 || read32(csw) != 0x53425355 || read32(csw+4) != tag || csw[12] > 1
        || read32(csw+8) > size)
      return set_err(EIO, "Invalid USB command status; stopped without retrying");
    status = csw[12];
    residue = std::max((int)read32(csw+8), (int)size - transferred);
    return true;
  }
public:
  silicon_usb_device(smart_interface *intf, const char *name, const char *type)
    : smart_device(intf, name, "scsi", type) {}
  ~silicon_usb_device() override { close(); }
  bool is_open() const override { return claimed; }
  bool open() override {
    if (geteuid() != 0) return set_err(EACCES, "USB access requires administrator authorization");
    silicon_usb_identity identity;
    if (!silicon_usb_identity_for(get_dev_name(), identity))
      return set_err(ENODEV, "Not a whole USB disk");
    // The installed helper additionally checks APFS backing stores and every sibling disk.
    struct statfs *mounts = nullptr;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    std::string prefix = get_dev_name();
    if (prefix.compare(0, 5, "/dev/")) prefix = "/dev/" + prefix;
    for (int i = 0; i < count; ++i) {
      std::string m = mounts[i].f_mntfromname;
      if (m == prefix || (m.compare(0, prefix.size(), prefix) == 0 && m[prefix.size()] == 's'))
        return set_err(EBUSY, "Unmount every volume on this disk first");
    }
    int r = libusb_init(&ctx);
    if (r) { close(); return failure(r, "initialization"); }
    libusb_set_option(ctx, LIBUSB_OPTION_LOG_LEVEL, LIBUSB_LOG_LEVEL_INFO);
    libusb_device **devices = nullptr;
    ssize_t n = libusb_get_device_list(ctx, &devices);
    if (n < 0) { close(); return failure((int)n, "enumeration"); }
    libusb_device *match = nullptr;
    for (ssize_t i = 0; i < n; ++i) {
      uint8_t ports[7] = {};
      int depth = libusb_get_port_numbers(devices[i], ports, 7);
      if (depth < 0 || depth > 6) continue;
      uint32_t location = uint32_t(libusb_get_bus_number(devices[i])) << 24;
      for (int j = 0; j < depth; ++j) location |= uint32_t(ports[j]) << (20 - 4*j);
      libusb_device_descriptor d;
      if (location == identity.location && !libusb_get_device_descriptor(devices[i], &d)
          && d.idVendor == identity.vendor && d.idProduct == identity.product) {
        match = devices[i]; break;
      }
    }
    libusb_config_descriptor *config = nullptr;
    if (match) r = libusb_get_active_config_descriptor(match, &config);
    else r = LIBUSB_ERROR_NO_DEVICE;
    if (!r && config->bNumInterfaces != 1) r = LIBUSB_ERROR_NOT_SUPPORTED;
    if (!r) {
      for (int a = 0; a < config->interface[0].num_altsetting; ++a) {
        const auto &alt = config->interface[0].altsetting[a];
        if (alt.bInterfaceClass != 8 || alt.bInterfaceSubClass != 6 || alt.bInterfaceProtocol != 0x50) continue;
        for (int e = 0; e < alt.bNumEndpoints; ++e) {
          const auto &ep = alt.endpoint[e];
          if ((ep.bmAttributes & 3) == 2) {
            if (ep.bEndpointAddress & 0x80) input = ep.bEndpointAddress;
            else output = ep.bEndpointAddress;
          }
        }
        if (input && output) { iface = alt.bInterfaceNumber; alternate = alt.bAlternateSetting; break; }
      }
      if (iface < 0) r = LIBUSB_ERROR_NOT_SUPPORTED;
    }
    int configuration = config ? config->bConfigurationValue : 0;
    if (config) libusb_free_config_descriptor(config);
    libusb_free_device_list(devices, 1);
    // Close legacy clients before native capture takes ownership.
    libusb_exit(ctx); ctx = nullptr;
    if (r) { close(); return failure(r, "matching a single-interface Bulk-Only bridge"); }
    char captureError[512] = {};
    capture = silicon_usb_capture(identity.location, identity.vendor, identity.product,
        configuration, iface, alternate, input, output, captureError, sizeof(captureError));
    if (!capture) return set_err(EACCES, "%s", captureError);
    claimed = true;
    unsigned char maxlun = 0;
    r = silicon_usb_max_lun(capture, &maxlun);
    if ((r != 1 && r != LIBUSB_ERROR_PIPE) || maxlun != 0) {
      close(); return set_err(ENOTSUP, "Multi-LUN or unrecognized USB enclosure is not supported");
    }
    return true;
  }
  bool close() override {
    claimed = false;
    if (ctx) { libusb_exit(ctx); ctx = nullptr; }
    if (capture) { silicon_usb_release_capture(capture); capture = nullptr; }
    return true;
  }
  bool scsi_pass_through(scsi_cmnd_io *io) override {
    io->resp_sense_len = 0; io->scsi_status = 0; io->resid = 0;
    int status = 0;
    unsigned ms = std::min(30000u, io->timeout ? io->timeout * 1000u : 10000u);
    if (!transaction(io->cmnd, io->cmnd_len, io->dxfer_dir, io->dxferp, io->dxfer_len,
                     ms, status, io->resid)) return false;
    if (status == 1) {
      io->scsi_status = 2;
      if (io->sensep && io->max_sense_len) {
        uint8_t sense[252] = {};
        uint8_t cdb[6] = {3, 0, 0, 0, (uint8_t)sizeof(sense), 0};
        int senseStatus = 0, residue = 0;
        if (!transaction(cdb, 6, DXFER_FROM_DEVICE, sense, sizeof(sense), ms, senseStatus, residue)) return false;
        if (senseStatus) return set_err(EIO, "USB REQUEST SENSE failed");
        io->resp_sense_len = std::min(io->max_sense_len, sizeof(sense) - residue);
        memcpy(io->sensep, sense, io->resp_sense_len);
      }
    }
    return true;
  }
};
