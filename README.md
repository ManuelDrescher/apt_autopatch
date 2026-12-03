# 💾 apt_autopatch

An interactive, human-friendly Bash script for safely updating, cleaning, and maintaining Debian and Debian-based Linux systems (e.g., Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Proxmox).

## Purpose

Running blind `apt upgrade` commands on servers or workstations makes it easy to miss breaking changes, forget cleanup steps, or overlook pending kernel reboots. **`apt_autopatch`** streamlines routine system maintenance into a single, guided workflow:

- Gives you an at-a-glance overview of the host before making any changes.
- Shows **which packages** will be updated, **what each package does**, and **what changed** (fetched in parallel via `apt-get changelog`) *before* applying updates.
- Handles package cleanup, SSD trimming, and reboot scheduling cleanly and safely.

## Key Features

- **System Dashboard:** Displays hostname, privilege mode (`root`/`sudo`/`doas`), OS version, running kernel, uptime, and a color-coded disk usage bar for `/` before starting.
- **Lock-Aware Execution:** Automatically detects running background package managers (`apt`, `apt-get`, `dpkg`, `unattended-upgrades`) and waits with an animated live timer until the lock is released.
- **Parallel Changelog Preview:** Fetches package descriptions in one batch and pulls recent changelog entries across 8 parallel workers (with a 10-second per-package timeout and a live progress bar).
- **Review-Before-Upgrade Gate:** Renders color-coded package cards (`old version → new version`, description, and changelog highlights) and pauses so you can inspect everything or abort with `Ctrl+C` before upgrading.
- **Automated Cleanup & SSD TRIM:** Purges unused dependencies, clears the APT cache, and runs `fstrim` (gracefully skipping if unavailable or unsupported, such as in containers).
- **Summary & Smart Reboot Management:** Displays total runtime and disk space delta (before vs. after), detects `/var/run/reboot-required` with triggering packages, and lets you reboot with a countdown, schedule a reboot (`HH:MM`), or postpone it.
- **Safe Cleanup on Exit:** Uses strict Bash error handling (`set -eEuo pipefail`) and an `EXIT` trap to stop spinners, restore cursor visibility, and remove temporary files.
- **No `sudo` Required as Root:** Runs directly when executed as `root` (e.g., on minimal Debian installs or LXC containers), and automatically falls back to `sudo` or `doas` for regular users.

## Optional: Make Available Globally

To run `apt_autopatch` from any directory (omit `sudo` if running as `root`):

```bash
sudo install -m 755 apt_autopatch.sh /usr/local/bin/apt_autopatch
```

Then simply run:

```bash
apt_autopatch
```
