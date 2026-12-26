#!/bin/bash
set -euo pipefail
if [ "$(id -u)" != 0 ]; then echo 'Run with sudo after quitting SiliconSMART.' >&2; exit 1; fi
if pgrep -x SiliconSMART >/dev/null; then echo 'Quit SiliconSMART before uninstalling.' >&2; exit 1; fi
if pgrep -x io.github.delitants.SiliconSMART >/dev/null; then echo 'Wait for the active check and volume restoration to finish.' >&2; exit 1; fi
rm -rf '/Applications/SiliconSMART.app' '/Library/Application Support/SiliconSMART'
rm -f '/Library/PrivilegedHelperTools/io.github.delitants.SiliconSMART'
pkgutil --forget io.github.delitants.SiliconSMART
