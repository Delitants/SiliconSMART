# SiliconSMART

Native drive health for Apple silicon Macs. Read SMART data, inspect ATA and NVMe health values, run supported ATA self-tests, and export JSON reports.

Download the **arm64 unsigned PKG** from [Releases](https://github.com/Delitants/SiliconSMART/releases). Requires macOS 14 or later. Install it, then open SiliconSMART from Applications. Intel and Rosetta are not supported.

This preview is not Developer ID signed or notarized. Verify the published SHA-256 checksum before installing. macOS may require an explicit per-app approval. Do not disable Gatekeeper, SIP, or startup security.

## USB support

The installer bundles a user-space USB transport and smartmontools. No kernel extension or background service is installed. Allow **Removable Volumes** access when macOS asks, then authorize the USB check with an administrator account. Full Disk Access is not required. USB checks briefly unmount the selected disk: close files on it first. The app restores previously mounted volumes and refuses to force a busy disk offline.

Supported protocol paths include SAT USB-to-SATA and smartmontools’ Realtek, JMicron and ASMedia USB-to-NVMe protocols. Compatibility depends on the enclosure; those protocol paths are not a guarantee for every bridge. UAS-only, composite, multi-LUN and multi-disk/RAID enclosures are unavailable in this preview. USB capture of the startup disk is refused.

Native NVMe health works through macOS. Its NVMe self-test command is unavailable. ATA short and extended tests appear only when the drive advertises support. A start request is not a completed test: read the results later.

For NVMe and supported ATA SSDs, estimated life shows the percentage **left**, not the percentage used. This is a wear estimate, not a prediction of service life. Unrecognized ATA models with only a generic health score show **Unavailable** with an explanation; a score of 100 is not proof of no wear.

Temperature reads include standard ATA temperature statistics and SCT status. The Plextor PX-256M6Pro with firmware 1.05 also uses PlexTool’s vendor thermal query over USB. It reports **Normal** or **High**, rather than degrees Celsius; an unrecognized response stays unknown.

Plextor M6 Pro models use PlexTool’s 3,000-cycle wear model and the drive’s raw erase count. The app shows the count and calculation basis alongside the percentage.

SMART cannot predict every failure. Keep backups. Reports include serial numbers; review them before sharing.

## Build

Install Xcode command-line tools and Python 3, then run `bash Scripts/build.sh`. The script downloads pinned smartmontools and libusb sources and creates an arm64 PKG in `dist/`. The package contains corresponding dependency sources and the USB modifications.

## Remove

Quit the app, then run `sudo bash Scripts/uninstall.sh`. Removing the app does not stop a self-test already running in drive firmware.

GPL-2.0-or-later. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
