#!/usr/bin/env python3
"""Check an authorized helper's saved USB-read reply; never access a device."""
import json
import sys
from pathlib import Path

reply = json.loads(Path(sys.argv[1]).read_text())
if reply.get('error'):
    sys.exit('USB read failed: ' + reply['error'])
status = reply.get('exitStatus', -1)
if status < 0 or status & 7:
    sys.exit(f'USB read did not complete: smartctl exit status {status}')
report = json.loads(reply.get('smartJSON') or '{}')
if not report.get('model_name') or not report.get('serial_number'):
    sys.exit('USB read lacks the drive model or serial number')
if not isinstance(report.get('smart_status', {}).get('passed'), bool):
    sys.exit('USB read lacks a SMART health assessment')
print('USB identity and SMART health were read successfully')
