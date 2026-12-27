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

# Add an explicit, fixed vendor thermal-status log. Generic SMART reads and
# unrelated models never issue vendor commands.
p = source / 'ataprint.h'
s = p.read_text().replace('  bool sct_temp_sts = false, sct_temp_hist = false;',
    '  bool plextor_temp_status = false;\n  bool sct_temp_sts = false, sct_temp_hist = false;')
p.write_text(s)
p = source / 'smartctl.cpp'
s = p.read_text().replace('      } else if (!strcmp(optarg,"scttempsts")) {',
    '      } else if (!strcmp(optarg,"plextor-temp")) {\n        ataopts.plextor_temp_status = true;\n      } else if (!strcmp(optarg,"scttempsts")) {')
p.write_text(s)
p = source / 'ataprint.cpp'
s = p.read_text().replace('#include "dev_interface.h"', '#include "dev_interface.h"\n#include "siliconsmart_plextor.h"')
s = s.replace('          need_smart_logdir\n', '          options.plextor_temp_status\n       || need_smart_logdir\n')
s = s.replace('  // Print Pending Defects log', r'''  if (options.plextor_temp_status && retid >= 0 && nonempty(&drive, sizeof(drive))) {
    char model[41], firmware[9];
    ata_format_id_string(model, drive.model, sizeof(model)-1);
    ata_format_id_string(firmware, drive.fw_rev, sizeof(firmware)-1);
    auto thermal = silicon_plextor::read_status(model, firmware,
      [device](bool data_out, unsigned feature, unsigned char *data) {
        ata_cmd_in in;
        in.in_regs.command = 0xff;
        in.in_regs.features = feature;
        if (data_out) in.set_data_out(data, 1);
        else in.set_data_in(data, 1);
        return device->ata_pass_through(in);
      });
    if (thermal.supported) {
      json::ref jref = jglb["plextor_temperature_status"];
      jref["method"] = "PlexTool 1.1.5 thermal flag";
      jref["valid"] = thermal.valid;
      if (thermal.valid) {
        jref["raw_value"] = thermal.value;
        const char *status = thermal.state == silicon_plextor::normal ? "normal" :
                             thermal.state == silicon_plextor::high ? "high" : "unknown";
        jref["status"] = status;
        jout("PlexTool thermal status: %s (0x%08x; not Celsius)\n", status, thermal.value);
      } else {
        jref["error"] = thermal.error;
        jref["transport_error"] = device->get_errmsg();
        pout("PlexTool thermal status: %s: %s\n", thermal.error, device->get_errmsg());
        returnval |= FAILSMART;
      }
    }
  }

  // Print Pending Defects log''')
assert 'PlexTool thermal status:' in s and 'options.plextor_temp_status\n       || need_smart_logdir' in s
p.write_text(s)
shutil.copyfile(root / 'Backend/siliconsmart_plextor.h', source / 'siliconsmart_plextor.h')
