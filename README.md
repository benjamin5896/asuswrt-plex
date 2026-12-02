# Plex on Asuswrt-Merlin (native)

Two small POSIX shell scripts for running **Plex Media Server natively on an Asus router running Asuswrt-Merlin + Entware**, plus a nightly job that fills in intro/credits markers from [TheIntroDB](https://theintrodb.org) using [plex-sync](https://github.com/TheIntroDB/plex-sync).

Developed and tested on an **RT-BE92U** (aarch64, ~1 GB RAM, Entware on a USB flash drive).

| Script | What it does |
| --- | --- |
| `plex-media-server.sh` | One-command install **and** upgrade of Plex Media Server, including the boot service |
| `plex-sync.sh` | Installs and auto-updates plex-sync, then runs it every night against your live Plex library |

## Requirements

- Asuswrt-Merlin router with a **64-bit ARM (aarch64)** CPU
- [Entware](https://github.com/Entware/Entware/wiki/Install-on-Asuswrt-Merlin) installed on a USB drive (mounted at `/opt`). Plex's metadata gets big, so use a decent drive and keep an eye on free space.
- SSH access to the router
- *For plex-sync only:* a **Plex Pass** subscription, and **Custom JFFS scripts and configs** enabled (Administration → System) so the schedule survives reboots

Run both scripts in the router shell over SSH.

## Install Plex

```sh
cd /opt/tmp
wget -O plex-media-server.sh https://raw.githubusercontent.com/benjamin5896/asuswrt-plex/main/plex-media-server.sh
sh plex-media-server.sh
```

The script will:

1. Check the router is aarch64 and Entware is present
2. Install what it needs with `opkg` (`binutils xz tar gzip wget-ssl ca-certificates patchelf`)
3. Ask plex.tv for the current arm64 `.deb` and download it
4. Unpack it to `/opt/plex/server` (program) with data in `/opt/var/plex` (library and settings)
5. Fix helper binaries with `patchelf` only if their interpreter path doesn't exist
6. Write `/opt/etc/init.d/S97plex` so Plex starts at boot
7. Start Plex and print the URL

Then open `http://<router-ip>:32400/web` and finish setup.

### Options

```sh
sh plex-media-server.sh                    # auto-detect the latest arm64 .deb
sh plex-media-server.sh "<deb url>"        # use a specific download link
PLEX_DEB_URL="<deb url>" sh plex-media-server.sh
sh plex-media-server.sh --force            # reinstall even if not newer (or FORCE=1)
```

### Upgrading

Just run the script again. It reads the installed version from Plex's own log and compares it with the version it's about to download. If the new one isn't newer it prints *Nothing to do* and exits **before** downloading or stopping anything. Your library and settings are untouched because they live in a separate folder.

### Service control

```sh
/opt/etc/init.d/S97plex start
/opt/etc/init.d/S97plex stop
/opt/etc/init.d/S97plex restart
tail -f /opt/var/plex/pms.out        # console output
```

### Remove Plex

```sh
/opt/etc/init.d/S97plex stop
rm -rf /opt/plex /opt/var/plex /opt/etc/init.d/S97plex
```

## Nightly intro/credits markers (plex-sync)

```sh
cd /opt/tmp
wget -O plex-sync.sh https://raw.githubusercontent.com/benjamin5896/asuswrt-plex/main/plex-sync.sh
sh plex-sync.sh update       # download plex-sync into /opt/plex-sync
```

Try it before you schedule anything. First a dry run with the tool itself:

```sh
export PLEX_CONFIG_DIR="/opt/var/plex/Plex Media Server"
export PLEX_SYNC_STATE_DIR=/opt/plex-sync/state
/opt/plex-sync/plex-sync config check
/opt/plex-sync/plex-sync preview --limit 20
```

Then, once that looks right:

```sh
sh plex-sync.sh install      # install + schedule nightly at 05:30
```

| Command | Effect |
| --- | --- |
| `sh plex-sync.sh` | Update plex-sync if needed, then run a sync now |
| `sh plex-sync.sh install` | Install plex-sync, copy the script to `/opt/plex-sync/plex-sync.sh`, add the cron entry and a `services-start` hook |
| `sh plex-sync.sh update` | Only install/update plex-sync |
| `sh plex-sync.sh uninstall` | Remove the schedule |

### What each run does

- Takes a lock so two runs can't overlap
- Checks GitHub for a newer plex-sync release; if there is one it downloads it, **verifies the SHA-256 against the release's `checksums.txt`**, test-runs it, and only then swaps it in (the previous binary is kept as `plex-sync.old`, and a failed update never touches the working one)
- Skips the night (and logs why) if Plex isn't answering on `127.0.0.1:32400`
- Runs `plex-sync sync --yes` at lowest CPU priority with a 4-hour watchdog, writing to the live Plex database (`PLEX_SYNC_ALLOW_LIVE=true`)

```sh
tail -f /opt/plex-sync/nightly.log
```

### Settings

| Variable | Default | Purpose |
| --- | --- | --- |
| `PLEX_SYNC_DIR` | `/opt/plex-sync` | Where the binary, state and log live |
| `PLEX_SYNC_AUTO_UPDATE` | `1` | Set to `0` to stop checking for new releases |
| `TIDB_API_KEY` | unset | Your TheIntroDB API key, if you have one |

The schedule is `30 5 * * *`, after Plex's default maintenance window (02:00–05:00). Change `CRON_TIME` at the top of the script to move it.

> **Heads up:** plex-sync edits Plex's database while Plex is running. Take a backup of `/opt/var/plex/Plex Media Server/Plug-in Support/Databases/` first, and use `plex-sync undo` if you want to roll markers back.

## Why a native install works (and the quirks it handles)

- The router's own `/lib` is 32-bit, so 64-bit glibc programs can't use it. That's why .NET apps need Entware's loader, but **Plex's arm64 `.deb` is a musl build**, so it's run directly with its own bundled loader and `LD_LIBRARY_PATH` instead. Running it through Entware's glibc loader segfaults.
- The init script exports `PLEX_MEDIA_SERVER_HOME`, `PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR` and `PLEX_MEDIA_SERVER_TMPDIR`, and sets `ulimit -s 3000` to keep memory down.
- Router shells are BusyBox `ash`: `command -v` is unreliable and tools like `od` and `vmstat` are missing, so the scripts avoid them.
- Both scripts refuse to run with Windows (CRLF) line endings and tell you how to fix it: `sed -i 's/\r$//' script.sh`.

## Performance notes

On a ~1 GB router the bottleneck is almost always **flash-drive I/O**, not CPU. Expect:

- Slow first start and a long initial library scan; loudness/analysis jobs can hammer the disk for a while
- Swap on the same flash drive makes things worse when RAM is tight. A SATA/NVMe-backed or better-quality USB drive helps a lot.
- Heavier apps (Jellyfin, Radarr, Sonarr, Prowlarr) were tried natively on the same hardware and were too slow alongside Plex. Running the \*arr apps on another machine is much more comfortable.
- Transcoding is not realistic on this hardware. Use direct play.

## Troubleshooting

| Symptom | Try |
| --- | --- |
| `opkg not found` | Check `ls -l /opt/bin/opkg` |
| `Windows (CRLF) line endings` | `sed -i 's/\r$//' plex-media-server.sh` |
| Plex won't start | `tail -n 50 /opt/var/plex/pms.out` and `ps w \| grep -i plex` |
| `Nothing to do` on upgrade | You're already on the newest version; use `--force` to reinstall |
| plex-sync does nothing | Check `Plex Pass` is active and the TheIntroDB API is up; see `nightly.log` |
| No `.deb` link found | Pass one manually: `sh plex-media-server.sh "<url>"` |

## Credits

- [TheIntroDB/plex-sync](https://github.com/TheIntroDB/plex-sync) for the marker sync tool
- [Asuswrt-Merlin](https://www.asuswrt.com) and [Entware](https://github.com/Entware/Entware)

Not affiliated with Plex, Asus, or TheIntroDB. Use at your own risk.
