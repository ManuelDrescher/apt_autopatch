# 💾 apt_autopatch

An interactive, human-friendly Bash script for safely updating, cleaning, and maintaining Debian and Debian-based Linux systems (e.g., Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Proxmox).

## Purpose

Running blind `apt upgrade` commands on servers or workstations makes it easy to miss breaking changes, forget cleanup steps, or overlook pending kernel reboots. **`apt_autopatch`** streamlines routine system maintenance into a single, guided workflow:

- Gives you an at-a-glance overview of the host before making any changes.
- Shows **which packages** will be updated, **what each package does**, and **what changed** (fetched in parallel via `apt-get changelog`) *before* applying updates.
- Handles package cleanup, SSD trimming, and reboot scheduling cleanly and safely.

## Key Features

- **System Snapshot:** Displays hostname, OS version, running kernel, and free disk space on `/` before starting.
- **Lock-Aware Execution:** Automatically detects and waits for running background package managers (`apt`, `apt-get`, `dpkg`, `unattended-upgrades`) to release their lock.
- **Parallel Changelog Preview:** Fetches package descriptions in one batch and pulls recent changelog entries across 8 parallel workers (with a 10-second per-package timeout and live spinner).
- **Review-Before-Upgrade Gate:** Renders color-coded package cards (`old version → new version`, description, and changelog highlights) and pauses so you can inspect everything or abort with `Ctrl+C` before upgrading.
- **Automated Cleanup & SSD TRIM:** Purges unused dependencies, clears the APT cache, and runs `fstrim` (gracefully skipping if unsupported, such as in containers).
- **Smart Reboot Management:** Detects `/var/run/reboot-required`, lists the exact packages that triggered it, and lets you reboot immediately, schedule a reboot for a specific time (`HH:MM`), or postpone it.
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
