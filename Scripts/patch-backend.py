#!/usr/bin/env python3
"""Apply the SiliconSMART user-space USB transport to smartmontools 7.5."""
from pathlib import Path
import shutil, sys
source = Path(sys.argv[1])
root = Path(__file__).resolve().parent.parent
p = source / 'os_darwin.cpp'
s = p.read_text()
if '#include "siliconsmart_usb.h"' in s:
    raise SystemExit('Backend is already patched; use a fresh source directory')
s = s.replace('#include "dev_interface.h"', '#include "dev_interface.h"\n#include "siliconsmart_usb.h"')
s = s.replace('scsi_device * darwin_smart_interface::get_scsi_device(const char *, const char *)\n{\n  return 0; // scsi devices are not supported [yet]\n}',
'''scsi_device * darwin_smart_interface::get_scsi_device(const char *name, const char *type)
{
  return new silicon_usb_device(this, name, type);
}''')
s = s.replace('{ // TODO - refactor as a function', '''{ // SiliconSMART: choose bridge protocols from smartmontools' device database.
  silicon_usb_identity usb;
  if (silicon_usb_identity_for(name, usb)) {
    const char *type = get_usb_dev_type_by_id(usb.vendor, usb.product, usb.version);
    if (!type) type = "sat";
    return get_smart_device(name, type);
  }
  // TODO - refactor as a function''')
assert 'return new silicon_usb_device(this, name, type);' in s
p.write_text(s)
shutil.copyfile(root / 'Backend/siliconsmart_usb.h', source / 'siliconsmart_usb.h')
shutil.copyfile(root / 'Backend/silicon_usb_capture.mm', source / 'silicon_usb_capture.mm')
