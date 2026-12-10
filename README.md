# 💾 apt_autopatch

Human-friendly Bash scripts for safely updating, cleaning, and maintaining Debian and Debian-based Linux systems (e.g., Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Proxmox).

## Purpose

Running blind `apt upgrade` commands on servers or workstations makes it easy to miss breaking changes, forget cleanup steps, or overlook pending kernel reboots. **`apt_autopatch`** streamlines routine system maintenance into a clean, reliable workflow:

- Gives you an at-a-glance overview of the host before making any changes.
- Offers either a **guided review mode** (with parallel changelog previews before upgrading) or a **superquiet hands-off mode** (zero confirmation prompts, compact single-screen progress).
- Handles package cleanup, SSD trimming, and reboot scheduling cleanly and safely.

## Variants

| Script | Best for | Confirmation prompts | Output style | Reboot prompt |
| :--- | :--- | :--- | :--- | :--- |
| **`apt_autopatch.sh`** | Servers & workstations where you want to inspect updates first | Start prompt, pre-upgrade pause, standard `apt` prompts | Full package cards with descriptions & changelogs + live `apt` output | Yes (`[N]` / `[T]` / `[A]`) |
| **`apt_autopatch_superquiet.sh`** | Fast, hands-off patching without typing "yes" | **None** during updates (`-y`, non-interactive `debconf`/`dpkg`/`ucf`/`needrestart`/`apt-listchanges`); only asks to acknowledge if local config files were kept | Compact single-screen progress with animated spinners (shows last 25 log lines on error; highlights kept configs + `diff` command) | Yes (`[N]` / `[T]` / `[A]`) |

## Key Features

- **System Dashboard:** Displays hostname, privilege mode (`root`/`sudo`/`doas`), OS version, running kernel, uptime, and a color-coded disk usage bar for `/` before starting.
- **Lock-Aware Execution:** Automatically detects running background package managers (`apt`, `apt-get`, `dpkg`, `unattended-upgrades`) and waits with an animated live timer until the lock is released.
- **Parallel Changelog Preview (`apt_autopatch.sh`):** Fetches package descriptions in one batch and pulls recent changelog entries across 8 parallel workers (with a 10-second per-package timeout and a live progress bar).
- **Review-Before-Upgrade Gate (`apt_autopatch.sh`):** Renders color-coded package cards (`old version → new version`, description, and changelog highlights) and pauses so you can inspect everything or abort with `Ctrl+C` before upgrading.
- **Hands-Off Non-Interactive Mode (`apt_autopatch_superquiet.sh`):** Skips changelog fetching, confirmation gates, and verbose `apt` output; runs `apt-get` fully non-interactively (keeping modified local config files via `--force-confdef`/`--force-confold` and `UCF_FORCE_CONFFOLD=1`, auto-restarting services via `NEEDRESTART_MODE=a`), keeps `sudo` credentials refreshed during long upgrades, and captures command output to display diagnostics if a step fails. If any package ships a newer default config alongside a kept local file (`*.dpkg-dist` / `*.ucf-dist`), a dedicated notice box lists both paths with ready-to-run `diff -u` commands and requires confirmation (`[Enter]`) before proceeding to the reboot prompt.
- **Automated Cleanup & SSD TRIM:** Purges unused dependencies, clears the APT cache, and runs `fstrim` (gracefully skipping if unavailable or unsupported, such as in containers).
- **Automatic Release-Info Handling:** If a GPG-signed repository changes metadata (e.g., Debian `Suite: stable → oldstable`), `apt-get update` is retried automatically with `--allow-releaseinfo-change` and the exact change is reported in the completion summary — no manual intervention needed.
- **Held-Back & Phased Update Detection:** Identifies packages held back (`apt-mark hold` / dependency holds) or deferred via Ubuntu phased updates, lists them clearly instead of falsely reporting the system as completely up to date, and excludes them from misleading upgrade previews.
- **Summary & Smart Reboot Management:** Displays total runtime, updated and held-back package counts, detects `/var/run/reboot-required` with triggering packages, and lets you reboot with a countdown, schedule a reboot (`HH:MM`), or postpone it.
- **Safe Cleanup on Exit:** Uses strict Bash error handling (`set -euo pipefail`) and an `EXIT` trap to stop spinners, restore cursor visibility, and remove temporary files.
- **No `sudo` Required as Root:** Runs directly when executed as `root` (e.g., on minimal Debian installs or LXC containers), and automatically falls back to `sudo` or `doas` for regular users.

## Optional: Make Available Globally

To run either script from any directory (omit `sudo` if running as `root`):

```bash
# Interactive review version
sudo install -m 755 apt_autopatch.sh /usr/local/bin/apt_autopatch

# Hands-off superquiet version
sudo install -m 755 apt_autopatch_superquiet.sh /usr/local/bin/apt_autopatch_superquiet
```

Then simply run:

```bash
apt_autopatch
# or
apt_autopatch_superquiet
```
