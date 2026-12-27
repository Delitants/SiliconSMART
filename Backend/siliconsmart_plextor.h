// SPDX-License-Identifier: GPL-2.0-or-later
// Fixed PlexTool 1.1.5 thermal-status query, independently implemented from
// its request/response format. This returns a thermal flag, not Celsius.
#ifndef SILICONSMART_PLEXTOR_H
#define SILICONSMART_PLEXTOR_H
#include <cstdint>
#include <cstring>
namespace silicon_plextor {
enum thermal_state { unknown, normal, high };
struct result {
  bool supported = false;
  bool valid = false;
  uint32_t value = 0;
  thermal_state state = unknown;
  const char *error = "";
};
template<class Transfer>
result read_status(const char *model, const char *firmware, Transfer transfer) {
  result r;
  // Limit vendor commands to the exact model/firmware being qualified.
  if (strcmp(model, "PLEXTOR PX-256M6Pro") || strcmp(firmware, "1.05")) return r;
  r.supported = true;
  unsigned char request[512] = {};
  request[0] = 0x0d; request[1] = 0x50;
  // FC stages this fixed query in the vendor command buffer. It is not an
  // LBA/media write. FD reads its 512-byte response. No retry or other opcode.
  if (!transfer(true, 0xfc, request)) { r.error = "Vendor temperature request failed"; return r; }
  unsigned char response[512] = {};
  if (!transfer(false, 0xfd, response)) { r.error = "Vendor temperature response failed"; return r; }
  if (memcmp(response, "VnGo", 4)) { r.error = "Invalid vendor temperature response signature"; return r; }
  r.value = uint32_t(response[16]) | uint32_t(response[17]) << 8 |
            uint32_t(response[18]) << 16 | uint32_t(response[19]) << 24;
  r.valid = true;
  r.state = r.value == 0 ? normal : r.value == 255 ? high : unknown;
  return r;
}
}
#endif
