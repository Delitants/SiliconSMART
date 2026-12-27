#include "../Backend/siliconsmart_plextor.h"
#include <cassert>
#include <initializer_list>
#include <cstdio>
#include <cstring>
using namespace silicon_plextor;
int main() {
  for (unsigned value : {0u, 255u, 1u, 35u}) {
    int calls = 0;
    auto transfer = [&](bool out, unsigned feature, unsigned char *data) {
      ++calls;
      if (calls == 1) {
        assert(out && feature == 0xfc && data[0] == 0x0d && data[1] == 0x50);
        for (int i=2;i<512;++i) assert(data[i] == 0);
      } else {
        assert(calls == 2 && !out && feature == 0xfd);
        memcpy(data, "VnGo", 4); data[16] = value;
      }
      return true;
    };
    auto r = read_status("PLEXTOR PX-256M6Pro", "1.05", transfer);
    assert(calls == 2 && r.valid);
    assert(r.value == value);
    assert(r.state == (value == 0 ? normal : value == 255 ? high : unknown));
  }
  for (const char *model : {"OTHER", "PLEXTOR PX-256M6S", "PLEXTOR PX-256M6Pro fake"}) {
    auto r = read_status(model, "1.05", [](bool,unsigned,unsigned char*) { assert(false); return false; });
    assert(!r.supported && !r.valid);
  }
  auto old = read_status("PLEXTOR PX-256M6Pro", "1.00", [](bool,unsigned,unsigned char*) { assert(false); return false; });
  assert(!old.supported);
  int calls=0;
  auto failed = read_status("PLEXTOR PX-256M6Pro", "1.05", [&](bool,unsigned,unsigned char*) { ++calls; return false; });
  assert(calls == 1 && !failed.valid);
  auto bad = read_status("PLEXTOR PX-256M6Pro", "1.05", [](bool,unsigned,unsigned char*) { return true; });
  assert(!bad.valid); // An empty or wrong command header must not appear normal.
  auto upper = read_status("PLEXTOR PX-256M6Pro", "1.05", [](bool out,unsigned,unsigned char*d) { if(!out){memcpy(d,"VnGo",4);d[17]=1;} return true; });
  assert(upper.valid && upper.state == unknown && upper.value == 256);
  puts("Plextor fixed thermal query and response validation passed");
}
