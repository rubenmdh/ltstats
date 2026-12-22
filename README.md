# LTstats
> This is a fork of [lukastautz/ltstats](https://github.com/lukastautz/ltstats). It adds builds for more architectures, a reorganized interface, per-monitor visibility, Telegram notifications, an optional SMART/network inventory, ping and TCP checks and several security fixes. The agent protocol and the data files are unchanged.

LTstats is a lightweight resource monitoring system (currently limited to systems running Linux), with various main features:
- Agent-server architecture, no special permissions or ports required
- Low resource usage
- Web interface with status pages, charts with historical data and an admin interface
- Notification support, both up/down notifications and resource thresholds
- Saving the data locally in memory in case the server is unreachable
- Secure: both the server and the agent run as unprivileged users and all install scripts verify all checksums before using binaries, and the install commands also verify the downloaded scripts before using them
- Rather easy setup
- Simple C backend and plain JavaScript frontend without a build step, which can be modified easily

LTstats is divided into an agent part that runs on the systems that should be monitored and collects various datapoints (kernel, processor, CPU cores, uptime, CPU usage, CPU iowait, CPU steal, RAM total and usage, swap total and usage, disk total and usage, network traffic and disk IO) and uploads it to the server, and the server part, which is only running on one server, has three main functions: saving the data, sending notifications and displaying the web interface. Both the agent and the server are written in C and don't use much storage/RAM (the agent uses around 250 KB storage and 300 KB RAM, the server around 150 KB storage and 500 KB RAM (depending on the count of monitors)). The storage usage of the statistics are around 20 MB/monitor/year with default settings (40 bytes per datapoint and one datapoint per minute).

### Table of contents
- [Caveats](#caveats)
- [Installation/Quickstart](#installationquickstart)
- [Upgrading](#upgrading)
- [Backups](#backups)
- [Public/private settings](#publicprivate-settings)
- [Time synchronization](#time-synchronization)
- [Scalability](#scalability)
- [Manual installation](#manual-installation)
- [Compiling](#compiling)
- [Security](#security)
- [Requirements](#requirements)
- [Notifications](#notifications)
- [Inventory (SMART, network)](#inventory-smart-network)
- [Service checks](#service-checks)
- [Web interface](#web-interface)
- [Dependencies](#dependencies)
- [Storage](#storage)
- [Docker (not recommended)](#docker-not-recommended)
- [Uninstalling](#uninstalling)

## Caveats
- Builds exist for x86_64, i686, armhf (ARMv6 and newer), arm64 and riscv64; only Linux is supported
- Possibilities for automated deployment of agents across a large fleet are limited
- Single-user (the admin user)
- A (TLS) reverse proxy is necessary
- Limited debugging possibilities
- The history of CPU, RAM, disk and network is stored per system as a whole, not per filesystem or interface (the inventory only shows their current state)
- Availability is the share of minutes for which data exists. An agent that can't reach the server keeps up to a day of data and sends it later, so network outages don't lower it; use a service check for reachability

## Installation/Quickstart
Releases of this fork are built by GitHub Actions when a `v*` tag is pushed. On the server (systemd, as root):
```sh
curl -fsSLO https://github.com/rubenmdh/ltstats/releases/latest/download/install_server.sh && bash install_server.sh
```
The installer asks for the data directory (default `/var/lib/ltstats`), the admin password and the port. Every file it downloads is verified against checksums contained in the script.

Then add a monitor in the admin area and use "Copy command" to get the install command for the system to be monitored. That command also installs the inventory collector; replace `inventory` with `no-inventory` if you don't want it.

**Important**: You need a webserver for the TLS termination. It should listen on port 443, support TLS 1.2 (BearSSL does not support TLS 1.3) and proxy the requests to `127.0.0.1:PORT`, passing the client address in `X-Forwarded-For` (used to rate limit logins). With Caddy, `reverse_proxy 127.0.0.1:9999` does that. The admin login only works over HTTPS.

**To save settings, new monitors and so on, click "Save" at the top of the admin area.**

## Upgrading
Run `ltstats-update` as root (server first, then the agents). It backs up the data directory, verifies the downloads, restarts and rolls back if the new version doesn't start. A customized `notify.sh` is kept; set `LEAVE_HTML=1` to also keep customized web pages. If `ltstats-update` is missing (systems upgraded with version 1.4.0), use the command below once.

To switch an installation of the upstream project to this fork:
```sh
curl -fsSLO https://github.com/rubenmdh/ltstats/releases/latest/download/update.sh && bash update.sh
```
At its first start the new server moves the password hash to the file `auth` and the notification command to `exec.json`. Everyone has to log in again. Network thresholds are now really compared in bits per second (before, the values were compared with bytes per second), so check them.

## Backups
I recommend that you take regular backups, the data can usually be compressed to 20-40% of the uncompressed size.

## Public/private settings
- Monitors: by default, public monitors show everything and private ones hide what is selected under "Settings". Each monitor can have its own selection instead, for example only percentages or only CPU and RAM
- Inventory: per monitor, you choose which sections visitors see (nothing by default). Serial numbers are never shown to visitors
- Status pages: private ones can only be seen when logged in
- Notes and service check targets: private ones are only shown when logged in

## Time synchronization
An accurate time is required (less than 5s deviation is optimal) on the server and on the agents. The installers use the NTP client of the distribution (chrony, systemd-timesyncd, ...); the NTP client of the upstream project is removed on upgrade.

## Scalability
Generally, LTstats can handle thousands of monitors without a problem, but you will have to increase the fd limit if you have over 1000 monitors.
The LTstats server is simply an accept()->read()->fork() model (fork only for the web interface requests, not for agents uploading data), this means that the latency between the reverse proxy should be the lowest possible as otherwise reading will take too long, so, unless impossible, **the reverse proxy should be on the same server as the LTstats server**.

## Manual installation
If you want to manually install the server, you have to do a few things:
- Optionally, compile LTstats
- Create a directory where the data will be stored, copy `{status,monitor,admin}-source.html` to it as `{status,monitor,admin}.html`, plus `apexcharts.min.js`
- Create `data.json` with at least the following content:
```json
{"time":1,"hash":"SHA256_HASH_HEX","monitors":{},"pages":{"main":["Main page",true,[]]},"hide":[],"notifications":{"every":60,"sample":30},"copy":""}
```
- Start the server with the following arguments: `{PATH} {MAX_CHILDREN (a reasonable value is 10 to 200)} {PORT}`

## Compiling
Install [zig](https://ziglang.org/download/) 0.17.1, git and curl, then run `make` (or `./build.sh ARCH...`). All architectures are cross-compiled from one machine; BearSSL and json-c are cloned at fixed commits into `deps/`. `./release.sh VERSION` assembles the release files in `dist/release`, and `python3 tests/run.py ARCH...` tests the binaries (foreign architectures need qemu-user).

## Security
- Agent and server run as the unprivileged `ltstats` user in hardened systemd units. Only the optional inventory collector runs as root (needed to read SMART data), on a timer, and it only reads
- The password is stored as PBKDF2-HMAC-SHA256 with a random salt in the file `auth`. Sessions are random, expire after 7 days, end with "Log out" or a password change and don't survive a restart. After 5 wrong passwords an address is locked out for increasing periods
- A forgotten password can be reset by adding `"hash":"SHA256_OF_THE_NEW_PASSWORD"` to `data.json` and restarting the server
- The notification command (`exec.json`) can only be changed on the server
- Downloads are verified with checksums. The install command in the admin area verifies the installer; the one-line server installation above trusts GitHub for the first download

## Requirements
The binaries are statically-compiled, so there are no user-space dependencies like libc.
Only two requirements have to be met in order for the agent to work, and only one for the server:
- Linux (any kernel compiled in the last decade should work) (theoretically it would be possible to port the agent to other OSes, however, at this time, nothing of that sort is planned)
- For the agent: procfs mounted at /proc, optimally also sysfs at /sys for reliable detection of the core count (however, this is not required)

## Notifications
The server calls the command in `exec.json` (in the data directory) when a threshold is reached or no longer met. The default calls the included `notify.sh`, which supports Telegram and e-mail. For Telegram, create a bot with [@BotFather](https://t.me/BotFather) and run on the server:
```sh
cd /var/lib/ltstats && sudo -u ltstats ./notify.sh --setup
```
`./notify.sh --test` sends a test message. For e-mail, install msmtp, configure `/etc/msmtprc` and add `SMTP_SENDTO=you@example.com` to `notify.conf`.

The arguments `NAME`, `PUBLIC_TOKEN`, `TYPE` (`DOWN`, `CPU_USAGE`, `CPU_IOWAIT`, `CPU_STEAL`, `RAM_USAGE`, `SWAP_USAGE`, `DISK_USAGE`, `NET_RX`, `NET_TX`, `DISK_READ`, `DISK_WRITE`), `STILL_MET` (`TRUE` or `FALSE`) and `VALUE` are replaced. The first element must be the absolute path of the executable. Thresholds are edited in the "Alerts" tab, where monitors can also be muted.

## Inventory (SMART, network)
`inventory.sh` runs on a monitored system every 30 minutes and sends drive health (needs `smartmontools`), filesystems, ZFS pools, software RAID, network interfaces with their addresses and temperatures. The agent is not involved. `ltstats_inventory --print` shows exactly what is sent.

## Service checks
The server itself can check hosts with ping or a TCP connection (tab "Service checks"), with latency history, availability and alerts. Ping needs `net.ipv4.ping_group_range` to include the group of the server, which the installer takes care of.

## Web interface
The status page has a compact view with bars and a detailed table. The pages are the files `{status,monitor,admin}.html` in the data directory and can be modified; updates replace them unless `LEAVE_HTML=1` is set. All API paths are listed in `web.c`. The upstream author appreciates it if the link to the LTstats homepage is left in the footer.
If you want a favicon, copy `favicon.ico` into the data directory and restart the server.

## Dependencies
Apart from the libc (currently [musl](https://musl.libc.org) is used), the server depends on [json-c](https://github.com/json-c/json-c) and the agent depends on [BearSSL](https://bearssl.org).
The status pages and the admin interface do not depend on any libraries, the details/monitor page depends on ApexCharts for the graphs, however, as they changed their license from the GPL to one that could potentially cost money, a switch to another library may be necessary in the future, but for now the version licensed under the MIT license can be continued to be used, and, if necessary, small bugs can be fixed.

## Storage
The data directory contains one append-only file per monitor (40 bytes per minute, about 20 MB per year) and:
- `data.json`: the configuration, see `server.c` for its format
- `auth`, `exec.json`, `notify.sh`, `notify.conf`: password hash and notifications
- `alerts_*`, `chk_*`, `inv_*.json`: sent alerts, check results and inventories
- `{status,monitor,admin}.html`, `apexcharts.min.js`, `favicon.ico`: the web interface

## Docker (not recommended)
Only the server, and without ping checks unless the container allows them. There is no published image of this fork; build it after `make && ./release.sh VERSION` with `docker build -t ltstats .`. Mount a volume at `/status`, forward port 8080 and set up a reverse proxy. `ADMIN_PASSWORD` sets the initial password (otherwise a random one is printed once); `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD` and `SMTP_SENDTO` configure e-mail.

## Uninstalling
- Agent: `systemctl disable --now ltstats_agent ltstats_inventory.timer; rm /etc/systemd/system/ltstats_agent.service /etc/systemd/system/ltstats_inventory.* /etc/monitoring_token /bin/ltstats_agent /usr/local/bin/ltstats_inventory /usr/local/sbin/ltstats-update`
- Server: `systemctl disable --now ltstats_server; rm /etc/systemd/system/ltstats_server.service /bin/ltstats_server /etc/sysctl.d/60-ltstats-ping.conf /usr/local/sbin/ltstats-update` (and the data directory, if you want to)
