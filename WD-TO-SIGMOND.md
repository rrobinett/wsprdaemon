# wd-to-sigmond.sh — moving a WsprDaemon station to bare-metal Sigmond

`wd-to-sigmond.sh` converts a WsprDaemon station with a local RX888, KiwiSDRs or both into a bare-metal (repo)
Sigmond install, and can put it back. It runs on x86-64, and on 64-bit ARM such as a Raspberry Pi (see
[KiwiSDRs and Raspberry Pi](#kiwisdrs-and-raspberry-pi)). It is generalized from the hand conversion of KJ6MKI (RAC 84) on
2026-10-27/28, plus everything that station's first align, first reboot and first weeks turned up
(2026-11-11/12).

Run it **on the station, as the WsprDaemon user** (passwordless sudo). Never run it under sudo:
`smd` refuses that. Each phase leaves a marker in the bundle directory, and the next phase refuses
to run until it finds one.

Until the optional `rac` phase, it never touches `wd-remote-access@*` (the RAC tunnel you arrive
over), the WsprDaemon git tree, PostgreSQL or the desktop session. `sigmond-rac` is never
activated, because running it beside `wd-remote-access` could cut the only way in. Once Sigmond's
own tunnel has been set up and works, `rac` retires the WD tunnel (see
[Moving RAC to Sigmond's tunnel](#moving-rac-to-sigmonds-tunnel)).

## Phases

| Phase | What it does |
|---|---|
| `check` | Read-only. Is this station a candidate (Debian 12/13 and Ubuntu 22.04/24.04/26.04 pass; a newer Debian or Ubuntu gets a warning, anything else a FAIL), and what will not carry over (MERG_ receivers, WWV/GRAPE, missing python3.11-dev), and lists the station's own radiod channels that `post` will carry over. Warns about station scripts that still poll radiod as `hf.local` (see [Station scripts that use hf.local](#station-scripts-that-use-hflocal)). Finds the RAC tunnel in either form, `wd-remote-access@gw*` or the legacy `wd-remote-access.service`. |
| `bundle` | Captures the revert bundle under `~/wd-to-sigmond/bundle-*`. Read-only for the running stack. |
| `login` | Gets the station a working SFTP upload login on gw1 and gw2 (see [The WD gateway SFTP account](#the-wd-gateway-sftp-account)). WsprDaemon keeps running. `handover` does this first, so running it yourself is optional. |
| `handover` | Gets the gateway login as `login` does, and stops there if it cannot. Then stops and disables the WsprDaemon stack, which frees the RX888. |
| `prep` | Moves legacy radiod confs out of Sigmond's way and masks their `radiod@` units (Sigmond's install would otherwise re-enable them), removes WD's host tuning (wd-cpu-freq, wd-resctrl, wd-irq-affinity) and resets the CPU clock limits to the hardware range, handles WD's systemd manager CPUAffinity, installs python3.11-dev on Ubuntu 22.04, and installs libsystemd-dev + pkg-config (systemd-python builds against them). |
| `install` | Clones and installs Sigmond, then `smd bringup wd`. If wsprdaemon.conf recorded WWV, it also installs hamsci-physics and hf-timestd (see [PSWS / GRAPE](#psws--grape)). HFDL carries over only if WD was running it, and never on a Ryzen 5 5500U, which has too little CPU for it beside WSPR and FT8: `install` disables `hfdl-recorder` there. |
| `post` | The fixes KJ6MKI needed after bring-up (listed below). Stages kernel isolation. Carries the station's own radiod channels into Sigmond's radiod conf. |
| `reboot` | Reboots to activate isolcpus, nohz_full and rcu_nocbs. |
| `verify` | After the reboot: isolation, IRQs, CPU clocks, RX888 at 5 Gbps, services, decoders, spots, GRAPE, the station's own radiod channels and any ignored `conf.d` fragment, hs-uploader's key ownership, the RAC login the gateway dashboard shows (and a warning while two tunnels run), station scripts still naming `hf.local`, the WD gateway SFTP login and the PSWS key. |
| `rac` | Optional, once Sigmond's RAC tunnel is set up. Corrects the ssh login it advertises to the gateway dashboard, then, from a session over that tunnel, stops and disables `wd-remote-access`. |
| `restore [--check]` | Puts the station back on WsprDaemon from the bundle. Re-enables a WD tunnel that `rac` retired before it stops anything, unmasks the legacy `radiod@` units `prep` masked, and leaves Sigmond's tunnel running. |

Typical run:

```bash
./wd-to-sigmond.sh check
./wd-to-sigmond.sh bundle
./wd-to-sigmond.sh handover
./wd-to-sigmond.sh prep
./wd-to-sigmond.sh install
./wd-to-sigmond.sh post
./wd-to-sigmond.sh reboot
./wd-to-sigmond.sh verify     # after you are back in
```

`install` options: `--profile NAME` (default `wd`), `--reporter ID`, `--grid LOCATOR`,
`--callsign CALL`, `--yes`. Global options: `--bundle DIR`, `--dry-run`, `--yes`.

`install` never asks questions. It reads the reporter ID, grid and callsign from `wsprdaemon.conf`,
and always runs `smd bringup --non-interactive`. Before 2026-12-07, an `install` started from a
terminal stopped at Sigmond's radiod interview ("Instance id ... [n6gn5]:"), and the prompt sat behind
`tee`, so it looked like a hang (N6GN5). The radiod instance takes Sigmond's default, the short
hostname. The antenna description that WD's radiod advertised (for example "N6GN4 6m SA, 4m AGL")
is copied into Sigmond's radiod conf, and radiod is restarted. WD's stock text ("rx888 wsprdaemon")
is not copied. A description with quotes, or a station with more than one radiod on either side,
gets a warning instead: set it with `smd config edit radiod`.

FFTW wisdom: Sigmond seeds wisdom only from a bundle made for this exact CPU model. If a station's CPU
has no bundle, Sigmond replans from scratch. That takes hours with the station silent (N6GN4's 5500U
took about 4 h). When Sigmond has no bundle for the CPU, `install` instead adopts WD's
`/etc/fftw/wisdomf`, which WD planned on this host. It writes the `adopted=legacy-image` sidecar that
Sigmond uses for an image's baked wisdom. Bring-up then only tops up the sizes radiod reports missing.
Where a bundle exists, Sigmond seeds it as before. `smd admin wisdom plan` remeasures everything later.

## What `post` fixes, in order

1. **Checkout ownership.** git refuses to fetch or pull a checkout with mixed ownership. Root-owned checkouts under `/opt/git/sigmond` go to `sigmond`, and stray files in each `.git` go to the checkout's owner.
2. **`smd align --apply`.** Aligns every component to the blessed release, or to a release candidate with `post --manifest FILE` (`install` clones Sigmond main; aligned to the blessed release, its newer components stay but are reported as drift). It installs nothing new and never installs `sigmond-rac`.
3. **FT4/FT8 SSRC collision.** WD's template lists 8 m (40.680 MHz) under both FT8 and FT4, and ka9q-python derives one SSRC for both, so one channel silently drops. `post` removes the duplicate from FT4.
4. **systemd manager affinity.** Replaces WD's `radiod-cpu-affinity.conf` with `sigmond-cpu-affinity.conf` (everything except radiod's cores) and moves PID 1 there with taskset, because `daemon-reexec` does not narrow it.
5. **Kernel isolation.** Sets `write_kernel_isolation = true`, runs `smd admin diag cpu-affinity --apply` (isolcpus, nohz_full and rcu_nocbs on radiod's cores, the FFT core included; on a CPU with two L3 caches, such as the Ryzen 5 5500U, Sigmond isolates radiod's whole cache group, so N6GN4 has 6-11 isolated while radiod runs on 10-11), masks irqbalance and enables `sigmond-guest-irq-affinity`, which moves every movable IRQ to the first non-radiod core pair.
6. **CPU clocks.** See [CPU clock policy](#cpu-clock-policy).
7. **IGMP querier.** A 130 s root listen. Installs `igmp-querier` if the LAN has no querier.
8. **The station's own radiod channels.** See [Station radiod channels](#station-radiod-channels).
9. **Upload routing.** See [Uploads](#uploads-wd-servers-only).
10. **PSWS / GRAPE.** See [PSWS / GRAPE](#psws--grape).
11. **hs-uploader's keys.** The keys WD uploaded with carry over: if gw1 knows one of the WD user's `~/.ssh` keys and not the key Sigmond made, hs-uploader gets a copy named `<key>_wsprdaemon`; the same test against PSWS decides `id_ed25519_host` (see [PSWS / GRAPE](#psws--grape)). All candidates go in one connection per server, so a station with no gateway account costs one fail2ban strike, not one per key. K9TRV, 2026-12-28: gw1/gw2 knew its `id_rsa`, PSWS its `id_ed25519`, and neither knew the new key. hs-uploader runs as `hsupload`; any key it names that `hsupload` cannot read is chowned to it (VK5ARG: `id_ed25519` was left `wsprdaemon`-owned, mode 600).
12. **Releases uploads** (`smd sink upload`) without asking, **but only if gw1 and gw2 accept the uploader's SFTP login** (see [The WD gateway SFTP account](#the-wd-gateway-sftp-account)); then prints `smd status`.

## Station radiod channels

Operators add their own channels to WD's radiod conf: VK5ARG had `[HFAPRS]`, `[SSTV_USB]` and `[SSTV_LSB]` (9 channels) for HF APRS and SSTV decoders. `prep` moves WD's conf to `/etc/radio.legacy-wd/` and Sigmond writes a fresh minimal `radiod@<instance>.conf` with no channels at all, because its own clients (wspr-recorder, psk-recorder, hf-timestd, hfdl-recorder, ka9q-web) create theirs dynamically. Before this step existed, the operator's channels just disappeared.

`post` reads the legacy conf exactly as radiod would have and appends every **enabled** section to the new conf, except:

- `[global]` and hardware sections (any with `device =` or `hardware =`);
- what Sigmond replaces: `[WSPR]`, `[WSPR-IQ]`, `[FT8]`, `[FT4]`, `[ft8-*]`, `[WWV*]`, `[CHU*]`, `[HF MANUAL]`, `[HFDL*]`, and anything whose `data =` group is a WSPR/FT/WWV/CHU/HFDL/hf-pcm/dynamic one.

It keeps a dated backup beside the conf, skips sections already present (so it is safe to re-run), restarts radiod and prints its `[name] N channels started` lines. If WD had several radiod instances and Sigmond's names don't match them, it doesn't guess: it lists the sections to move by hand. The operator's own decoders for those streams have to be restarted on their side.

**Do not put channels in `radiod@<instance>.conf.d/`.** radiod reads `radiod@<instance>.conf` **or** the `.conf.d` directory, never both (ka9q-radio `radio.c` `loadconfig`). While the `.conf` file exists, which it always does under Sigmond, every fragment in the directory is silently ignored. Sigmond's generated header currently says the opposite; that is a Sigmond bug. VK5ARG's operator followed that header and his restart picked up nothing. `verify` FAILs on any `*.conf` file in a `.conf.d` that sits beside a `.conf`, and on any carried-over channel that is missing from the new conf.

## KiwiSDRs and Raspberry Pi

Sigmond's `wspr-recorder` records WSPR and FST4W from a Kiwi. `check` shows what each Kiwi will become, and `install`
writes one recorder instance for each Kiwi that `WSPR_SCHEDULE` uses, directly or through a `MERG_` receiver:
`/etc/wspr-recorder/<ID>.toml` and `env/<ID>.env`, with the address, password, grid and bands from `wsprdaemon.conf`.

A station with only Kiwis gets `wspr-recorder` and `hs-uploader`, and no radiod. `smd bringup` has no profile for such a
station, so `install` does those steps itself. `post` and `verify` then skip everything about radiod, the RX888, CPU
isolation and clocks. `verify` checks instead that each Kiwi gives the recorder all its channels.

What is different from WsprDaemon:

- **Names.** Sigmond needs a separate reporter name for each receiver. The first Kiwi keeps its callsign. Another Kiwi
  with the same callsign gets `/K2`, `/K3` and so on (`-K2` if the callsign already has a slash), which is a new name on
  wsprnet.org. Beside an RX888 that reports under the callsign, the first Kiwi becomes `/K1`.
- **No merging.** The receivers in a `MERG_` each report their own spots.
- **Bands are fixed.** Sigmond can't change a Kiwi's bands by time of day yet. If WD's schedule did, each Kiwi keeps as
  many bands as WD used at once, choosing those it used for the most hours, and records them all day.
- **No FT8, FT4 or WWV from a Kiwi**, and nothing above 30 MHz.
- **Fixed gain.** `KIWI_AGC_LIST` doesn't carry over: Sigmond uses the 60 dB fixed gain that is WD's default.
- **Noise adjustments.** A `DEFAULT:` adjustment carries over. Per-band ones don't.
- **The clock matters.** Sigmond times Kiwi audio by the computer's clock, so `check` warns if it isn't synchronized.

To change a Kiwi later, edit its `.toml` and restart `wspr-recorder@<ID>`. It can't be a `[[receiver]]` in
`site-profile.toml` yet, and `smd admin instance enable` refuses it because it has no radiod.

On ARM, the operating system must be 64-bit: `check` looks at the system (`dpkg --print-architecture`), not the kernel,
because Raspberry Pi OS can run a 32-bit system on a 64-bit kernel. Sigmond builds its decoders on the computer itself.
With less than 1 GB of memory, the recorders get `wspr-recorder`'s settings for small computers. An RX888 on ARM has not
been tried.

## CPU clock policy

`prep` removes WsprDaemon's `wd-cpu-freq` service and resets every core's clock limits, so WD's
caps cannot fight Sigmond's. `post` then applies Sigmond's own policy:

```bash
smd admin diag cpu-freq --apply
```

- **radiod's cores** are held at one fixed clock: scaling_min == scaling_max on older Sigmond, the performance governor at a 3.2 GHz cap on v3.96 (3.2 GHz on KJ6MKI's 5560U). On an isolated (nohz_full) core `/proc/cpuinfo` and scaling_cur_freq go stale and can read 400 MHz; count real cycles with `sudo perf stat -C <cpu> -e cycles sleep 5`. A steady clock keeps the FFT's timing predictable. Expect the FFT's CPU percentage to rise a little at a lower fixed clock (KJ6MKI: 44% → 49%). That does not mean more work.
- **The other cores** (decoders, recorders, the rest of the system) run the powersave governor with a lower cap. On AMD's amd-pstate driver in active mode the cap cannot go below the nominal clock, so a 1.4 GHz cap really runs at about 2.4 GHz on some CPUs. On N6GN4's 5500U the decoder cores really ran at 1.4 GHz and 80-96% busy; `smd admin diag cpu-freq --other-max-mhz 3000 --apply --save` raised them and keeps the change across reboots. If FT8 decodes start running long, look at this cap first.
- `smd-cpu-freq.service` re-applies the policy at every boot.

`verify` fails if `smd-cpu-freq.service` is not enabled, if a radiod core floats (neither min == max nor
the performance governor), or if `smd admin diag cpu-freq` reports a CPU off policy. It checks the kernel
isolation against what smd staged in `/etc/default/grub.d/sigmond-cpu-isolation.cfg`, and that radiod's
CPUs are inside it.

## Uploads: WD servers only

A converted station uploads **only to the WD servers**, as it did under WsprDaemon. WD30's
forwarders post onward to wsprnet.org and pskreporter.info; the station posts nowhere directly.
`post` sets this with:

```bash
smd config reporters --wsprnet-proxy on
smd config upload psk-recorder <reporter> --on --via server-merge
smd config upload meteor-scatter <reporter> --on --via deposit     # only if meteor-scatter runs
```

It warns if hs-uploader still runs a direct wsprnet pipeline.

> **Caution — `smd sink upload` and `smd admin uploader manifest --write` regenerate
> `/etc/hs-uploader/pipelines.toml`.** Before sigmond 7df8c7d that rewrite added direct
> PSKReporter pipelines and swapped the gateway key (KJ6MKI, 2026-11-12). Since 7df8c7d it keeps
> the WD-only routing and the station's `id_rsa_wsprdaemon` key, and shows a diff first; since
> 74b62a7 it gives `grape-psws` its own PSWS key. Run `smd admin uploader manifest` (read-only)
> before any `--write`, and read the diff. In scripts, its exit code is 0 when the file is up to
> date and 1 for drift *or* failure: read stdout ("is up to date", "DRIFT —", "would create" mean a
> clean read; a line on stderr starting "uploader:" is a failure).
>
> A hand-placed `/etc/hs-uploader/pipelines.d/<client>.toml` replaces every rendered pipeline of
> that client (the render says so). Remove it when you want the render to own that client again.

## PSWS / GRAPE

This applies only where wsprdaemon.conf recorded WWV (a WWV/WWVB band in a `WSPR_SCHEDULE`
line), in other words to stations that uploaded GRAPE under WsprDaemon.

**`install`**
- Installs `hamsci-physics` first: hf-timestd needs it as a path dependency and fails to install without it.
- Installs `hf-timestd`, configures it, then installs it again: its installer skips its systemd and chrony phases until a config exists. Sets its service profile to `full` so the metrology channels run.
- Runs `smd config init` for both. The GRAPE upload pipeline (`grape-psws`) is only generated once hamsci-physics has its config.
- Since sigmond 6ce1bc5, `smd install` also starts `grape-daily.timer`, which packages each UTC day at about 01:00 UTC. Without it no GRAPE dataset is built and nothing uploads.

**Disk space.** hf-timestd writes about 46 GB of raw IQ a day to `/var/lib/timestd/raw_buffer`.
Sigmond's storage ledger prunes it from 85% full, but never today's or yesterday's data.
- `check` warns when the disk that will hold it has less than 150 GB free. Free space, or mount a bigger drive at `/var/lib/timestd`, before converting.
- `verify` repeats that warning, and fails if the ledger is not running or does not manage hf-timestd.

**`post`**
1. Copies WD's ids over: `PSWS_STATION_ID` and `PSWS_DEVICE_ID` from wsprdaemon.conf become
   `smd config psws --station <id> --instrument hf-timestd=<device id>`. The station keeps its
   existing PSWS station and instrument; no new account is needed.
2. If PSWS knows one of the WD user's `~/.ssh` keys for this station and not the key Sigmond made,
   installs that key as `id_ed25519_host` and keeps the generated one beside it as
   `id_ed25519_host.before-wd-<time>`.
3. Runs the PSWS key check below. Here a refused key is only a WARN, because the operator may not have registered it yet.

**Operator step, only if that check still warns:** log in at <https://pswsnetwork.eng.ua.edu/>,
open the station and add the public key the script printed.

### The PSWS key check

A converted station keeps `id_rsa_wsprdaemon` as hs-uploader's main key, because the WD gateways
know it. PSWS knows only the key registered at its portal; on KJ6MKI that is `id_ed25519_host`,
and PSWS refuses `id_rsa_wsprdaemon`. Since sigmond 74b62a7 the render gives `grape-psws` its own
`ssh_key_file = id_ed25519_host`, and `smd psws enroll/status/verify` name that same key. (Before
74b62a7, `smd psws verify` could pass while the generated pipeline would have been refused.)

The script keeps its own check as an independent confirmation, and because a hand-placed
`pipelines.d` drop-in can override the render. It finds the key `grape-psws` really uses (its transport's `ssh_key_file`, else the
manifest's `[identity]` key, searching `pipelines.toml` and `pipelines.d/*.toml`). It then runs a
**login-only** SFTP test as the hs-uploader user, with `IdentitiesOnly=yes` so ssh cannot fall
back to another key. Nothing is uploaded. If PSWS refuses, the script prints the public key to
register.

`verify` fails if `grape-daily.timer` is inactive or if PSWS refuses the GRAPE key.

To check by hand on any Sigmond station:

```bash
smd psws status      # offline: station id, instrument ids, key path, last verified
smd psws verify      # live login as the station id (no upload)
```

## The WD gateway SFTP account

hs-uploader's `wspr-wsprdaemon` pipeline sends each cycle's WSPR and FT spots as a tar to
`gw1.wsprdaemon.org` and `gw2.wsprdaemon.org` by SFTP, logging in as its `sender` (the reporter)
with the `[identity]` key: WD's own key or the RAC tunnel's, whichever gw1 knows (`post` step 11), else the one Sigmond made
at install. That account must exist on **both** gateways,
in the `sftponly` group, with that key, before uploads are released. WsprDaemon 3.3 and older
uploaded by FTP (`noisegraphs`), so such a station may never have had one.

### `handover` sets it up

Before it stops WsprDaemon, `handover` makes sure both gateways accept the login. `login` does the same at any time.

1. It offers the WD user's keys and the RAC tunnel's key to gw2, as the name Sigmond will use (the reporter id, with
   `/` made `_`).
2. Unless gw2 accepts one and WD already uploads under that name, it sends the public key to the WD servers in a small
   FTP upload, the way `smd admin rac register` does. A WD server makes the account on both gateways, or repairs the one
   that already has that key. The script waits 150 s and tests gw2 again.
3. Only then does it try gw1. Until 2027-01-01 gw1 banned an address for 10 years after one unknown login
   name, and W0CWA-TC-2 was banned that way. Both gateways now ban for 1 hour after 3 refusals in 10 minutes.
4. If a gateway still refuses, `handover` stops. **WsprDaemon keeps running**, and the script prints the line to send to
   the WsprDaemon admin.

| Station | Key it ends up with |
|---|---|
| The account exists and uploads work | the one the gateways already accept |
| The account was made for the RAC tunnel (K9TRV-5) | the RAC key; the server adds the upload rights |
| No account | the WD user's key (one is made if there is none) |
| The account has only keys this station does not hold (reinstalled) | none: an admin must add the key |

The servers never add a second key to an existing account. They need wsprdaemon_server 2.31.2 or newer: older ones make
`K9TRV_5` for `K9TRV-5`.

If gw2 accepts the login and gw1 does not answer at all, `handover` goes on with a warning. That can also mean gw1 has
banned the address. If gw2 does not answer, it stops.

This does not change how WsprDaemon uploads: WD uses SFTP only when `WD_SERVER_USER_LIST` is set in `wsprdaemon.conf`.

Refused logins count toward the bans described below. The script records each one in `~/wd-to-sigmond/gateway-refusals`
and stops trying after 2 in 10 minutes or 3 in a day.

WD may upload under another name: K9TRV-2 (2026-12-31) uploaded as `K9TRV_2`, and the gateways' `K9TRV-2` was the RAC
tunnel's account, with another key. `check` tells you when the names differ. The old account is simply not used any more.

### What happens without it

Without it (VK5ARG, 2026-11-14/15): every upload is an sshd `Invalid user <sender>`.
The gateways ban the station's IP for 1 hour after 3 of those in 10 minutes, and for a day after 3 bans. Until 2027-01-01
it was **10 years, on all ports**, and addresses banned before then still are. That included frpc's port 35735, so the RAC tunnel goes down along
with the uploads. The station still shows `wd-remote-access` as running, and frps logs a clean
`client exit success`, so it looks like the problem is on the station. It isn't: the spots
queue locally and nothing reaches wsprnet.

`post` and `verify` each test one login per gateway (login only, nothing uploaded). Only sshd's
`Permission denied (...)` counts as a refusal; it costs one fail2ban strike, so it is not retried.
Any other failure (timeout, reset, DNS) is tried 3 times, 10 s apart, and the error is printed. It
never holds uploads that are already released (K6FOD, 2026-12-15); `post` just does not release them.

Once both gateways accept the login, `verify` releases uploads still held by the install or by this
script. It leaves a hold someone set by hand (`smd sink off` or `fill` with another reason) alone.

If a gateway refuses the login:

- `post` does not release uploads, and holds them with `smd sink fill` if they were already
  released. `verify` fails and holds them the same way.
- Both print the account recipe and the public key to install:

  ```bash
  # as root on each gateway that refuses
  useradd -m -s /bin/false -G sftponly <SENDER>
  chown root:root /home/<SENDER>; chmod 755 /home/<SENDER>        # chroot needs a root-owned home
  install -d -o <SENDER> -g <SENDER> -m 700 /home/<SENDER>/.ssh
  install -d -o <SENDER> -g <SENDER> -m 755 /home/<SENDER>/uploads
  echo '<the printed key>' > /home/<SENDER>/.ssh/authorized_keys
  chown <SENDER>:<SENDER> /home/<SENDER>/.ssh/authorized_keys; chmod 600 /home/<SENDER>/.ssh/authorized_keys
  fail2ban-client banned <station public IP>    # then unbanip it in each jail that lists it
  ```

While uploads are held, Sigmond keeps WSPR spots for 24 hours but FT8 spots for only one hour,
so make the account promptly, then run `verify`, which releases the uploads.

`smd remote` cannot restore access on a converted station: there is no `sigmond-rac` there, and
the station's RAC is still WsprDaemon's tunnel, unless `rac` has moved it to Sigmond's.

## Station scripts that use hf.local

WsprDaemon's radiod publishes its status and control stream as `hf.local`. Sigmond's radiod names
it after its instance, `<instance>-status.local` (normally the host name), so after the conversion
nothing answers `hf.local`. `metadump` and `control` retry a name that doesn't resolve forever. A
cron job that polls it therefore never exits, and the runs pile up.

On VK5ARG (2026-11-15), the operator's 2-minute InfluxDB stats job left 520 stuck runs. They filled
12 GB of RAM and 4 GB of swap, and the out-of-memory killer then restarted radiod 60 times and the
recorders about 100 times.

`check` and `verify` search the station's home directories, crontabs and systemd units for
`hf.local`. They skip WsprDaemon's own trees, venvs, logs, backups, docs, C source and comment-only
lines.
- **Warned:** hits in a file that cron or systemd runs, or in the same directory as one (its helper
  or library). A function default that the cron line overrides is harmless, but it is listed so
  you can tell.
- **Listed as INFO:** everything else.

The fix is to repoint the script at the new name and wrap each cron run so a hang can't pile up:

```bash
exec flock -n /tmp/<job>.lock timeout -k 10 60 <command>
```

`timeout` kills the whole process group, `metadump` included, and `flock` skips a run while the
last one is still going.

## Moving RAC to Sigmond's tunnel

The conversion keeps the station's WsprDaemon RAC tunnel. If Sigmond's RAC tunnel
(`sigmond-rac-host@<gw>`) is set up later, both run side by side, on two RAC numbers. VK5ARG ran
RAC 137 (WD) and RAC 532 (Sigmond) that way until 2026-11-15. `rac` finishes the move:

1. **Dashboard login.** The gateway dashboard copies `ssh -p <port> <user>@<gw>` from the user that
   the tunnel's `-vm-ssh` proxy advertises. Sigmond's wizard defaults that user to `hamsci`, the
   account on a Proxmox appliance VM. A bare-metal station has no such account, so the copied
   command fails. If the advertised user is not an account on the station, `rac` sets it to the
   WsprDaemon user, keeps a backup of the frpc config, and restarts the tunnel. If you are logged in
   over that same tunnel, the restart is detached and your session drops: log in again the same way
   and rerun `rac`.
2. **Retire the WD tunnel.** `rac` checks which tunnel carries your ssh session. It refuses while
   you are on the WD tunnel, so it can never cut the session it runs in. Log in over Sigmond's
   tunnel (gateway port `35800 + RAC`, same user as before) and rerun. Once frpc reports the ssh
   proxy running and you are in over it, `rac` asks, then stops and disables `wd-remote-access`.
   It records what it disabled in the bundle (`rac-legacy-disabled.txt`).

`restore` re-enables and starts those units first, before it stops anything. It leaves Sigmond's
tunnel running and prints the command to stop it once you are back in over the WD one.

Since sigmond 5887f1a, the wizard keeps the login already in the station's frpc config, and otherwise picks the station's own user rather than `hamsci`, so a rerun no longer undoes this. Stations set up with an older wizard still need `rac`, and `verify` flags them.

## After the conversion

- Logs and markers are in the bundle: `~/wd-to-sigmond/bundle-*/{post,verify-*}.log`.
- `verify` also works on a station converted before this script existed (it then keeps no log).
- `restore --check` lists what a restore would stop, without stopping anything.
