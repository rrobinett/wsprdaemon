#!/bin/bash
# wd-to-sigmond.sh — move a WsprDaemon station to a bare-metal Sigmond install, and back.
#
# Receivers: a local RX888, KiwiSDRs, or both.  Computers: x86-64, and 64-bit ARM such as a Raspberry Pi with Kiwis.
#
# Generalized from the hand-made kit that converted KJ6MKI (RAC 84) on 2026-10-27/28
# (bundle.sh, handover.sh, pre-sigmond.sh, restore.sh), plus every problem that station's
# first `smd align`, first reboot and first week turned up (2026-11-11/12).
#
# Run ON THE STATION as the WsprDaemon user (passwordless sudo).  Never under sudo:
# smd refuses that.  Each phase refuses to run until the one before it has left its marker.
#
#   wd-to-sigmond.sh check                 read-only: is this station a candidate, and what will not carry over
#                                          (incl. station scripts and cron jobs that poll WD's radiod as hf.local)
#   wd-to-sigmond.sh bundle                capture the revert bundle (read-only for the running stack)
#   wd-to-sigmond.sh login                 get this station an SFTP upload login on gw1+gw2 (handover runs it first)
#   wd-to-sigmond.sh handover              stop + disable the WsprDaemon stack; the RX888 is then free
#   wd-to-sigmond.sh prep                  remove WD's host tuning so it cannot fight sigmond
#   wd-to-sigmond.sh install [opts]        clone + install sigmond, then `smd bringup` (no sigmond-rac)
#   wd-to-sigmond.sh post                  the fixes KJ6MKI needed after bring-up; stages kernel isolation,
#                                          applies sigmond's CPU clock policy, WD-only uploads, PSWS ids + key check,
#                                          carries the station's own radiod channels (HF APRS, SSTV...) into sigmond's conf;
#                                          releases uploads only once gw1+gw2 accept hs-uploader's SFTP login
#   wd-to-sigmond.sh reboot                reboot to activate isolcpus/nohz_full/rcu_nocbs
#   wd-to-sigmond.sh verify                after the reboot: isolation, IRQs, CPU clocks, services, spots,
#                                          grape-daily.timer, station radiod channels + ignored conf.d fragments,
#                                          hs-uploader key ownership, RAC dashboard login + double tunnels, scripts still
#                                          naming hf.local, and login-only tests
#                                          of the WD gateway SFTP account and the PSWS GRAPE key
#   wd-to-sigmond.sh rac                   once sigmond's RAC tunnel is set up: fix the ssh login it advertises to
#                                          the gateway dashboard, then (from a session over it) retire wd-remote-access
#   wd-to-sigmond.sh restore [--check]     put the station back on WsprDaemon from the bundle
#
# install options:
#   Each Kiwi that WSPR_SCHEDULE uses gets its own wspr-recorder instance (WSPR and FST4W; no FT8/FT4 on a Kiwi).
#   A station with only Kiwis gets no radiod and no bring-up profile.
#   --profile NAME     sigmond bring-up profile (default wd: radiod, ka9q-web, wspr-recorder, psk-recorder;
#                      hf-timestd is added only where wsprdaemon.conf recorded WWV)
#   --reporter ID      default: REPORTER_ID from wsprdaemon.conf
#   --grid LOCATOR     default: REPORTER_GRID from wsprdaemon.conf
#   --callsign CALL    default: the reporter id up to the first '/' or '-'
#   --yes              no prompts
#
# post options:
#   --manifest FILE    align to, and record, the release candidate FILE describes, not the newest blessed release.
#                      install clones sigmond main: against the blessed release every newer component is left as it
#                      is but reported as drift.
#
# Global options:  --bundle DIR (default: newest ~/wd-to-sigmond/bundle-*)   --dry-run   --yes
#
# Until `rac`, it never touches wd-remote-access@* (the RAC tunnel you arrive over), the WsprDaemon git
# tree, PostgreSQL or the desktop session.  sigmond-rac is never activated (SIGMOND_NO_RAC=1):
# installing it beside wd-remote-access could cut the only path in.  `rac` retires wd-remote-access
# only after sigmond's tunnel is proven, and restore brings it back.
#
# Full description: WD-TO-SIGMOND.md beside this script.

set -uo pipefail
shopt -s nullglob

declare -r WD_HOME=${WD_HOME:-$HOME/wsprdaemon}
declare -r WORK_ROOT=${WD_TO_SIGMOND_ROOT:-$HOME/wd-to-sigmond}
declare -r SIGMOND_BASE=/opt/git/sigmond
declare -r SMD=/usr/local/bin/smd
declare -r KEEP_RE='^wd-remote-access(@.*)?\.service$'
declare -r WD_MANAGER_AFFINITY=/etc/systemd/system.conf.d/radiod-cpu-affinity.conf     ### written by wd-cpu-apply.sh
declare -r SIGMOND_MANAGER_AFFINITY=/etc/systemd/system.conf.d/sigmond-cpu-affinity.conf
declare -r GRUB_ISOLATION=/etc/default/grub.d/sigmond-cpu-isolation.cfg

DRY_RUN=no
YES=no
BUNDLE=""
PROFILE=wd
REPORTER="" GRID="" CALLSIGN=""
MANIFEST=""
RC=0

### ---------------------------------------------------------------- helpers
log()  { echo "[$(date -u +%H:%M:%SZ)] $*" | tee -a "${LOG:-/dev/null}"; }
ok()   { log "  OK    $*"; }
warn() { log "  WARN  $*"; }
bad()  { log "  FAIL  $*"; RC=1; }
die()  { log "FATAL: $*"; exit 3; }
### smd refuses at once while another smd holds its lock (only one started by systemd waits).  Restarting radiod starts a
### hook that holds it for a minute or two while the recorders restart: on K9TRV-2 (2026-12-31) `install` restarted radiod
### for its description, and hamsci-physics, hf-timestd and station-web were then all refused.
declare -r SMD_LOCK=${SMD_LOCK:-/var/lib/sigmond/lifecycle.lock}
SMD_LOCK_WAIT_SECS=900
wait_smd_lock() {
    [[ -e ${SMD_LOCK} ]] || return 0
    sudo -n flock -n "${SMD_LOCK}" true && return 0
    log "another smd is at work: waiting for it, up to ${SMD_LOCK_WAIT_SECS} s"
    sudo -n flock -w "${SMD_LOCK_WAIT_SECS}" "${SMD_LOCK}" true || warn "smd's lock is still held after ${SMD_LOCK_WAIT_SECS} s: ${SMD_LOCK}"
}
run()  {
    log "+ $*"
    [[ ${DRY_RUN} == yes ]] && return 0
    [[ -n ${SMD:-} && $* == *"${SMD}"* ]] && wait_smd_lock
    "$@" 2>&1 | tee -a "${LOG:-/dev/null}"
    return "${PIPESTATUS[0]}"
}
confirm() {
    [[ ${YES} == yes || ${DRY_RUN} == yes ]] && return 0
    local reply
    read -r -p "$* [y/N] " reply
    [[ ${reply} == [yY]* ]]
}
strip_ansi() { sed 's/\x1b\[[0-9;]*m//g'; }

newest_bundle() { ls -d "${WORK_ROOT}"/bundle-* 2>/dev/null | sort | tail -1; }

need_bundle() {
    [[ -n ${BUNDLE} ]] || BUNDLE=$(newest_bundle)
    [[ -d ${BUNDLE} ]] || die "no bundle dir (run: $0 bundle)"
    ( cd "${BUNDLE}" && sudo -n sha256sum -c --quiet SHA256SUMS ) || die "bundle checksum mismatch in ${BUNDLE}"
}
need_marker() {   ### $1 = marker prefix that the previous phase leaves in the bundle
    ls "${BUNDLE}/$1"-* >/dev/null 2>&1 || die "no $1 marker in ${BUNDLE}: run the earlier phase first"
}
mark() { [[ ${DRY_RUN} == yes ]] || touch "${BUNDLE}/$1-$(date -u +%Y%m%dT%H%M%SZ)"; }

ncpus() { nproc --all; }
all_cpus() { echo "0-$(( $(ncpus) - 1 ))"; }

### Expand "0-3,8,10-11" (or space separated) to one CPU number per line
expand_cpus() {
    local tok
    for tok in ${1//,/ }; do
        if [[ ${tok} == *-* ]]; then seq "${tok%-*}" "${tok#*-}"; else echo "${tok}"; fi
    done
}
### Collapse CPU numbers on stdin to "0-3,8,10-11"
collapse_cpus() {
    sort -n -u | awk 'NR==1{s=p=$1;next} $1==p+1{p=$1;next} {printf "%s%s,", s, (s==p?"":"-"p); s=p=$1} END{if(NR) printf "%s%s\n", s, (s==p?"":"-"p)}'
}

### radiod's CPUs = union of AllowedCPUs over every sigmond radiod drop-in
radiod_cpus() {
    local f c out=""
    for f in /etc/systemd/system/radiod@*.service.d/*.conf; do
        c=$(sed -n 's/^AllowedCPUs=\(.\+\)$/\1/p' "${f}" | tail -1)
        [[ -n ${c} ]] && out+=" ${c// /,}"
    done
    [[ -n ${out} ]] && expand_cpus "${out// /,}" | collapse_cpus
}
other_cpus() {
    local r; r=$(radiod_cpus)
    [[ -n ${r} ]] || return 1
    comm -23 <(seq 0 $(( $(ncpus) - 1 )) | sort) <(expand_cpus "${r}" | sort) | collapse_cpus
}

wd_conf_value() {  ### $1 = variable name in wsprdaemon.conf (simple NAME="value" lines only)
    ### the last literal value: a template line such as REPORTER_GRID="${REPORTER_GRID-<NOT_DEFINED>}" (WWV-2) is not one
    sed -n "s/^[[:space:]]*$1=[\"']\{0,1\}\([^\"' #]*\).*/\1/p" "${WD_HOME}/wsprdaemon.conf" 2>/dev/null | grep -v '^\$' | tail -1
}
wd_upload_logins() {   ### the account(s) WD's own uploads log in to gw1/gw2 as, one per line, from wsprdaemon.conf
    grep -E '^[[:space:]]*(declare[[:space:]]+)?WD_SERVER_USER(_LIST)?=' "${WD_HOME}/wsprdaemon.conf" 2>/dev/null \
        | sed 's/)[^)]*$//; s/[[:space:]]#.*//' | grep -oE '[A-Za-z0-9._-]+@' | tr -d @ | sort -u
}
wd_receiver_field() {   ### $1 = 3 (reporter) or 4 (grid) of the first uncommented RECEIVER_LIST entry, preferring a KA9Q_ receiver
    ### Many confs set neither REPORTER_ID nor REPORTER_GRID: the call and grid live only in RECEIVER_LIST
    ### (N6GN4, 2026-12-06: "KA9Q_4  n4-wspr-pcm.local  N6GN4  DN70ll  NULL").
    awk -v f="$1" '
        /^[[:space:]]*(declare[[:space:]]+)?RECEIVER_LIST=\(/ { inlist=1; next }
        inlist && /^[[:space:]]*\)/ { exit }
        inlist && /^[[:space:]]*"/ {
            line=$0; sub(/^[[:space:]]*"/, "", line); sub(/".*/, "", line)
            n=split(line, a, /[[:space:]]+/)
            if (n < 4) next
            if (first == "") first=a[f]
            if (a[1] ~ /^KA9Q_/ && ka9q == "") ka9q=a[f]
        }
        END { print (ka9q != "" ? ka9q : first) }' "${WD_HOME}/wsprdaemon.conf" 2>/dev/null
}
wd_reporter_id() {   ### REPORTER_ID, else WSPRNET_REPORTER_ID (the name most confs use), else the RECEIVER_LIST call
    local r; r=$(wd_conf_value REPORTER_ID); [[ -n ${r} ]] || r=$(wd_conf_value WSPRNET_REPORTER_ID)
    [[ -n ${r} ]] || r=$(wd_receiver_field 3); echo "${r}"
}
wd_reporter_grid() {   ### REPORTER_GRID, else the RECEIVER_LIST grid
    local g; g=$(wd_conf_value REPORTER_GRID); [[ -n ${g} ]] || g=$(wd_receiver_field 4); echo "${g}"
}

### ---------------------------------------------------------------- KiwiSDRs
### Sigmond's wspr-recorder records WSPR and FST4W from a Kiwi ([[source]] kiwisdr = "host:port"), one audio channel per
### band, and the bands are fixed.  Its receiver list and `smd admin instance enable` know only radiod, so the instance
### files are written here, as they were by hand for KPH3.
declare -r WSPR_ETC=${WSPR_ETC:-/etc/wspr-recorder}
wd_conf_arrays() {   ### RECEIVER_LIST ('R') and WSPR_SCHEDULE ('S') entries, NUL-ended.  Sourced as WD does: schedules are often built from other arrays
    env -i HOME="${HOME}" USER="$(id -un)" PATH="${PATH}" bash -c '
        source "$1" >/dev/null 2>&1 </dev/null
        for e in "${RECEIVER_LIST[@]}"; do printf "R%s\0" "$e"; done
        for e in "${WSPR_SCHEDULE[@]}"; do printf "S%s\0" "$e"; done
        for e in "${KIWI_AGC_LIST[@]}"; do printf "A%s\0" "$e"; done' _ "${WD_HOME}/wsprdaemon.conf"
}
### kiwi_tool kinds           prints "kiwi" and/or "ka9q": the receivers WSPR_SCHEDULE uses
### kiwi_tool plan REPORTER   what carries over, one "LEVEL<tab>text" line each; never a password
### kiwi_tool write REPORTER DIR MEM_MB   writes KEY.toml and KEY.env per Kiwi into DIR, and prints the KEYs
kiwi_tool() { wd_conf_arrays | python3 -I -c "${KIWI_PY}" "$@"; }
KIWI_PY=$(cat <<'PY'
import json, os, re, sys
BANDS = {'2200': 136000, '630': 474200, '160': 1836600, '80': 3568600, '80eu': 3592600, '60': 5287200, '60eu': 5364700,
         '40': 7038600, '30': 10138700, '22': 13553900, '20': 14095600, '17': 18104600, '15': 21094600, '12': 24924600,
         '10': 28124600}                       # a Kiwi tunes 0-30 MHz
MODES = ['W2', 'F2', 'F5', 'F15', 'F30', 'W15']
rx, sched, agc, notes = {}, [], set(), []
for item in sys.stdin.buffer.read().decode('utf-8', 'replace').split('\0'):
    f = item[1:].split()
    if item[:1] == 'R' and len(f) >= 4:
        rx[f[0]] = {'name': f[0], 'addr': f[1], 'call': f[2].upper(), 'grid': f[3],
                    'pw': '' if len(f) < 5 or f[4] == 'NULL' else f[4], 'adj': f[5] if len(f) > 5 else ''}
    elif item[:1] == 'S' and len(f) >= 2:
        sched.append((f[0], f[1:]))
    elif item[:1] == 'A' and f:
        agc.add(f[0])

def real(name, seen=()):                       # a MERG_ receiver stands for the receivers in its address field
    if not name.startswith('MERG'):
        return [name]
    if name in seen or name not in rx:
        return []
    return [r for m in rx[name]['addr'].split(',') for r in real(m, seen + (name,))]

def minute(t):                                 # sunrise and sunset are near enough at 06:00 and 18:00 to rank bands
    m = re.fullmatch(r'(sunrise|sunset)?([+-])?(?:(\d{1,2}):(\d\d))?', t)
    if not m:
        return 0
    off = int(m[3] or 0) * 60 + int(m[4] or 0)
    return ({'sunrise': 360, 'sunset': 1080}.get(m[1], 0) + (-off if m[2] == '-' else off)) % 1440

used = {r for _, jobs in sched for j in jobs for r in real(j.split(',')[0])}
if sys.argv[1] == 'kinds':
    if any(r.startswith('KIWI_') for r in used): print('kiwi')
    if any(r.startswith('KA9Q_') for r in used): print('ka9q')
    sys.exit(0)

sched.sort(key=lambda e: minute(e[0]))
starts = [minute(t) for t, _ in sched]
kiwis = {}                                     # (address, call) -> Kiwi: two names for one Kiwi and call are one reporter
for name, r in rx.items():
    if not name.startswith('KIWI_'):
        continue
    if name not in used:
        notes.append(('INFO', f"{name} is not in WSPR_SCHEDULE: left out"))
        continue
    addr = r['addr'] if ':' in r['addr'] else r['addr'] + ':8073'
    k = kiwis.setdefault((addr, r['call']), dict(r, addr=addr, names=[], time={}, modes={}, limit=0))
    k['names'].append(name)
for k in kiwis.values():
    other, high, lost = set(), set(), set()
    for i, (_, jobs) in enumerate(sched):
        length = ((starts[(i + 1) % len(sched)] - starts[i]) % 1440 or 1440) if len(sched) > 1 else 1440
        now = set()
        for j in jobs:
            f = j.split(',')
            if len(f) < 2 or not set(real(f[0])) & set(k['names']):
                continue
            band, modes = f[1], (f[2].split(':') if len(f) > 2 and f[2] else ['W2'])
            now.add(band)
            if band not in BANDS:
                (high if re.fullmatch(r'\d+', band) else other).add(band)
                continue
            keep = [m for m in modes if m in MODES]
            lost |= set(modes) - set(keep)
            if keep:
                k['modes'].setdefault(band, set()).update(keep)
        for band in now & set(k['modes']):
            k['time'][band] = k['time'].get(band, 0) + length
        k['limit'] = max(k['limit'], len(now))
    label = '+'.join(k['names'])
    rank = sorted(k['modes'], key=lambda b: (-k['time'].get(b, 0), list(BANDS).index(b)))
    k['bands'] = sorted(rank[:k['limit']], key=list(BANDS).index)
    dropped = rank[k['limit']:]
    if dropped:
        notes.append(('WARN', f"{label} changes bands by time of day, which sigmond cannot do on a Kiwi yet: it keeps the "
                              f"{k['limit']} bands WD used longest (all day) and drops {' '.join(dropped)}"))
    elif len(sched) > 1 and any(k['time'][b] < 1440 for b in k['bands']):
        notes.append(('INFO', f"{label}: every band now runs all day; WD ran some of them for part of it"))
    if other: notes.append(('WARN', f"{label}: {' '.join(sorted(other))} stop with WD: sigmond records only WSPR and FST4W from a Kiwi"))
    if high:  notes.append(('WARN', f"{label}: the bands {' '.join(sorted(high, key=int))} m are outside a Kiwi's 0-30 MHz and are dropped"))
    if lost:  notes.append(('WARN', f"{label}: modes {' '.join(sorted(lost))} are not ones sigmond decodes: dropped"))
    if set(k['names']) & agc:
        notes.append(('WARN', f"{label} has Kiwi AGC settings (KIWI_AGC_LIST): sigmond records with WD's usual fixed 60 dB gain instead"))
    k['offset'] = None
    if k['adj']:
        m = re.fullmatch(r'DEFAULT:([+-]?\d+(?:\.\d+)?)', k['adj'])
        if m: k['offset'] = float(m[1])
        else: notes.append(('WARN', f"{label}: the per-band noise adjustments in RECEIVER_LIST do not carry over; its noise levels are reported unadjusted"))
kiwis = [k for k in kiwis.values() if k['bands']]

key = lambda c: c.replace('/', '-').replace('=', '-')
main = (sys.argv[2] if len(sys.argv) > 2 else '').upper()
### the RX888's recorder runs as the station's reporter, so no Kiwi can have that name as well
taken = {key(main)} if any(r.startswith('KA9Q_') for r in used) and main else set()
count = {}
for k in kiwis:
    call = k['call']; n = count[call] = count.get(call, 0) + 1
    k['id'] = call
    while key(k['id']) in taken or (n > 1 and k['id'] == call):
        k['id'] = f"{call}{'-' if '/' in call else '/'}K{n}"; n += 1
    taken.add(key(k['id']))
    k['key'] = key(k['id'])
    if not re.fullmatch(r'[A-Z0-9][A-Z0-9-]*[A-Z0-9]', k['key']):
        notes.append(('FAIL', f"{'+'.join(k['names'])}: '{k['id']}' cannot be a sigmond reporter name (letters, digits, / and - only)"))
    if k['id'] != call:
        notes.append(('WARN', f"{'+'.join(k['names'])} will report as {k['id']}, a new name on wsprnet.org: {call} is taken by another "
                              "receiver here, and sigmond needs a name for each"))

if sys.argv[1] == 'plan':
    for k in kiwis:
        bands = ' '.join(f"{b}({':'.join(m for m in MODES if m in k['modes'][b])})" for b in k['bands'])
        print(f"OK\t{'+'.join(k['names'])} at {k['addr']} -> reporter {k['id']}, {k['grid']}, Kiwi channels {len(k['bands'])}: {bands}")
    if not kiwis: print('FAIL\tno Kiwi in WSPR_SCHEDULE has a WSPR band')
    for level, text in notes: print(f'{level}\t{text}')
    sys.exit(0)

if any(level == 'FAIL' for level, _ in notes): sys.exit(1)
out, mem = sys.argv[3], int(sys.argv[4])
q = lambda v: json.dumps(v, ensure_ascii=False)          # a JSON string is a valid TOML basic string
os.umask(0o077)
for k in kiwis:
    t = ['# Written by wd-to-sigmond.sh from wsprdaemon.conf (' + '+'.join(k['names']) + ').',
         '# A KiwiSDR has no place in site-profile.toml [[receiver]] yet, so edit it here, then:',
         f"#   sudo systemctl restart wspr-recorder@{k['key']}",
         '[instance]', f"reporter_id = {q(k['id'].replace('/', '='))}", 'sources = []', '',
         '[recorder]', 'output_dir = "/dev/shm/wspr-recorder"', 'sample_format = "int16"', 'max_file_age_minutes = 35',
         'max_files_per_band = 35', f"status_file = {q('status-' + k['key'] + '.json')}",
         f"ipc_socket = {q('/run/wspr-recorder/control-' + k['key'] + '.sock')}", '',
         '[timing]', 'authority = "auto"', '',
         '[channel_defaults]', 'sample_rate = 12000', 'mode = "usb"', 'agc = false', 'gain = 0.0', 'low = 1300', 'high = 1700', '',
         '[[source]]', f"kiwisdr = {q(k['addr'])}", f"channels = {len(k['bands'])}", f"password = {q(k['pw'])}",
         f"label = {q('+'.join(k['names']))}"]
    if k['offset'] is not None: t.append(f"noise_offset_db = {k['offset']}")
    for b in k['bands']:
        t += ['', '[[band]]', f'frequency = "{BANDS[b]}"', f"modes = {q([m for m in MODES if m in k['modes'][b]])}"]
    open(os.path.join(out, k['key'] + '.toml'), 'w').write('\n'.join(t) + '\n')
    e = ['# Written by wd-to-sigmond.sh', 'WD_DECODE_VIA_DB=1', f"WD_RECEIVER_CALL={k['id']}", f"WD_RECEIVER_GRID={k['grid']}",
         'WSPR_USE_HS_UPLOADER=0']
    if mem < 1000:
        e += ['# under 1 GB of memory: one long decode and one jt9 at a time, and smaller audio buffers',
              'WSPR_DECODE_LONG_MIN_PERIOD=300', 'WSPR_JT9_MAX_CONCURRENT=1', 'WSPR_RING_HEADROOM_SECONDS=240']
    open(os.path.join(out, k['key'] + '.env'), 'w').write('\n'.join(e) + '\n')
    print(k['key'])
PY
)
wd_uses_kiwi() { kiwi_tool kinds 2>/dev/null | grep -qx kiwi; }
wd_uses_ka9q() { kiwi_tool kinds 2>/dev/null | grep -qx ka9q; }
wd_kiwi_only() { wd_uses_kiwi && ! wd_uses_ka9q; }
mem_mb() { awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo; }

kiwi_instances() {   ### the sigmond side: wspr-recorder instances that record from a Kiwi, one key per line
    local f
    for f in $(sudo -n sh -c "grep -lE '^[[:space:]]*kiwisdr[[:space:]]*=' ${WSPR_ETC}/*.toml" 2>/dev/null); do
        f=${f##*/}; [[ ${f} == config.toml ]] || echo "${f%.toml}"      ### install_kiwi_only makes config.toml a link to one of them
    done
}
kiwi_only_station() {   ### sigmond records from Kiwis and has no radiod of its own
    local confs=(/etc/radio/radiod@*.conf)
    [[ ${#confs[@]} == 0 && -n $(kiwi_instances) ]]
}

check_kiwis() {   ### check: what each Kiwi becomes, and whether it answers
    local level text addr
    while IFS=$'\t' read -r level text; do
        case ${level} in
            OK) ok "${text}" ;; WARN) warn "${text}" ;; FAIL) bad "${text}" ;; *) log "  INFO  ${text}" ;;
        esac
        [[ ${level} == OK ]] || continue
        addr=$(sed -E 's/^.* at ([^ ]+) -> reporter .*/\1/' <<< "${text}")
        curl -fsS -m 8 -o /dev/null "http://${addr}/status" 2>/dev/null || warn "the Kiwi at ${addr} does not answer http://${addr}/status"
    done < <(kiwi_tool plan "${REPORTER:-$(wd_reporter_id)}" || printf 'FAIL\tcannot read the Kiwis from wsprdaemon.conf\n')
    ### wspr-recorder times a Kiwi's audio by this computer's clock
    [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]] && ok "the clock is synchronized: sigmond times Kiwi audio by it" \
        || warn "this computer's clock is not synchronized: sigmond times Kiwi audio by it, so set up NTP (chrony) first"
}

install_kiwi_instances() {   ### one wspr-recorder instance per Kiwi; an instance that is already there is kept
    local tmp key keys
    tmp=$(mktemp -d "${BUNDLE}/kiwi.XXXXXX") || die "cannot make a directory in ${BUNDLE}"      ### 0700: the files hold Kiwi passwords
    keys=$(kiwi_tool write "${REPORTER}" "${tmp}" "$(mem_mb)") || { rm -rf "${tmp}"; die "cannot make the Kiwi configuration from wsprdaemon.conf: run '$0 check'"; }
    run sudo -n install -d -m 755 "${WSPR_ETC}/env"
    for key in ${keys}; do
        if sudo -n test -e "${WSPR_ETC}/${key}.toml"; then
            log "${WSPR_ETC}/${key}.toml already exists: kept"
        else
            run sudo -n install -m 640 -o wsprrec -g sigmond "${tmp}/${key}.toml" "${WSPR_ETC}/${key}.toml" || die "cannot write ${WSPR_ETC}/${key}.toml"
            run sudo -n install -m 644 -o root -g sigmond "${tmp}/${key}.env" "${WSPR_ETC}/env/${key}.env" || die "cannot write ${WSPR_ETC}/env/${key}.env"
        fi
        ### not `smd admin instance enable`: it refuses a config with no radiod source
        run sudo -n systemctl enable --now "wspr-recorder@${key}.service" || warn "wspr-recorder@${key} did not start: journalctl -u wspr-recorder@${key}"
    done
    rm -rf "${tmp}"
}

### The name hs-uploader logs in to the gateways as is the first recorder instance's in sort order, unless the station
### has an uploader_call.  With a recorder per Kiwi that could be any of them, so name it: handover tested this one.
seed_station() {   ### reporter id + upload name into coordination.toml, which `smd config identity` has no options for
    log "+ coordination.toml [station]: reporter_id = uploader_call = ${REPORTER}"
    [[ ${DRY_RUN} == yes ]] && return 0
    sudo -n python3 -I - "${SIGMOND_BASE}/sigmond/lib" "${REPORTER}" <<'PY' 2>&1 | tee -a "${LOG}"
import sys
sys.path.insert(0, sys.argv[1])
from sigmond.coordination import load_coordination, render_env, write_station_identity
from sigmond.paths import COORDINATION_ENV, COORDINATION_PATH
write_station_identity(reporter_id=sys.argv[2])
if not load_coordination().station.uploader_call:
    text = COORDINATION_PATH.read_text()
    COORDINATION_PATH.write_text(text.replace('[station]\n', '[station]\nuploader_call = "%s"\n' % sys.argv[2], 1))
assert load_coordination().station.uploader_call, 'uploader_call did not take'
COORDINATION_ENV.write_text(render_env(load_coordination()))
PY
    return "${PIPESTATUS[0]}"
}

### Sigmond compiles its decoders with one job per CPU but one, and one C++ job took 600 MB: on a 1 GB, 4-CPU machine
### without swap the kernel killed the compiler (2027-01-01).  A file, not a partition, and only while building.
declare -r BUILD_SWAP=${BUILD_SWAP:-/var/tmp/wd-to-sigmond.swap}
add_build_swap() {
    local have; have=$(awk '/^(MemAvailable|SwapFree):/{t+=$2} END{print int(t/1024)}' "${MEMINFO:-/proc/meminfo}")
    [[ ${have} -ge 3000 ]] && return 0
    log "${have} MB of memory and swap free: adding 2 GB of swap while the decoders build (${BUILD_SWAP})"
    remove_build_swap
    trap remove_build_swap EXIT
    { run sudo -n fallocate -l 2G "${BUILD_SWAP}" && run sudo -n chmod 600 "${BUILD_SWAP}" && run sudo -n mkswap -q "${BUILD_SWAP}" \
        && run sudo -n swapon "${BUILD_SWAP}"; } || { remove_build_swap; warn "no extra swap: if the build fails, free some memory and run install again"; }
}
remove_build_swap() {
    [[ -e ${BUILD_SWAP} ]] || return 0
    sudo -n swapoff "${BUILD_SWAP}" 2>/dev/null; sudo -n rm -f "${BUILD_SWAP}"
}

install_kiwi_only() {   ### what `smd bringup` does, for a station it has no profile for: no radiod, no SDR on USB
    local py="import sys; sys.path.insert(0, '${SIGMOND_BASE}/sigmond/lib'); from sigmond.bringup import provision_sink_main; sys.exit(provision_sink_main())"
    log "## only Kiwis here: wspr-recorder and hs-uploader, no radiod"
    run sg sigmond -c "${SMD} config identity --call ${CALLSIGN} --grid ${GRID}" || die "smd config identity failed: read ${LOG}"
    seed_station || die "cannot write the station's reporter id: read ${LOG}"
    ### before any writer starts, or the store is created without the group's write permission (sigmond#42)
    run sudo -n python3 -I -c "${py}" || die "cannot make sigmond's spot store: read ${LOG}"
    run sudo -n install -d -m 2775 -o root -g sigmond /var/lib/hs-uploader
    ### --yes: wspr-recorder asks for ka9q-radio, which a Kiwi does not need
    log "the decoders are built on this computer: minutes on a PC, up to an hour or more on a small Raspberry Pi"
    add_build_swap
    run sg sigmond -c "SIGMOND_NO_RAC=1 ${SMD} install wspr-recorder --yes" || die "wspr-recorder did not install: read ${LOG}; rerun is safe"
    run sg sigmond -c "SIGMOND_NO_RAC=1 ${SMD} install hs-uploader --yes" || die "hs-uploader did not install: read ${LOG}; rerun is safe"
    remove_build_swap
    install_kiwi_instances
    ### the recorder's shared config.toml stays a template here, and smd status reports its radiod placeholder as an error
    ### for ever.  Nothing records from it, so let it name the first Kiwi's.
    local shared=${WSPR_ETC}/config.toml first
    first=$(kiwi_instances | head -1)
    if [[ -n ${first} ]] && sudo -n grep -qs '^status *= *"<configure-via-config-init>"' "${shared}"; then
        run sudo -n mv "${shared}" "${shared}.template"
        run sudo -n ln -s "${first}.toml" "${shared}"
    fi
    ### as bring-up does on a first install: nothing leaves the station until post has checked the gateways
    sudo -n grep -qs '^\[uploads\]' /etc/sigmond/coordination.toml \
        || run sg sigmond -c "${SMD} config uploads disable --reason 'first install from the repos: held until checks pass'"
    run sg sigmond -c "${SMD} admin uploader manifest --write --enable" || die "no uploader manifest: read ${LOG}"
    run sudo -n systemctl reset-failed hs-uploader.service
}

verify_kiwis() {   ### each Kiwi recorder runs, and the Kiwi gives it its channels
    local key line got want
    for key in $(kiwi_instances); do
        systemctl is-active -q "wspr-recorder@${key}" && ok "wspr-recorder@${key} active" || { bad "wspr-recorder@${key} $(systemctl is-active "wspr-recorder@${key}")"; continue; }
        line=$(sudo -n journalctl -u "wspr-recorder@${key}" --since -6min --no-pager -o cat | grep -oE '[0-9]+ of [0-9]+ channels obtained' | tail -1)
        read -r got _ want _ <<< "${line}"
        if [[ -z ${line} ]]; then warn "${key}: no Kiwi channel count in the last 6 minutes (wait one 2-minute cycle after boot)"
        elif [[ ${got} == "${want}" ]]; then ok "${key}: the Kiwi gives all ${want} channels"
        elif [[ ${got} == 0 ]]; then bad "${key}: the Kiwi gives none of ${want} channels: journalctl -u wspr-recorder@${key}"
        else warn "${key}: the Kiwi gives ${got} of ${want} channels: listeners may hold the rest, or its admin page limits API connections"
        fi
    done
}

wd_recorded_wwv() {   ### an uncommented WWV/WWVB band in any WSPR_SCHEDULE line
    grep -vE '^[[:space:]]*#' "${WD_HOME}/wsprdaemon.conf" 2>/dev/null | grep -qE ',(WWVB|WWV_[0-9_]+),'
}

### hf-timestd writes ~46 GB of raw WWV/WWVH IQ a day (K6FOD 2026-12-15: 6 channels, f16) to /var/lib/timestd/raw_buffer.
### Since v3.96 only sigmond's storage ledger prunes it: from 85% full, and never today's or yesterday's day, so up to
### ~92 GB can be undeletable.  Philip Gladstone's disk filled in two days (groups.io wsprdaemon #6690, 2026-12-15).
WWV_WANT_GB=150
check_wwv_space() {   ### room for hf-timestd's raw IQ, counting what raw_buffer already holds
    local dir=/var/lib/timestd/raw_buffer held=0 avail mnt
    [[ -d ${dir} ]] && held=$(sudo -n du -s -BG "${dir}" 2>/dev/null | tr -dc '0-9 \t' | awk '{print $1+0}')
    while [[ ! -d ${dir} ]]; do dir=$(dirname "${dir}"); done
    read -r avail mnt < <(df -BG --output=avail,target "${dir}" | tail -1)
    avail=${avail//[^0-9]/}
    if [[ -z ${avail} ]]; then
        warn "cannot read the free space for hf-timestd's raw WWV IQ (${dir})"
    elif [[ $((avail + ${held:-0})) -ge ${WWV_WANT_GB} ]]; then
        ok "$((avail + ${held:-0})) GB on ${mnt} for hf-timestd's raw WWV IQ"
    else
        warn "only $((avail + ${held:-0})) GB on ${mnt} for hf-timestd's raw WWV IQ: want ${WWV_WANT_GB}+. It writes ~46 GB/day and the last two days are never pruned, so this disk can fill. Free space, or mount a bigger drive at /var/lib/timestd"
    fi
}
check_wwv_pruning() {   ### verify: something really prunes raw_buffer
    systemctl is-enabled -q timestd-core-recorder.service 2>/dev/null || return 0
    check_wwv_space
    ### hf-timestd before v3.96 prunes its own data
    systemctl is-active -q timestd-prune.timer && { ok "timestd-prune.timer prunes hf-timestd's data"; return 0; }
    systemctl is-active -q sigmond-storage.timer \
        || { bad "sigmond-storage.timer inactive: nothing prunes raw_buffer and the disk will fill (sudo systemctl enable --now sigmond-storage.timer)"; return 0; }
    local state
    state=$(python3 - <<'EOF' 2>/dev/null
import datetime as dt, json
d = json.load(open("/run/sigmond/storage-status.json"))
made = dt.datetime.strptime(d["generated_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
age = (dt.datetime.now(dt.timezone.utc) - made).total_seconds()
managed = any(c.get("client") == "hf-timestd" and c.get("managed") is True for c in d["clients"])
print("stale" if age > 900 else "managed" if managed else "unmanaged")
EOF
)
    case ${state} in
        managed)   ok "sigmond's storage ledger prunes hf-timestd's raw IQ" ;;
        unmanaged) bad "sigmond's storage ledger does not manage hf-timestd: nothing prunes raw_buffer (smd storage status)" ;;
        stale)     bad "sigmond's storage ledger has not run for 15 minutes: nothing prunes raw_buffer (journalctl -u sigmond-storage)" ;;
        *)         bad "no readable storage ledger status: is raw_buffer pruned? It runs every 2 minutes; if the host just booted, verify again (smd storage status)" ;;
    esac
}

### PSWS: the key the GRAPE upload pipeline will really use, and a login-only test with exactly that key.
### A converted station keeps id_rsa_wsprdaemon as hs-uploader's [identity] key (the WD gateways know it), while
### PSWS knows only the key registered at its portal (KJ6MKI: id_ed25519_host; id_rsa_wsprdaemon is REFUSED).
### Since sigmond 74b62a7 the render gives grape-psws its own ssh_key_file = id_ed25519_host and `smd psws verify`
### tests that same key.  This stays as an independent check of the key the pipeline really carries
### (IdentitiesOnly: no fallback to another key), in case a hand-placed pipelines.d drop-in overrides the render.
psws_station_id() {
    sudo -n "$(py311)" -c 'import tomllib,sys; d=tomllib.load(open("/etc/sigmond/site-profile.toml","rb")).get("psws",{}); print(d.get("station_id","") if d.get("enabled") else "")' 2>/dev/null
}
grape_upload_key() {   ### prints the ssh key grape-psws will use, or nothing when no grape-psws pipeline exists
    sudo -n "$(py311)" - <<'EOF' 2>/dev/null
import glob, tomllib
main = "/etc/hs-uploader/pipelines.toml"
try:
    m = tomllib.load(open(main, "rb"))
except OSError:
    m = {}
ident = m.get("identity", {}).get("ssh_key_file", "/etc/hs-uploader/keys/id_ed25519_host")
for f in [main] + sorted(glob.glob("/etc/hs-uploader/pipelines.d/*.toml")):
    try:
        d = tomllib.load(open(f, "rb"))
    except (OSError, tomllib.TOMLDecodeError):
        continue
    for p in d.get("pipeline", []):
        t = p.get("transport", {})
        if t.get("type") == "psws_dataset":
            print(t.get("ssh_key_file") or ident)
            raise SystemExit
EOF
}
check_psws_key() {   ### $1 = report level for a refused key: bad (verify) or warn (post, before the operator registers it)
    local level=${1:-bad} sid key
    sid=$(psws_station_id)
    [[ -n ${sid} ]] || { log "PSWS not enabled in /etc/sigmond/site-profile.toml: no GRAPE upload to check"; return 0; }
    key=$(grape_upload_key)
    [[ -n ${key} ]] || { ${level} "PSWS ${sid} enabled but hs-uploader has no grape-psws pipeline (pipelines.toml or pipelines.d)"; return 0; }
    sudo -n test -f "${key}" || { ${level} "grape-psws key ${key} does not exist"; return 0; }
    if echo bye | sudo -n -u hsupload sftp -q -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=20 \
            -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
            -i "${key}" "${sid}@pswsnetwork.eng.ua.edu" >/dev/null 2>&1; then
        ok "PSWS login as ${sid} with grape-psws's own key ${key##*/} (login only, nothing uploaded)"
    else
        ${level} "PSWS refuses ${sid} with grape-psws's key ${key}: register this public key at https://pswsnetwork.eng.ua.edu/ (station ${sid}):"
        sudo -n cat "${key}.pub" 2>/dev/null | tee -a "${LOG:-/dev/null}"
    fi
}

### WD gateways: hs-uploader's wsprdaemon_tar pipeline logs in to gw1/gw2 over SFTP.  The login name is the
### transport's sftp_user, else [identity] call with '/' made '_' (hs-uploader WsprdaemonTarSftp._sftp_user).
### It is NOT the transport's 'sender', which only names the tars: N1DQ-1 (2026-12-07) had its account made
### as N1DQ_1 from 'sender', the login test here passed on that account, and every real upload was refused.
### VK5ARG (2026-11-14/15) broke two ways, and both stayed silent for hours:
###  - The login had no SFTP account on the gateways.  WD <= 3.3 stations uploaded by FTP (noisegraphs) and
###    never needed one.  Each failed upload is an sshd "Invalid user <login>", and the gateways' fail2ban jail
###    sshd-invalidusers bans the station's IP after 5 of them in 24 h, for 10 years, on ALL ports.  That ban also
###    refuses frpc on 35735, so the RAC tunnel you are working through dies with the uploads.
###  - The key hs-uploader uses was owned by wsprdaemon (mode 600) while hs-uploader runs as hsupload:
###    'Load key "/etc/hs-uploader/keys/id_ed25519": Permission denied'.
### Every REFUSED login below costs one fail2ban strike per gateway when the account is missing, so a refusal is
### never retried, and post holds uploads (smd sink fill) rather than release them into a ban.
### K6FOD (2026-12-15): verify reported a gw2 login failure and held a working station's uploads, while gw2's log
### shows no refused key.  Any sftp failure counted as a refusal, and -q hid the reason.  So: only sshd's own
### "Permission denied (...)" is a refusal.  Anything else (timeout, reset, DNS) is retried, its error is shown,
### and it never changes the station's upload switch.
uploader_user() {
    local u; u=$(systemctl show -p User --value hs-uploader.service 2>/dev/null)
    echo "${u:-hsupload}"
}
py311() {   ### a python with tomllib (3.11+): python3.11 on Ubuntu 22.04, python3 (3.13) on Debian 13 (WWV-2)
    local p; for p in python3.11 python3; do
        command -v "${p}" >/dev/null && "${p}" -c 'import tomllib' 2>/dev/null && { echo "${p}"; return; }
    done; echo python3
}
wd_tar_uploads() {   ### one line per wsprdaemon_tar transport: "<key> <sftp login> <server> [<server>...]"
    sudo -n "$(py311)" - <<'EOF' 2>/dev/null
import glob, tomllib
main = "/etc/hs-uploader/pipelines.toml"
try:
    m = tomllib.load(open(main, "rb"))
except OSError:
    m = {}
idn = m.get("identity", {})
ident = idn.get("ssh_key_file", "/etc/hs-uploader/keys/id_ed25519")
for f in [main] + sorted(glob.glob("/etc/hs-uploader/pipelines.d/*.toml")):
    try:
        d = tomllib.load(open(f, "rb"))
    except (OSError, tomllib.TOMLDecodeError):
        continue
    for p in d.get("pipeline", []):
        t = p.get("transport", {})
        if t.get("type") == "wsprdaemon_tar":
            # the name hs-uploader logs in with (WsprdaemonTarSftp._sftp_user), never t["sender"]
            call = idn.get("call", "")
            login = t.get("sftp_user") or (call.replace("/", "_") if call else "wsprdaemon")
            print(t.get("ssh_key_file") or ident, login, *t.get("servers", []))
EOF
}
uploader_key_files() {   ### every private key a pipeline names, plus the [identity] key
    sudo -n "$(py311)" - <<'EOF' 2>/dev/null | sort -u
import glob, tomllib
for f in ["/etc/hs-uploader/pipelines.toml"] + sorted(glob.glob("/etc/hs-uploader/pipelines.d/*.toml")):
    try:
        d = tomllib.load(open(f, "rb"))
    except (OSError, tomllib.TOMLDecodeError):
        continue
    k = d.get("identity", {}).get("ssh_key_file")
    if k:
        print(k)
    for p in d.get("pipeline", []):
        k = p.get("transport", {}).get("ssh_key_file")
        if k:
            print(k)
EOF
}
uploader_keys() {   ### $1 = fix (post) or check (verify): hs-uploader's user must be able to read every key it names
    local mode=${1:-check} user key owner
    user=$(uploader_user)
    for key in $(uploader_key_files); do
        sudo -n test -f "${key}" || { bad "hs-uploader key ${key} does not exist"; continue; }
        if sudo -n -u "${user}" test -r "${key}"; then
            ok "hs-uploader (${user}) can read ${key##*/}"
            continue
        fi
        owner=$(sudo -n stat -c %U:%G "${key}")
        if [[ ${mode} == fix ]]; then
            run sudo -n chown "${user}:$(sudo -n stat -c %G "${key}")" "${key}"
            sudo -n test -f "${key}.pub" && run sudo -n chown "${user}:$(sudo -n stat -c %G "${key}.pub")" "${key}.pub"
            run sudo -n chmod 600 "${key}"
            [[ ${DRY_RUN} == yes ]] || sudo -n -u "${user}" test -r "${key}" \
                && ok "${key##*/} was ${owner}: now owned by ${user}" || bad "${user} still cannot read ${key}"
        else
            bad "hs-uploader runs as ${user} but cannot read ${key} (owner ${owner}): sudo chown ${user} ${key} ${key}.pub"
        fi
    done
}
WD_SFTP_TRIES=3            ### logins per gateway when the failure is not a refusal
WD_SFTP_RETRY_SECS=10
wd_sftp_login() {   ### $1 key, $2 login@server: 0 accepted, 1 refused, 2 no answer; the reason is left in WD_SFTP_ERR
    local key=$1 dest=$2 try out
    for (( try=1; try<=WD_SFTP_TRIES; try++ )); do
        (( try == 1 )) || sleep "${WD_SFTP_RETRY_SECS}"
        ### no -q: it reduces every failure to "Connection closed"
        if out=$(echo bye | sudo -n -u "$(uploader_user)" sftp -o BatchMode=yes -o IdentitiesOnly=yes \
                -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null \
                -o LogLevel=ERROR -i "${key}" "${dest}" 2>&1 >/dev/null); then
            WD_SFTP_ERR=""; return 0
        fi
        WD_SFTP_ERR=$(echo "${out}" | tr -d '\r' | grep -v '^[[:space:]]*$' | paste -sd';' -)
        ### ssh's final verdict, e.g. "K6FOD@gw2...: Permission denied (publickey).": a strike, so no second try
        [[ ${out} == *"Permission denied ("* || ${out} == *"Too many authentication failures"* ]] && return 1
    done
    return 2
}
check_wd_sftp() {   ### $1 = report level for a failed login; 0 = all accept, 1 = a gateway refused, 2 = one gave no answer
    local level=${1:-bad} line key login servers srv rc refused=() silent=0
    line=$(wd_tar_uploads | head -1)
    [[ -n ${line} ]] || { log "no wsprdaemon_tar pipeline in hs-uploader: no WD gateway login to check"; return 0; }
    read -r key login servers <<< "${line}"
    for srv in ${servers}; do
        rc=0; wd_sftp_login "${key}" "${login}@${srv}" || rc=$?
        case ${rc} in
            0) ok "WD gateway ${srv} accepts ${login} with ${key##*/} (login only, nothing uploaded)" ;;
            1) refused+=("${srv}"); log "        ${srv}: ${WD_SFTP_ERR}" ;;
            *) silent=1
               ${level} "WD gateway ${srv}: no SFTP login after ${WD_SFTP_TRIES} tries, but it did not refuse the key: ${WD_SFTP_ERR:-no error text}" ;;
        esac
    done
    if [[ ${#refused[@]} == 0 ]]; then
        [[ ${silent} == 0 ]] && return 0
        return 2
    fi
    ${level} "WD gateway(s) ${refused[*]} refuse SFTP login as ${login} with ${key}"
    log "        Each failed upload is an sshd 'Invalid user ${login}'; 5 in 24 h get this IP banned on ALL ports for"
    log "        10 years, the RAC tunnel (frpc to 35735) included.  Keep uploads held (smd sink fill) until fixed."
    log "        On each refusing gateway, as root:"
    log "          useradd -m -s /bin/false -G sftponly ${login}; chown root:root /home/${login}; chmod 755 /home/${login}"
    log "          install -d -o ${login} -g ${login} -m 700 /home/${login}/.ssh"
    log "          install -d -o ${login} -g ${login} -m 755 /home/${login}/uploads"
    log "          echo '<key below>' > /home/${login}/.ssh/authorized_keys"
    log "          chown ${login}:${login} /home/${login}/.ssh/authorized_keys; chmod 600 /home/${login}/.ssh/authorized_keys"
    log "          fail2ban-client banned <this station's public IP>   (unbanip it in every jail that lists it)"
    sudo -n cat "${key}.pub" 2>/dev/null | sed 's/^/        /' | tee -a "${LOG:-/dev/null}"
    return 1
}
### The WD user's own ssh keys carry over.  Under WD the uploads logged in with ~/.ssh/id_rsa or id_ed25519, so those
### are the keys gw1/gw2 and PSWS know; the install makes a new id_ed25519_host that neither has seen.  K9TRV
### (2026-12-28) had to be moved back by hand: gw1/gw2 knew its id_rsa and PSWS its id_ed25519.
### All candidates go in ONE connection, because each refused connection can cost a fail2ban strike (above).
declare -r HSU_KEYS=${HSU_KEYS:-/etc/hs-uploader/keys}
declare -r HSU_MANIFEST=${HSU_MANIFEST:-/etc/hs-uploader/pipelines.toml}
wd_user_keys() {   ### the WD user's private keys that need no passphrase, one per line
    local k
    for k in "${HOME}/.ssh/id_ed25519" "${HOME}/.ssh/id_rsa" "${HOME}/.ssh/id_ecdsa"; do
        [[ -f ${k} ]] && ssh-keygen -y -P "" -f "${k}" >/dev/null 2>&1 && echo "${k}"
    done
}
### The RAC registrar made many stations' gateway accounts, with the RAC tunnel's key and no other (K9TRV-4, K9TRV-5).
declare -gr RAC_KEY=${RAC_KEY:-/etc/wd-remote-access/id_ed25519}
gateway_keys() {   ### the keys gw1/gw2 may know this station by, one per line, in the order they are offered
    wd_user_keys
    sudo -n ssh-keygen -y -P "" -f "${RAC_KEY}" >/dev/null 2>&1 && echo "${RAC_KEY}"
}
accepted_key() {   ### $1 = login@server, then the keys to offer in order; prints the one that logged in.  1 = none did
    local dest=$1 k out args=(); shift
    for k in "$@"; do args+=(-i "${k}"); done
    out=$(echo bye | sudo -n sftp -v -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=20 \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null "${args[@]}" "${dest}" 2>&1) || return 1
    k=$(sed -n 's/.*Server accepts key: \([^ ]*\) .*/\1/p' <<< "${out}" | tail -1)
    [[ -n ${k} ]] && echo "${k}"
}
same_key() {   ### $1, $2 = private key files: 0 when they hold the same key
    [[ "$(sudo -n ssh-keygen -y -P "" -f "$1" 2>/dev/null | cut -d' ' -f1,2)" == "$(sudo -n ssh-keygen -y -P "" -f "$2" 2>/dev/null | cut -d' ' -f1,2)" ]]
}
install_uploader_key() {   ### $1 = private key, $2 = its name under HSU_KEYS: a copy that only hs-uploader's user can read
    local user group; user=$(uploader_user); group=$(sudo -n stat -c %G "${HSU_KEYS}") || return 1
    run sudo -n install -m 600 -o "${user}" -g "${group}" "$1" "${HSU_KEYS}/$2" || return 1
    [[ ${DRY_RUN} == yes ]] && return 0
    sudo -n ssh-keygen -y -P "" -f "${HSU_KEYS}/$2" | sudo -n tee "${HSU_KEYS}/$2.pub" >/dev/null || return 1
    sudo -n chmod 644 "${HSU_KEYS}/$2.pub"
}
set_identity_key() {   ### $1 = key file for [identity] ssh_key_file; sigmond's later renders keep it (installed_key_override)
    local tmp; tmp=$(mktemp)
    if ! sudo -n cat "${HSU_MANIFEST}" | python3 -c '
import re, sys
text, key = sys.stdin.read(), sys.argv[1]
m = re.search(r"(?ms)^\[identity\][ \t]*\n.*?(?=^\[|\Z)", text)
if not m:
    sys.exit("no [identity] section")
line = "ssh_key_file = \"%s\"" % key
sec, n = re.subn(r"(?m)^ssh_key_file\s*=.*$", lambda _: line, m.group(0), count=1)
if not n:
    sec = sec.replace("\n", "\n" + line + "\n", 1)
sys.stdout.write(text[:m.start()] + sec + text[m.end():])' "$1" > "${tmp}"; then
        rm -f "${tmp}"; return 1
    fi
    log "+ set [identity] ssh_key_file = $1 in ${HSU_MANIFEST}"
    if [[ ${DRY_RUN} != yes ]]; then
        sudo -n cp -p "${HSU_MANIFEST}" "${HSU_MANIFEST}.before-wd-key" \
            && sudo -n tee "${HSU_MANIFEST}" < "${tmp}" >/dev/null || { rm -f "${tmp}"; return 1; }
        run sudo -n systemctl restart hs-uploader.service
    fi
    rm -f "${tmp}"
}
carry_wd_gateway_key() {   ### use the WD user's key, or the RAC key, for gw1/gw2 when they know it and not the new one
    local line key login servers srv got name keys=()
    line=$(wd_tar_uploads | head -1)
    [[ -n ${line} ]] || return 0
    read -r key login servers <<< "${line}"
    ### another name than the install's: a choice already made, by the operator or by an earlier run of this
    case ${key##*/} in id_ed25519_host|id_ed25519) ;; *) return 0 ;; esac
    mapfile -t keys < <(gateway_keys)
    [[ ${#keys[@]} -gt 0 ]] || return 0
    srv=${servers%% *}
    sudo -n test -f "${key}" && keys=("${key}" "${keys[@]}")
    got=$(accepted_key "${login}@${srv}" "${keys[@]}") || return 0      ### check_wd_sftp reports it
    [[ ${got} == "${key}" ]] && return 0
    name=${got##*/}_wsprdaemon; [[ ${got} == "${RAC_KEY}" ]] && name=${got##*/}_rac
    if install_uploader_key "${got}" "${name}" && set_identity_key "${HSU_KEYS}/${name}"; then
        ok "${srv} knows this station by ${got}: hs-uploader now logs in with a copy, ${name}"
    else
        bad "${srv} knows this station by ${got}, but it could not be installed for hs-uploader"
    fi
}
carry_psws_key() {   ### $1 = PSWS station id: make WD's key the PSWS key when PSWS knows it and not the new one
    local sid=$1 host=${HSU_KEYS}/id_ed25519_host got ident keys=() saved
    mapfile -t keys < <(wd_user_keys)
    [[ ${#keys[@]} -gt 0 ]] || return 0
    sudo -n test -f "${host}" && keys=("${host}" "${keys[@]}")
    got=$(accepted_key "${sid}@pswsnetwork.eng.ua.edu" "${keys[@]}") || return 0     ### check_psws_key reports it
    [[ ${got} == "${host}" ]] && return 0
    if sudo -n test -f "${host}" && ! same_key "${host}" "${got}"; then
        ### the WD gateways may know the key about to be replaced: keep it for them under its own name
        read -r ident _ <<< "$(wd_tar_uploads | head -1)"
        if [[ ${ident} == "${host}" ]]; then
            install_uploader_key "${host}" id_ed25519_wsprdaemon_gw && set_identity_key "${HSU_KEYS}/id_ed25519_wsprdaemon_gw" \
                || { bad "cannot keep the WD gateways' key apart from the PSWS key: PSWS key left as it is"; return 0; }
        fi
        saved=${host}.before-wd-$(date -u +%Y%m%dT%H%M%SZ)
        run sudo -n cp -p "${host}" "${saved}" || { bad "cannot save ${host}: PSWS key left as it is"; return 0; }
    fi
    if install_uploader_key "${got}" id_ed25519_host; then
        ok "PSWS knows WD's own ${got} for ${sid}: it is now ${host}${saved:+ (the generated key is kept as ${saved##*/})}"
    else
        bad "PSWS knows WD's own ${got}, but it could not be installed as ${host}"
    fi
}
### ---------------------------------------------------------------- the gateway login, before WD is stopped
### Sigmond uploads only by SFTP, as the reporter id, so gw1 and gw2 need an account of that name with a key this
### station holds.  Most WD stations never had one: they upload by FTP, or by SFTP under another name (K9TRV_4).
### A WD server makes the account when an upload carries client_upload_info.txt (wsprdaemon_server.py
### maybe_provision_sftp, 2.31.2 or newer: older ones turn the '-' of K9TRV-5 into '_').  It never gives an existing
### account a second key, so a station whose account the RAC registrar made registers its RAC key.
declare -gr GATEWAYS=(gw1.wsprdaemon.org gw2.wsprdaemon.org)
declare -gr REGISTER_URL=${REGISTER_URL:-ftp://gw2.wsprdaemon.org/upload}
REGISTER_WAIT_SECS=${REGISTER_WAIT_SECS:-150}     ### FTP to gw2, on to a WD server, its next pass, back to gw1+gw2
### The gateways ban an address for an hour after 3 refused logins in 10 minutes, unknown names included, and
### for a day after 3 bans.  Until 2027-01-01 gw1 banned for 10 YEARS, RAC tunnel included, after ONE unknown name (W0CWA-TC-2).  So gw1 is
### not contacted until gw2 accepts the login and the WD servers have been asked to make the account on both.  Every refusal here is written down, and no login is tried
### once there have been 2 in 10 minutes or 3 in 24 h: that leaves room for the one `post` may add.
declare -gr REFUSALS=${WORK_ROOT}/gateway-refusals
may_try_login() {   ### $1 = server
    local now; now=$(date +%s)
    awk -v s="$1" -v now="${now}" '$2 == s && now - $1 < 86400 { d++; if (now - $1 < 600) m++ }
        END { exit (d >= 3 || m >= 2) }' "${REFUSALS}" 2>/dev/null || [[ ! -e ${REFUSALS} ]]
}
gateway_state() {   ### $1 = login, $2 = server, then the keys to offer, all in ONE connection.  Prints "<state> [<key>]":
    ### ready = SFTP works and uploads/ is there; known = the account has this key but cannot upload; refused; silent = no answer; wait = see above
    local login=$1 srv=$2 k out rc try args=(); shift 2
    may_try_login "${srv}" || { echo wait; return; }
    for k in "$@"; do args+=(-i "${k}"); done
    for (( try=1; try<=WD_SFTP_TRIES; try++ )); do
        (( try == 1 )) || sleep "${WD_SFTP_RETRY_SECS}"
        rc=0
        out=$(echo "cd uploads" | sudo -n sftp -v -b - -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=20 \
            -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null "${args[@]}" "${login}@${srv}" 2>&1) || rc=$?
        k=$(sed -n 's/.*Server accepts key: \([^ ]*\) .*/\1/p' <<< "${out}" | tail -1)
        [[ ${rc} == 0 && -n ${k} ]] && { echo "ready ${k}"; return; }
        [[ -n ${k} && ${out} == *"Authenticated to "* ]] && { echo "known ${k}"; return; }
        if [[ ${out} == *"Permission denied ("* || ${out} == *"Too many authentication failures"* ]]; then
            echo "$(date +%s) ${srv} ${login}" >> "${REFUSALS}"
            echo refused; return
        fi
    done
    echo silent
}
register_gateway_key() {   ### $1 = login, $2 = private key: ask the WD servers to make or repair the account
    local login=$1 pub dir tar rc=0
    ### the .pub line as it stands: the gateways identify a RAC client by the whole line, comment included
    pub=$(sudo -n cat "$2.pub" 2>/dev/null | head -1)
    [[ -n ${pub} ]] || pub=$(sudo -n ssh-keygen -y -P "" -f "$2") || return 1
    dir=$(mktemp -d) || return 1
    mkdir "${dir}/wsprdaemon"
    printf 'CLIENT_VERSION=4.0\nUPLOADS_WSPRNET_LINE_FORMAT_VERSION=1\nUPLOADS_WSPRDAEMON_SPOT_LINE_FORMAT_VERSION=3\nSIGNAL_LEVEL_UPLOAD=yes\n' \
        > "${dir}/wsprdaemon/uploads_config.txt"
    printf 'reporter_id=%s\nssh_public_key=%s\n' "${login}" "${pub}" > "${dir}/wsprdaemon/client_upload_info.txt"
    tar=${login}_$(date -u +%y%m%d_%H%M_%S).tbz
    tar -cjf "${dir}/${tar}" -C "${dir}" wsprdaemon \
        && curl -sS --connect-timeout 20 --max-time 60 -T "${dir}/${tar}" \
            --user "${SIGNAL_LEVEL_FTP_LOGIN-noisegraphs}:${SIGNAL_LEVEL_FTP_PASSWORD-xahFie6g}" "${REGISTER_URL}/${tar}" || rc=1
    rm -rf "${dir}"
    return ${rc}
}
ensure_gateway_login() {   ### 0 = gw1 and gw2 take this station's SFTP login with one key (or gw2 does and gw1 is down)
    local rid login keys=() st key use="" registered=no gw1=${GATEWAYS[0]} gw2=${GATEWAYS[1]}
    rid=${REPORTER:-$(wd_reporter_id)}; login=${rid//\//_}       ### as hs-uploader logs in: '/' made '_', '-' kept
    [[ ${login} =~ ^[A-Za-z0-9][A-Za-z0-9_-]{2,31}$ ]] || { bad "no usable reporter id ('${rid}'): give --reporter"; return 1; }
    log "## the gateways' SFTP login '${login}', which Sigmond uploads with"
    mapfile -t keys < <(gateway_keys)
    if [[ ${#keys[@]} == 0 ]]; then
        [[ ! -e ${HOME}/.ssh/id_ed25519 ]] || { bad "${HOME}/.ssh/id_ed25519 cannot be used without a passphrase, and there is no other key"; return 1; }
        mkdir -p "${HOME}/.ssh" && chmod 700 "${HOME}/.ssh"
        run ssh-keygen -q -t ed25519 -N "" -C "$(id -un)@$(hostname)" -f "${HOME}/.ssh/id_ed25519" || { bad "ssh-keygen failed"; return 1; }
        [[ ${DRY_RUN} == yes ]] && return 0
        keys=("${HOME}/.ssh/id_ed25519")
    fi
    while :; do
        read -r st key <<< "$(gateway_state "${login}" "${gw2}" "${keys[@]}")"
        log_gateway_state "${gw2}" "${st}" "${key}"
        case ${st} in
            silent) bad "${gw2} must answer first: check this station's network, or whether its address is banned there, then run this again"; return 1 ;;
            wait) bad "too many refused gateway logins lately: wait an hour (a day, if you then see this again) before trying again"; return 1 ;;
        esac
        use=${key:-${use:-${keys[0]}}}; keys=("${use}")
        ### WD already uploading as this login is the only other proof that gw1 has the account
        [[ ${st} == ready ]] && { [[ ${registered} == yes ]] || grep -qxF "${login}" <<< "$(wd_upload_logins)"; } && break
        [[ ${registered} == yes ]] && { gateway_login_failed "${gw2}" "${login}" "${use}"; return 1; }
        if [[ ${DRY_RUN} == yes ]]; then log "+ would register ${use}.pub for ${login}, wait ${REGISTER_WAIT_SECS} s and test again"; return 0; fi
        log "  registering ${use}.pub for ${login} with the WD servers, which make or repair the account on both gateways"
        command -v bzip2 >/dev/null || run sudo -n apt-get install -y bzip2      ### tar's -j; a bare Debian 13 has none
        register_gateway_key "${login}" "${use}" || { bad "the registration upload to ${REGISTER_URL} failed"; return 1; }
        registered=yes
        log "  waiting ${REGISTER_WAIT_SECS} s for them"
        sleep "${REGISTER_WAIT_SECS}"
    done
    read -r st key <<< "$(gateway_state "${login}" "${gw1}" "${use}")"
    log_gateway_state "${gw1}" "${st}" "${key}"
    case ${st} in
        ready) ok "gw1 and gw2 accept ${login} with ${use}"; return 0 ;;
        silent) warn "${gw1} did not answer, so it is down or has banned this station's address: tell the WsprDaemon admin."
                log "        ${gw2} accepts ${login}, which is enough to upload"; return 0 ;;
    esac
    gateway_login_failed "${gw1}" "${login}" "${use}"; return 1
}
log_gateway_state() {   ### $1 = server, $2 = state, $3 = key
    case $2 in
        ready) log "  $1: accepts $3" ;;
        known) log "  $1: knows $3, but the account cannot upload" ;;
        refused) log "  $1: refuses the login with the key(s) offered" ;;
        silent) log "  $1: no answer" ;;
        wait) log "  $1: not tried, there were too many refused logins (${REFUSALS})" ;;
    esac
}
gateway_login_failed() {   ### $1 = server, $2 = login, $3 = key
    bad "$1 cannot be used by $2 with $3"
    log "        If the account exists with another key, the servers do not replace it: an admin must add this one."
    log "        Send this line to the WsprDaemon admin, with the name $2:"
    sudo -n cat "$3.pub" 2>/dev/null | sed 's/^/        /' | tee -a "${LOG:-/dev/null}"
    log "        Then run '$0 login' again, once: each refused login counts toward a ban of this address."
}
cmd_login() {
    LOG=${WORK_ROOT}/login.log
    log "### login — an SFTP upload login on gw1 and gw2 for this station (WsprDaemon keeps running)"
    ensure_gateway_login || { log "LOGIN not ready (above)"; return 1; }
    log "LOGIN OK"
}
hold_uploads_if_released() {   ### a released sink keeps the uploader failing logins, i.e. walking toward the ban
    "${SMD}" sink status 2>&1 | strip_ansi | grep -q 'site sink: upload' || return 0
    warn "uploads are released: holding them (smd sink fill) so the uploader cannot get this IP banned"
    run "${SMD}" sink fill --reason "WD gateway refuses the SFTP login (wd-to-sigmond)"
}
release_uploads_if_held() {   ### both gateways accept: undo the install's hold or this script's own, never an operator's
    local site; site=$("${SMD}" sink status 2>&1 | strip_ansi | grep -m1 'site sink:')
    case ${site} in
        *"site sink: upload"*) ok "uploads are released" ;;
        *"(wd-to-sigmond)"*|*"first install from the repos: held until checks pass"*)
            if [[ ${DRY_RUN} == yes ]]; then
                warn "uploads are held though both gateways accept the login: run 'smd sink upload'"
            else
                log "WD gateways accept the login: releasing this station's uploads"
                run "${SMD}" sink upload || bad "smd sink upload failed: uploads still held; run 'smd sink upload'"
            fi ;;
        "") warn "cannot read the site sink switch (smd sink status)" ;;
        *)  warn "uploads are held by someone's choice, so left alone (smd sink upload releases them): ${site#"${site%%[![:space:]]*}"}" ;;
    esac
}

### ---------------------------------------------------------------- the station's own radiod channels
### VK5ARG 2026-11-15: the operator had added [HFAPRS], [SSTV_USB] and [SSTV_LSB] to WD's radiod conf.  prep moved
### that conf to /etc/radio.legacy-wd and sigmond wrote a fresh minimal one, so the channels silently vanished.
### The operator then put them in radiod@<inst>.conf.d/, which radiod NEVER reads while radiod@<inst>.conf exists
### (ka9q radio.c loadconfig: the file OR the directory, not both) — despite the generated header advising conf.d.
### So: carry every enabled section sigmond does not replace into the new radiod@<inst>.conf, and flag stranded
### conf.d fragments.
declare -r LEGACY_RADIO=/etc/radio.legacy-wd
declare -r MASKED_LEGACY=masked-legacy-radiod.txt    ### in the bundle: the legacy radiod@ units prep masked
legacy_radiod_text() {   ### $1 = dir holding radiod@<inst>.conf[.d]; prints "#@instance <inst>" then that instance's text, as radiod reads it
    local dir=$1 f inst seen=""
    for f in "${dir}"/radiod@*.conf "${dir}"/radiod@*.conf.d; do
        inst=${f##*/radiod@}; inst=${inst%.d}; inst=${inst%.conf}
        [[ " ${seen} " == *" ${inst} "* ]] && continue; seen+=" ${inst}"
        echo "#@instance ${inst}"
        if [[ -f ${dir}/radiod@${inst}.conf ]]; then cat "${dir}/radiod@${inst}.conf"
        elif [[ -d ${dir}/radiod@${inst}.conf.d ]]; then cat "${dir}/radiod@${inst}.conf.d"/*.conf 2>/dev/null; fi
        echo
    done
}
custom_channels() {   ### stdin: legacy_radiod_text; $1 = list (one "keep|skip <inst> <section> <reason>" line each) or text <inst>
    python3 -c '
import re, sys
mode = sys.argv[1]; want = sys.argv[2] if len(sys.argv) > 2 else None
# What sigmond replaces: hardware/global sections, and every channel its own clients (wspr-recorder,
# psk-recorder, hf-timestd, hfdl-recorder, ka9q-web) create dynamically.
WD_NAME = re.compile(r"^(wspr|wspr-iq|ft8|ft4|ft8-.*|ft4-.*|wwv.*|chu.*|hf manual|hfdl.*)$", re.I)
WD_DATA = re.compile(r"^(wspr|ft8|ft4|wwv|chu|hfdl|hf-pcm|hf-data|dynamic)", re.I)
inst, sec, out = None, None, []
def flush():
    if sec is None: return
    name, lines = sec
    kv = {}
    for l in lines:
        m = re.match(r"\s*([A-Za-z0-9_-]+)\s*=\s*(.*)", l.split("#")[0])
        if m: kv[m.group(1).lower()] = m.group(2).strip().strip("\"")
    if name.lower() == "global" or "device" in kv or "hardware" in kv: return
    if kv.get("disable", "no").lower() in ("yes", "true", "1", "on"): return
    if WD_NAME.match(name): verdict, why = "skip", "sigmond-replaces"
    elif WD_DATA.match(kv.get("data", "")): verdict, why = "skip", "sigmond-replaces:" + kv["data"]
    else:
        verdict = "keep"
        why = kv.get("data", "NO-data-key") + ":" + str(len(kv.get("freq", "").split())) + "-freqs"
    out.append((inst, name, verdict, why, lines))
for line in sys.stdin.read().split("\n"):
    m = re.match(r"#@instance (\S+)", line)
    if m: flush(); sec = None; inst = m.group(1); continue
    m = re.match(r"\s*\[([^\]]+)\]", line)
    if m: flush(); sec = (m.group(1).strip(), [line]); continue
    if sec is not None: sec[1].append(line)
flush()
for i, name, verdict, why, lines in out:
    if mode == "list": print(verdict, i, name.replace(" ", "%20"), why)
    elif verdict == "keep" and i == want:
        while lines and not lines[-1].strip(): lines.pop()
        print("\n".join(lines) + "\n")
' "$@"
}
sigmond_radiod_instances() {   ### instances sigmond configured (a regular radiod@<inst>.conf in /etc/radio)
    local f; for f in /etc/radio/radiod@*.conf; do [[ -f ${f} ]] && { f=${f##*/radiod@}; echo "${f%.conf}"; }; done
}
section_present() {   ### $1 = conf file, $2 = section name
    grep -qiE "^[[:space:]]*\[[[:space:]]*$(printf '%s' "$2" | sed 's/[][\.*^$/]/\\&/g')[[:space:]]*\]" "$1"
}
legacy_radiod_description() {   ### $1 = WD instance; prints the description its legacy conf advertised, "" if none or WD's stock text
    local d; d=$(legacy_radiod_text "${LEGACY_RADIO}" | awk -v i="$1" '
        /^#@instance / { on=($2==i); next }
        on && /^[[:space:]]*description[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]+#.*$/,""); gsub(/^"|"$/,""); print; exit }')
    case ${d,,} in ""|rx888|"rx888 wsprdaemon"|*"set callsign"*) return ;; esac   ### WD/ka9q template placeholders
    printf '%s\n' "${d}"
}
restart_wspr_recorders() {   ### after a radiod restart: wspr-recorder keeps the old radiod's time anchor and records nothing
    ### until it is restarted too (WB7ABP 2026-12-08: radiod back inside MultiStream's 15 s drop_timeout, no fresh ChannelInfo,
    ### slots ~859 s off; the fix belongs in ka9q-python/wspr-recorder, this is the workaround until then)
    local u
    for u in $(systemctl list-units --no-legend --plain --state=active,activating 'wspr-recorder@*' | awk '{print $1}'); do
        run sudo -n systemctl restart "${u}" || warn "${u} did not restart after radiod: WSPR stalls until it does"
    done
}
fix_radiod_description() {   ### install: give sigmond's radiod the antenna description the station's WD radiod advertised
    [[ -d ${LEGACY_RADIO} ]] || return 0
    local -a old new; mapfile -t old < <(legacy_radiod_text "${LEGACY_RADIO}" | sed -n 's/^#@instance //p')
    mapfile -t new < <(sigmond_radiod_instances)
    local inst target desc conf cur
    for inst in "${old[@]}"; do
        desc=$(legacy_radiod_description "${inst}"); [[ -n ${desc} ]] || continue
        [[ ${desc} == *[\"\\]* ]] && { warn "radiod description '${desc}' (WD ${inst}) has quotes or backslashes: set it by hand with smd config edit radiod"; continue; }
        target=""
        if [[ -f /etc/radio/radiod@${inst}.conf ]]; then target=${inst}
        elif [[ ${#old[@]} == 1 && ${#new[@]} == 1 ]]; then target=${new[0]}; fi
        [[ -n ${target} ]] || { warn "radiod description '${desc}' (WD ${inst}): cannot tell which sigmond radiod gets it; set it with smd config edit radiod"; continue; }
        conf=/etc/radio/radiod@${target}.conf
        cur=$(awk '/^[[:space:]]*description[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]+#.*$/,""); gsub(/^"|"$/,""); print; exit }' "${conf}")
        [[ ${cur} == "${desc}" ]] && { ok "radiod@${target} description is already '${desc}'"; continue; }
        grep -qE '^[[:space:]]*description[[:space:]]*=' "${conf}" || { warn "${conf} has no description line: set '${desc}' with smd config edit radiod"; continue; }
        log "+ radiod@${target} description '${cur}' -> '${desc}' (from WD's radiod@${inst})"
        [[ ${DRY_RUN} == yes ]] && continue
        sudo -n cp -p "${conf}" "${conf}.wd-to-sigmond-$(date -u +%Y%m%dT%H%M%SZ)"
        local esc=${desc//&/\\&}; esc=${esc//|/\\|}
        sudo -n sed -i -E "0,/^[[:space:]]*description[[:space:]]*=/s|^([[:space:]]*description[[:space:]]*=[[:space:]]*)\"?[^\"#]*\"?|\\1\"${esc}\" |" "${conf}"
        run sudo -n systemctl restart "radiod@${target}.service" || bad "radiod@${target} did not restart after the description change (backup beside the conf)"
        restart_wspr_recorders
    done
}
report_custom_channels() {   ### $1 = dir with the WD radiod conf(s); check's preview
    local v inst name why n=0
    while read -r v inst name why; do
        [[ ${v} == keep ]] || continue; n=$((n+1))
        log "  INFO  radiod [${name//%20/ }] (${why}) is the station's own channel: post carries it into sigmond's radiod conf"
    done < <(legacy_radiod_text "$1" | custom_channels list)
    [[ ${n} == 0 ]] && ok "no station-specific radiod channels to carry over"
}
fix_custom_channels() {   ### post: append the station's own enabled channel sections to sigmond's radiod conf
    log "## the station's own radiod channels (not WSPR/FT/WWV/HFDL) into sigmond's radiod conf"
    [[ -d ${LEGACY_RADIO} ]] || { warn "no ${LEGACY_RADIO}: nothing to carry over (prep moves WD's radiod conf there)"; return; }
    local -a old new; local inst conf v name why added=0 restart=""
    mapfile -t old < <(legacy_radiod_text "${LEGACY_RADIO}" | sed -n 's/^#@instance //p')
    mapfile -t new < <(sigmond_radiod_instances)
    local listing; listing=$(legacy_radiod_text "${LEGACY_RADIO}" | custom_channels list)
    grep -q '^keep ' <<< "${listing}" || { ok "no station-specific radiod channels to carry over"; return; }
    for inst in "${old[@]}"; do
        grep -q "^keep ${inst} " <<< "${listing}" || continue
        local target=""
        if [[ -f /etc/radio/radiod@${inst}.conf ]]; then target=${inst}
        elif [[ ${#old[@]} == 1 && ${#new[@]} == 1 ]]; then target=${new[0]}; fi
        if [[ -z ${target} ]]; then
            warn "cannot tell which sigmond radiod gets WD instance '${inst}''s channels (WD: ${old[*]}; sigmond: ${new[*]:-none}); add them by hand:"
            grep "^keep ${inst} " <<< "${listing}" | while read -r v _ name why; do warn "    [${name//%20/ }] ${why}  from ${LEGACY_RADIO}/radiod@${inst}.conf"; done
            continue
        fi
        conf=/etc/radio/radiod@${target}.conf
        local text="" sec
        while read -r v _ name why; do
            sec=${name//%20/ }
            if section_present "${conf}" "${sec}"; then ok "[${sec}] already in ${conf}"; continue; fi
            text+=$(legacy_radiod_text "${LEGACY_RADIO}" | custom_channels text "${inst}" | awk -v s="${sec}" '
                /^[[:space:]]*\[/ { h=$0; sub(/^[[:space:]]*\[[[:space:]]*/,"",h); sub(/[[:space:]]*\].*/,"",h); on=(h==s) } on')$'\n\n'
            log "+ carry [${sec}] (${why}) into ${conf}"
            added=$((added+1))
            [[ ${why} == NO-data-key* ]] && warn "[${sec}] has no data= line: under WD it streamed to the global data group, sigmond's conf may have none"
        done < <(grep "^keep ${inst} " <<< "${listing}")
        [[ -n ${text} ]] || continue
        if [[ ${DRY_RUN} != yes ]]; then
            sudo -n cp -p "${conf}" "${conf}.wd-to-sigmond-$(date -u +%Y%m%dT%H%M%SZ)"
            { printf '\n# --- Station channels carried over from WsprDaemon (%s) by wd-to-sigmond.sh %s.\n' "${LEGACY_RADIO}/radiod@${inst}.conf" "$(date -u +%Y-%m-%d)"
              printf '# Station channels live in THIS file: radiod reads radiod@<instance>.conf OR the .conf.d directory,\n'
              printf '# never both, so fragments in radiod@%s.conf.d/ are ignored while this file exists.\n\n' "${target}"
              printf '%s' "${text}"; } | sudo -n tee -a "${conf}" >/dev/null
        fi
        restart+=" radiod@${target}.service"
    done
    local u t0
    for u in ${restart}; do
        t0=$(date -u '+%Y-%m-%d %H:%M:%S')
        run sudo -n systemctl restart "${u}" || { bad "${u} did not restart after the channel carry-over (backup beside the conf)"; continue; }
        [[ ${DRY_RUN} == yes ]] && continue
        local i=0; until sudo -n journalctl -u "${u}" --since "${t0}" --no-pager -o cat | grep -q 'channels started' || [[ $((i++)) -ge 20 ]]; do sleep 1; done
        sudo -n journalctl -u "${u}" --since "${t0}" --no-pager -o cat | grep 'channels started' | sed 's/^/        /' | tee -a "${LOG}"
    done
    [[ -n ${restart} ]] && restart_wspr_recorders
    [[ ${added} -gt 0 ]] && log "carried ${added} channel section(s); the operator's decoders for them must be restarted on their side"
}
check_custom_channels() {   ### verify: every carried channel still configured; no conf.d fragment stranded beside a conf file
    local inst v name why conf d f
    if [[ -d ${LEGACY_RADIO} ]]; then
        local -a new; mapfile -t new < <(sigmond_radiod_instances)
        while read -r v inst name why; do
            [[ ${v} == keep ]] || continue
            conf=/etc/radio/radiod@${inst}.conf; [[ -f ${conf} ]] || conf=/etc/radio/radiod@${new[0]:-?}.conf
            section_present "${conf}" "${name//%20/ }" && ok "station channel [${name//%20/ }] in ${conf##*/}" \
                || bad "station channel [${name//%20/ }] from WD (${why}) is in no sigmond radiod conf: $0 post carries it over"
        done < <(legacy_radiod_text "${LEGACY_RADIO}" | custom_channels list)
    fi
    for inst in $(sigmond_radiod_instances); do
        d=/etc/radio/radiod@${inst}.conf.d
        for f in "${d}"/*.conf; do
            [[ -f ${f} ]] && bad "${f} is IGNORED: radiod reads radiod@${inst}.conf, not the .conf.d directory, while the file exists; move its sections into radiod@${inst}.conf"
        done
    done
}

### ---------------------------------------------------------------- station scripts that poll WD's radiod by name
### WD's radiod published its status/control stream as hf.local.  Sigmond names it after its radiod instance
### (<instance>-status.local, normally the host name), so nothing answers hf.local after the conversion.
### metadump/control retry a name that does not resolve forever, so a cron job that polls it never exits and
### the runs pile up.  VK5ARG (2026-11-15): the operator's 2-minute InfluxDB stats job left 520 stuck runs,
### filled 12 GB RAM + 4 GB swap, and the OOM killer restarted radiod 60 times.
declare -r WD_STATUS_RE='(^|[^A-Za-z0-9_.-])hf\.local([^A-Za-z0-9_.-]|$)'

wd_name_users() {   ### prints "<file>:<line>:<text>" for station files (homes, cron, systemd) that name hf.local
    local homes=() u uid h
    while IFS=: read -r u _ uid _ _ h _; do
        [[ ${uid} -ge 1000 && ${uid} -lt 60000 && -d ${h} ]] && homes+=("${h}")
    done < /etc/passwd
    ### skipped: WD's own trees (~/wsprdaemon, old copies beside it), the bundle, venvs and caches, logs, backups, docs, C source
    sudo -n find "${homes[@]}" /etc/crontab /etc/cron.d /var/spool/cron/crontabs /etc/systemd/system -maxdepth 4 \
        \( -path "$(dirname "${WD_HOME}")/wsprdaemon*" -o -path "${WORK_ROOT}" -o -name .git -o -name venv -o -name .venv \
           -o -name node_modules -o -name .cache -o -name .local -o -name site-packages -o -name __pycache__ \) -prune \
        -o -type f -size -1024k ! -name '*.log*' ! -name '*.bak*' ! -name '*_history' ! -name '*.wd-to-sigmond-*' \
           ! -name '*.md' ! -name '*.txt' ! -name '*.rst' ! -name 'README*' ! -name '*.[ch]' -print0 2>/dev/null \
      | sudo -n xargs -0 -r grep -IHnE "${WD_STATUS_RE}" 2>/dev/null \
      | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|//|;)' | cut -c1-200     ### comment-only lines name it harmlessly
}
scheduled_text() {   ### every crontab line and systemd ExecStart on the host: what actually runs unattended
    ### root expands the globs: the per-user crontabs directory is not readable by the WD user
    sudo -n sh -c 'cat /etc/crontab /etc/cron.d/* /var/spool/cron/crontabs/* 2>/dev/null' | grep -vE '^[[:space:]]*(#|$)'
    sudo -n sh -c 'grep -hsE "^ExecStart" /etc/systemd/system/*.service /home/*/.config/systemd/user/*.service 2>/dev/null'
}
check_wd_name_users() {   ### $1 = the status name sigmond publishes (or a description of it)
    local hits; hits=$(wd_name_users)
    [[ -z ${hits} ]] && { ok "no station script names hf.local (WD's radiod status name)"; return 0; }
    local sched; sched=$(scheduled_text)
    local l f run="" other=""
    while IFS= read -r l; do
        f=${l%%:*}
        ### run unattended: cron/systemd names the file, or a script in its directory (its helper/library).
        ### Match the directory by name: crontabs often write $HOME/<dir>/... rather than the full path.
        local d; d=$(dirname "${f}"); d=${d##*/}
        if grep -qF -- "${f##*/}" <<< "${sched}" || grep -qF -- "/${d}/" <<< "${sched}"; then run+="${l}"$'\n'
        else other+="${l}"$'\n'; fi
    done <<< "${hits}"
    if [[ -n ${run} ]]; then
        warn "cron/systemd runs code that names hf.local, WD's radiod status name.  Under sigmond it is $1,"
        warn "and nothing answers hf.local: metadump/control retry it forever, so each run hangs and the runs pile up"
        warn "until memory is gone (VK5ARG 2026-11-15: 520 stuck runs, 12 GB RAM + 4 GB swap, radiod OOM-restarted 60 times):"
        printf '%s' "${run}" | while IFS= read -r l; do log "        ${l}"; done
        log "        Repoint them (a default overridden by an argument is harmless), and wrap each cron run in"
        log "        'flock -n <lockfile> timeout -k 10 60 <command>' so a hang cannot pile up."
    else
        ok "nothing cron/systemd runs names hf.local"
    fi
    [[ -n ${other} ]] && { log "  INFO  other station files name hf.local (not run unattended; repoint before use):"
        printf '%s' "${other}" | while IFS= read -r l; do log "        ${l}"; done; }
    return 0
}

### Every WsprDaemon/legacy-ka9q unit present on this host (never wd-remote-access@*)
legacy_units() {
    systemctl list-unit-files --no-legend --no-pager 2>/dev/null | awk '{print $1}' \
      | grep -E '^(wsprdaemon|wd-cpu-freq|wd-resctrl|wd-irq-affinity|wd-fftw-wisdom|wd-radiod-watchdog|wd-disk-monitor|dropmon|ft[248]-(decode|record)|pskreporter|wspr-decoded|ka9q-web|radiod|hfdl)(@.*)?\.(service|timer)$' \
      | grep -vE "${KEEP_RE}" | grep -v '@\.\(service\|timer\)$'
    ### instantiated template units only appear among loaded units
    systemctl list-units --all --no-legend --no-pager --plain 2>/dev/null | awk '{print $1}' \
      | grep -E '^(radiod|ka9q-radio|pskreporter|ka9q-web|ft[248]-(decode|record))@.+\.service$'
}
### A radiod unit: WD's radiod@<inst>, or the ka9q-radio Debian package's ka9q-radio@<vid>-<pid>-<serial> (WWV-2, Phil's)
declare -r RADIOD_UNIT_RE='^(radiod|ka9q-radio)@'
### The package starts ka9q-radio@<device> from udev only while this file exists; handover sets it aside, restore
### puts it back (it is in etc-radio.tar)
declare -r KA9Q_AUTOSTART=/etc/radio/enable-udev-autostart

### ---------------------------------------------------------------- RAC: sigmond's tunnel replaces wd-remote-access
### wd-to-sigmond never starts sigmond-rac itself (see the header).  Once sigmond's tunnel has been set up
### and proven, `rac` retires the WD tunnel.  VK5ARG ran both (RAC 137 + 532) until it was done by hand, and
### sigmond's wizard advertised the ssh login "hamsci" (the Proxmox VM's account) to the gateway dashboard,
### which on bare metal has no such user.
declare -r RAC_LEGACY_LIST=rac-legacy-disabled.txt     ### in the bundle: what `rac` disabled, for restore

sigmond_rac_units() {   ### running sigmond tunnels (bare metal: sigmond-rac-host@<gw>; VM: sigmond-rac@<gw>)
    systemctl list-units --no-legend --plain 'sigmond-rac@*' 'sigmond-rac-host@*' | awk '$4=="running"{print $1}'
}
legacy_rac_units() {   ### wd-remote-access units that are enabled or running (legacy untemplated one included)
    local u
    for u in $(systemctl list-units --all --no-legend --plain 'wd-remote-access@*' 'wd-remote-access.service' | awk '{print $1}'); do
        systemctl is-enabled -q "${u}" 2>/dev/null || systemctl is-active -q "${u}" && echo "${u}"
    done
}
rac_toml() {   ### $1 = sigmond-rac unit; prints the frpc config it runs
    systemctl show -p ExecStart --value "$1" | grep -oE ' -c [^ ;]+' | head -1 | awk '{print $2}'
}
rac_ssh_meta() {   ### $1 = frpc toml; prints "<remotePort> <advertised user or ->" of the -vm-ssh proxy
    sudo -n awk '
        /^\[\[proxies\]\]/ { if (ssh) exit; inmeta=0; next }
        /^\[proxies\.metadatas\]/ { inmeta=1; next }
        /^\[/ { inmeta=0; next }
        /^name *=/ && /-vm-ssh"/ { ssh=1; next }
        ssh && /^remotePort *=/ { gsub(/[^0-9]/, ""); port=$0; next }
        ssh && inmeta && /^user *=/ { split($0, a, "\""); user=a[2] }
        END { if (ssh) print port, (user == "" ? "-" : user) }' "$1"
}
rac_set_ssh_user() {   ### $1 = frpc toml, $2 = login: set (or add) the -vm-ssh proxy's metadatas user
    local tmp; tmp=$(mktemp)
    sudo -n awk -v login="$2" '
        function flush_meta() { if (ssh && !done) { if (!sawmeta) print "[proxies.metadatas]"; print "user = \"" login "\""; done=1 } }
        /^\[\[proxies\]\]/ { flush_meta(); ssh=0; inmeta=0; sawmeta=0; print; next }
        /^name *=/ && /-vm-ssh"/ { ssh=1 }
        ssh && /^\[proxies\.metadatas\]/ { inmeta=1; sawmeta=1; print; next }
        ssh && inmeta && /^user *=/ { print "user = \"" login "\""; done=1; next }
        ssh && inmeta && /^\[/ { flush_meta(); inmeta=0 }
        { print }
        END { flush_meta() }' "$1" > "${tmp}" || { rm -f "${tmp}"; return 1; }
    sudo -n /usr/local/sbin/frpc verify -c "${tmp}" >/dev/null 2>&1 || { rm -f "${tmp}"; warn "frpc rejects the edited $1; left unchanged"; return 1; }
    run sudo -n cp -p "$1" "$1.wd-to-sigmond-$(date -u +%Y%m%dT%H%M%SZ)"
    run sudo -n cp "${tmp}" "$1"; rm -f "${tmp}"
}
rac_proxy_running() {   ### $1 = frpc toml: does frpc's own admin API report the -vm-ssh proxy running?
    local addr port
    addr=$(sudo -n awk -F'"' '/^\[webServer\]/{w=1;next} /^\[/{w=0} w && /^addr/{print $2}' "$1")
    port=$(sudo -n awk '/^\[webServer\]/{w=1;next} /^\[/{w=0} w && /^port/{gsub(/[^0-9]/,""); print}' "$1")
    [[ -n ${port} ]] || return 2
    curl -s -m 5 "http://${addr:-127.0.0.1}:${port}/api/status" | grep -qE '"name":"[^"]*-vm-ssh","type":"tcp","status":"running"'
}
arrival_unit() {   ### the systemd unit whose process carries this ssh session (frpc of a tunnel), or "direct"/"unknown"
    local cport pid
    [[ -n ${SSH_CONNECTION:-} ]] || { echo unknown; return; }
    [[ ${SSH_CONNECTION%% *} == 127.0.0.1 || ${SSH_CONNECTION%% *} == ::1 ]] || { echo direct; return; }
    cport=$(awk '{print $2}' <<< "${SSH_CONNECTION}")
    pid=$(sudo -n ss -tnpH state established "( sport = :${cport} )" | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)
    [[ -n ${pid} ]] && ps -o unit= -p "${pid}" | tr -d ' ' || echo unknown
}

cmd_rac() {
    [[ -n ${BUNDLE} ]] || BUNDLE=$(newest_bundle)
    if [[ -d ${BUNDLE} ]]; then LOG=${BUNDLE}/rac-$(date -u +%Y%m%dT%H%M%SZ).log; else LOG=/dev/null; fi
    log "### rac — retire the WD tunnel once sigmond's RAC is proven"
    local login; login=$(id -un)
    local units; units=$(sigmond_rac_units)
    [[ -n ${units} ]] || die "no sigmond-rac tunnel is running.  Set one up first (sigmond's RAC wizard); the WD tunnel stays."
    local legacy; legacy=$(legacy_rac_units)
    log "sigmond tunnels: $(echo ${units})   WD tunnels: $(echo ${legacy:-none})"
    local arrived; arrived=$(arrival_unit)
    log "this session arrives over: ${arrived}"

    ### 1. the gateway dashboard copies "ssh -p <port> <user>@gw" from the vm-ssh proxy's metadata
    local u toml meta port user restart=()
    for u in ${units}; do
        toml=$(rac_toml "${u}")
        [[ -n ${toml} ]] && sudo -n test -f "${toml}" || { warn "${u}: cannot find its frpc config"; continue; }
        meta=$(rac_ssh_meta "${toml}")
        [[ -n ${meta} ]] || { warn "${u}: ${toml} has no -vm-ssh proxy"; continue; }
        read -r port user <<< "${meta}"
        if [[ ${user} == "${login}" ]] || { [[ ${user} != - ]] && id -u "${user}" >/dev/null 2>&1; }; then
            ok "${u}: ssh on gateway port ${port}, dashboard login ${user}"
        else
            warn "${u}: dashboard login is '${user}', which is no account here; setting it to ${login}"
            rac_set_ssh_user "${toml}" "${login}" && restart+=("${u}")
        fi
    done
    if [[ ${#restart[@]} -gt 0 ]]; then
        if [[ " ${restart[*]} " == *" ${arrived} "* ]]; then
            ### restarting the tunnel this session rides on kills the session: detach it, then come back
            run sudo -n systemd-run --quiet --on-active=3 systemctl restart "${restart[@]}"
            log "restarting ${restart[*]} in 3 s: this session will drop.  Reconnect the same way and run '$0 rac' again."
            return 0
        fi
        run sudo -n systemctl restart "${restart[@]}"; sleep 8
    fi

    ### 2. retire the WD tunnel, but only from a session that does not depend on it
    [[ -n ${legacy} ]] || { ok "no WD tunnel left to retire"; return ${RC}; }
    local proven=no
    for u in ${units}; do
        toml=$(rac_toml "${u}"); rac_proxy_running "${toml}"; case $? in
            0) ok "${u}: frpc reports the ssh proxy running"; proven=yes ;;
            2) warn "${u}: frpc has no admin API to ask" ;;
            *) bad "${u}: frpc does not report the ssh proxy running" ;;
        esac
    done
    if [[ ${arrived} =~ ^sigmond-rac ]]; then
        ok "you are logged in over ${arrived}: sigmond's tunnel works end to end"; proven=yes
    elif grep -qxF "${arrived}" <<< "${legacy}"; then
        die "this session rides on ${arrived}.  Log in over sigmond's tunnel (gateway port ${port:-?}) and rerun."
    else
        [[ ${arrived} == direct ]] && log "this session is not over any tunnel; sigmond's tunnel is proven only by frpc's report"
        [[ ${arrived} == unknown ]] && warn "cannot tell which tunnel carries this session (tmux/screen?)"
    fi
    [[ ${proven} == yes && ${RC} == 0 ]] || die "sigmond's tunnel is not proven; the WD tunnel stays"
    confirm "Stop and disable $(echo ${legacy}) (the WD tunnel) on $(hostname)?" || die "not confirmed"
    for u in ${legacy}; do
        run sudo -n systemctl disable --now "${u}"
        [[ -d ${BUNDLE} && ${DRY_RUN} != yes ]] && echo "${u}" >> "${BUNDLE}/${RAC_LEGACY_LIST}"
    done
    [[ -z $(legacy_rac_units) || ${DRY_RUN} == yes ]] && ok "WD tunnel retired; restore re-enables it" || bad "a WD tunnel is still enabled or running"
    [[ -d ${BUNDLE} ]] || warn "no bundle here, so restore will not know to re-enable: $(echo ${legacy})"
    [[ ${RC} == 0 ]] && mark RAC_CUTOVER
    return ${RC}
}

check_rac() {   ### verify: the dashboard's login exists here; one tunnel, not two
    local units u toml meta port user
    units=$(sigmond_rac_units)
    if [[ -z ${units} ]]; then
        [[ -n $(legacy_rac_units) ]] && ok "remote access over the WD tunnel ($(echo $(legacy_rac_units)))" \
            || warn "no RAC tunnel running: no remote way in"
        return 0
    fi
    for u in ${units}; do
        toml=$(rac_toml "${u}"); meta=$(rac_ssh_meta "${toml}"); read -r port user <<< "${meta}"
        if [[ -n ${user} && ${user} != - ]] && id -u "${user}" >/dev/null 2>&1; then
            ok "${u}: dashboard login ${user}@gw port ${port}"
        else bad "${u}: dashboard login '${user:-}' is no account here ($0 rac fixes it)"; fi
    done
    [[ -n $(legacy_rac_units) ]] && warn "both sigmond's and the WD tunnel run ($(echo $(legacy_rac_units))): '$0 rac' retires the WD one"
    return 0
}

### ================================================================= check
### Which hosts can take sigmond: prints tested, newer (another release above the floor, untried: warn, never block) or
### no.  Ubuntu 26.04 was refused here only because nobody had added it (K9TRV 2026-12-28); a full install passed on
### 26.04.1 the same day.
os_support() {   ### $1 = os-release ID, $2 = VERSION_ID
    case "$1:$2" in
        debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) echo tested; return ;;
    esac
    local floor
    case "$1" in debian) floor=1200 ;; ubuntu) floor=2204 ;; *) echo no; return ;; esac
    ### 26.10 -> 2610, 14 -> 1400; Debian testing has no VERSION_ID, which is newer than any release
    [[ -z $2 && $1 == debian ]] && { echo newer; return; }
    [[ $2 =~ ^([0-9]+)(\.([0-9]+))?$ ]] || { echo no; return; }
    (( 10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[3]:-0} >= floor )) && echo newer || echo no
}

cmd_check() {
    LOG=/dev/null
    log "### wd-to-sigmond check on $(hostname) — read-only"
    . /etc/os-release
    log "os: ${PRETTY_NAME}, kernel $(uname -r), $(ncpus) CPUs: $(lscpu | sed -n 's/^Model name: *//p')"
    case "$(os_support "${ID}" "${VERSION_ID:-}")" in
        tested) ok "OS ${PRETTY_NAME} is one sigmond's bare-metal guide supports" ;;
        newer)  warn "OS ${PRETTY_NAME} is not one we have tested (Debian 12/13, Ubuntu 22.04/24.04/26.04): it will probably work, but nobody has checked" ;;
        *)      bad "OS ${PRETTY_NAME} is not one sigmond's bare-metal guide supports (Debian 12 or later, Ubuntu 22.04 or later)" ;;
    esac
    local arch kiwi=no ka9q=no; arch=$(dpkg --print-architecture 2>/dev/null)     ### not uname: a 64-bit kernel can run a 32-bit system
    [[ -f ${WD_HOME}/wsprdaemon.conf ]] && { wd_uses_kiwi && kiwi=yes; wd_uses_ka9q && ka9q=yes; }
    case ${arch} in
        amd64) ok "x86-64" ;;
        arm64) if [[ ${ka9q} == yes ]]; then warn "64-bit ARM with an RX888: nobody has converted one; KiwiSDR stations on ARM are what was tested"
               else ok "64-bit ARM$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0' | sed 's/^/: /')"; fi ;;
        *)     bad "${arch:-$(uname -m)} system: sigmond needs 64-bit (amd64 or arm64). A Raspberry Pi 3 or later can run the 64-bit Raspberry Pi OS" ;;
    esac
    [[ $(mem_mb) -ge 1000 ]] || warn "$(mem_mb) MB of memory: enough for a Kiwi or two (a 512 MB Pi Zero ran 8 channels), but the decoders build slowly"

    [[ -f ${WD_HOME}/wsprdaemon.conf ]] && ok "wsprdaemon.conf at ${WD_HOME}" || bad "no ${WD_HOME}/wsprdaemon.conf"
    local rid grid
    rid=$(wd_reporter_id); grid=$(wd_reporter_grid)
    log "reporter from wsprdaemon.conf: '${rid:-?}' grid '${grid:-?}' (override with install --reporter/--grid)"

    local rx; rx=$(lsusb | grep -cE '04b4:00f[13]')
    if [[ ${rx} -ge 1 ]]; then ok "${rx} RX888 on USB"
    elif [[ ${kiwi} == yes && ${ka9q} == no ]]; then ok "no RX888: this station uses only KiwiSDRs"
    else bad "no RX888 on USB, and WSPR_SCHEDULE does not use only KiwiSDRs: this script converts stations with a local RX888, KiwiSDRs or both"
    fi
    [[ ${rx} -ge 1 && ${kiwi} == yes && ${ka9q} == no ]] && warn "WSPR_SCHEDULE uses only KiwiSDRs, so the RX888 is left out of the conversion"
    [[ ${rx} -gt 1 ]] && warn "${rx} RX888s: multi-radiod stations were never converted this way; plan each radiod by hand"
    local d
    for d in /sys/bus/usb/devices/*; do
        [[ $(cat "${d}/idVendor" 2>/dev/null) == 04b4 ]] || continue
        [[ $(cat "${d}/speed") == 5000 ]] && ok "RX888 $(basename "${d}") at 5 Gbps" || warn "RX888 $(basename "${d}") at $(cat "${d}/speed") Mbps"
    done

    ### What the WD conf runs that sigmond will NOT reproduce
    [[ ${kiwi} == yes ]] && check_kiwis
    grep -vE '^[[:space:]]*#' "${WD_HOME}/wsprdaemon.conf" 2>/dev/null | grep -qE '[" ]MERG_[^ ,]*,' \
        && warn "WSPR_SCHEDULE uses a MERG_ receiver: sigmond has no merge here; each receiver in it reports its own spots"
    [[ ${kiwi}:${ka9q} != yes:no ]] && grep -vE '^[[:space:]]*#' "${WD_HOME}/wsprdaemon.conf" 2>/dev/null | grep -qE 'WWV(B|_[0-9])|CHU' \
        && log "  INFO  WWV/GRAPE recording in use: install adds hf-timestd to take it over; re-enroll PSWS ids"

    ### Things that bit KJ6MKI
    if [[ ${ID}:${VERSION_ID} == ubuntu:22.04 ]] && ! dpkg -s python3.11-dev >/dev/null 2>&1; then
        warn "python3.11-dev missing: hf-timestd's systemd-python needs Python.h (prep installs it)"
    fi
    [[ -f ${WD_MANAGER_AFFINITY} ]] && warn "WD manager CPUAffinity $(sed -n 's/^CPUAffinity=//p' "${WD_MANAGER_AFFINITY}") in ${WD_MANAGER_AFFINITY}: would let every unpinned process onto sigmond's radiod cores (prep removes it)"
    systemctl is-enabled -q irqbalance 2>/dev/null && warn "irqbalance enabled: it would undo sigmond's IRQ placement (post masks it)"
    local u
    for u in wd-cpu-freq wd-resctrl wd-irq-affinity; do
        systemctl is-enabled -q "${u}" 2>/dev/null && log "  INFO  ${u} enabled (prep disables it and undoes what it applied)"
    done
    ip -4 -o addr show scope global | awk '{print $4}' | grep -vqE '^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)' \
        && warn "a public IPv4 address is on this host: smd bringup refuses until /etc/sigmond/allow-public-ip exists"
    local free_gb; free_gb=$(df -BG --output=avail /opt | tail -1 | tr -dc 0-9)
    local want_gb=20; [[ ${kiwi} == yes && ${ka9q} == no ]] && want_gb=8      ### measured 2027-01-01: 4.2 GB without radiod
    [[ ${free_gb} -ge ${want_gb} ]] && ok "${free_gb} GB free under /opt" || bad "${free_gb} GB free under /opt: want ${want_gb}+"
    [[ ${kiwi}:${ka9q} != yes:no ]] && wd_recorded_wwv && check_wwv_space
    ### legacy-RAC hosts (WD <= 3.4.5, e.g. VK5ARG) run the untemplated wd-remote-access.service, not wd-remote-access@gw*
    local tunnels; tunnels=$(systemctl list-units --no-legend --plain 'wd-remote-access@*' 'wd-remote-access.service' | awk '$4=="running"{print $1}' | tr '\n' ' ')
    [[ -n ${tunnels} ]] && ok "RAC tunnels running (kept throughout): ${tunnels}" || warn "no wd-remote-access tunnel running: you may lose remote access"
    ### Sigmond's hs-uploader sends WSPR/FT spots to gw1/gw2 by SFTP as the reporter; WD <= 3.3 used FTP and has no account
    local login=${rid//\//_}   ### hs-uploader logs in as its call with '/' made '_', never as the tar 'sender'
    log "  INFO  Sigmond uploads to gw1+gw2 by SFTP as '${login:-<reporter>}'.  handover gets that login working before it"
    log "        stops WD, and stops there if it cannot ('$0 login' does only that, at any time)"
    ### K9TRV-2 (2026-12-31) uploaded as K9TRV_2; the gateways also had a K9TRV-2, but it was the RAC tunnel's, with another key
    local wd_logins; wd_logins=$(wd_upload_logins)
    [[ -n ${login} && -n ${wd_logins} ]] && ! grep -qxF "${login}" <<< "${wd_logins}" \
        && log "  INFO  WD's own uploads log in as '$(paste -sd' ' - <<< "${wd_logins}")'; that account is not used after the conversion"
    ### channels the operator added to WD's radiod conf (HF APRS, SSTV, ...): sigmond's fresh conf has none of them
    if [[ -d ${LEGACY_RADIO} ]]; then report_custom_channels "${LEGACY_RADIO}"; else report_custom_channels /etc/radio; fi
    check_wd_name_users "$(hostname)-status.local (sigmond names it after its radiod instance, normally the host name)"
    [[ -d ${SIGMOND_BASE}/sigmond ]] && log "  INFO  sigmond already present at ${SIGMOND_BASE}/sigmond"
    if dpkg-query -W ka9q-radio >/dev/null 2>&1; then
        log "  INFO  radiod is the ka9q-radio Debian package ($(dpkg-query -W -f='${Version}' ka9q-radio)), run by ka9q-radio@<device>"
        log "        $( [[ -e ${KA9Q_AUTOSTART} ]] && echo "with udev autostart on: handover sets ${KA9Q_AUTOSTART} aside" || echo "udev autostart off")"
        log "        sigmond then runs radiod@<inst> from its own checkout; the package stays installed (restore uses it)"
    fi
    systemctl is-enabled -q hfdl.service 2>/dev/null && log "  INFO  dumphfdl (hfdl.service) in use: install $(
        hfdl_unsuited_cpu && echo "will NOT carry it over (5500U: not enough CPU)" || echo "adds hfdl-recorder")"
    log "legacy units found:"; legacy_units | sort -u | sed 's/^/    /'
    [[ ${RC} == 0 ]] && log "CHECK: no blockers" || log "CHECK: blockers above"
    return ${RC}
}

### ================================================================= bundle
cmd_bundle() {
    local stamp; stamp=$(date -u +%Y%m%dT%H%M%SZ)
    BUNDLE=${WORK_ROOT}/bundle-${stamp}
    [[ -e ${BUNDLE} ]] && die "${BUNDLE} exists"
    mkdir -p "${BUNDLE}" && cd "${BUNDLE}" || die "cannot create ${BUNDLE}"
    LOG=${BUNDLE}/bundle.log
    log "### bundle: ${BUNDLE}"
    local p paths
    tar_if() {   ### $1 = tar name, rest = paths relative to / ; skips the ones that do not exist
        local name=$1; shift
        paths=(); for p in "$@"; do [[ -e /${p} ]] && paths+=("${p}"); done
        [[ ${#paths[@]} -gt 0 ]] || { log "  (nothing for ${name})"; return 0; }
        sudo -n tar -cpf "${name}" -C / "${paths[@]}" || die "tar ${name} failed"
        log "  ${name}: ${paths[*]}"
    }
    tar_if etc-radio.tar             etc/radio
    tar_if etc-wsprdaemon.tar        etc/wsprdaemon
    tar_if etc-systemd-system.tar    etc/systemd/system etc/systemd/system.conf.d
    tar_if etc-cron.tar              etc/cron.d etc/cron.daily etc/logrotate.d
    tar_if etc-udev.tar              etc/udev/rules.d
    tar_if etc-misc.tar              etc/sysctl.d etc/default/watchdog etc/modprobe.d etc/wd-cpu-plan.conf etc/default/grub etc/default/grub.d
    tar_if etc-fftw.tar              etc/fftw
    tar_if etc-wd-remote-access.tar  etc/wd-remote-access
    [[ -f etc-wd-remote-access.tar ]] && sudo -n chmod 600 etc-wd-remote-access.tar
    tar_if usr-local.tar             usr/local/bin usr/local/sbin usr/local/lib usr/local/share/ka9q-radio usr/local/share/ka9q-web
    tar_if var-lib-ka9q-radio.tar    var/lib/ka9q-radio/wisdom var/lib/ka9q-radio/fft.log var/lib/ka9q-radio/save
    ### Glob straight into an array.  With nullglob on, `ls -d <glob>` that matches nothing runs a bare `ls -d`,
    ### which prints ".", and tar archived the whole home (VY0ERC 2026-12-10: 179 GB, stopped at 30 GB).
    local wd_parent wd_base conf_files
    wd_parent=$(dirname "${WD_HOME}"); wd_base=$(basename "${WD_HOME}")
    conf_files=( "${wd_base}/wsprdaemon.conf" )
    for p in "${WD_HOME}"/wsprdaemon.conf.bak*; do conf_files+=( "${wd_base}/${p##*/}" ); done
    tar -cpf home-config.tar -C "${wd_parent}" "${conf_files[@]}" || die "home-config.tar failed"
    {
        echo "# captured $(date -u +%FT%TZ) on $(hostname), $(uptime -p)"
        echo "## os"; . /etc/os-release; echo "${PRETTY_NAME} $(uname -r)"; cat /proc/cmdline
        echo "## wsprdaemon tree"; git -C "${WD_HOME}" log -1 --format='%H %cd %s' 2>&1; git -C "${WD_HOME}" remote get-url origin 2>&1
        echo "## radiod binary"; ls -la /usr/local/sbin/radiod 2>&1; sha256sum /usr/local/sbin/radiod 2>&1
        echo "## packaged radiod"; dpkg-query -W ka9q-radio 2>&1; ls -la /usr/sbin/radiod 2>&1
        echo "## ka9q-radio udev autostart"; ls -la "${KA9Q_AUTOSTART}" 2>&1
        echo "## lsusb"; lsusb
        echo "## crontab $(id -un)"; crontab -l 2>&1
        echo "## crontab root"; sudo -n crontab -l 2>&1
        echo "## PID 1 affinity"; grep Cpus_allowed_list /proc/1/status
        echo "## irqbalance"; systemctl is-enabled irqbalance 2>&1
        echo "## resctrl"; for s in /sys/fs/resctrl/schemata /sys/fs/resctrl/*/schemata; do echo "${s}: $(cat "${s}")"; done
    } > state.txt
    systemctl list-unit-files --no-pager --no-legend > unit-files.txt
    systemctl list-units --all --no-pager --no-legend > units-all.txt
    local u
    : > unit-state.txt
    for u in $(legacy_units | sort -u); do
        printf '%-44s enabled=%-10s active=%s\n' "${u}" "$(systemctl is-enabled "${u}" 2>&1)" "$(systemctl is-active "${u}" 2>&1)" >> unit-state.txt
    done
    ### start order for restore: tuning oneshots, radiod, the WD supervisor, then the rest
    { grep -E '^wd-(cpu-freq|resctrl|irq-affinity)' unit-state.txt; grep -E "${RADIOD_UNIT_RE}" unit-state.txt
      grep -E '^wsprdaemon\.' unit-state.txt; grep -vE '^(wd-(cpu-freq|resctrl|irq-affinity)|radiod@|ka9q-radio@|wsprdaemon\.)' unit-state.txt; } \
        | awk '{print $1}' > legacy-order.txt
    sudo -n sha256sum ./*.tar state.txt unit-files.txt units-all.txt unit-state.txt legacy-order.txt > SHA256SUMS
    sudo -n chown -R "$(id -un)": "${BUNDLE}"; chmod -R go-rwx "${BUNDLE}"
    log "$(du -sh "${BUNDLE}" | cut -f1) in ${BUNDLE}"; cat unit-state.txt
    mark BUNDLED
    log "BUNDLE OK — next: $0 handover"
}

### ================================================================= handover
cmd_handover() {
    need_bundle; LOG=${BUNDLE}/handover.log
    log "### handover — stop and disable the WsprDaemon stack (bundle ${BUNDLE})"
    ensure_gateway_login || die "no working upload login on the gateways (above): WsprDaemon was NOT stopped"
    confirm "Stop and disable WsprDaemon on $(hostname)? Spots stop until sigmond is up." || die "not confirmed"
    local u
    ### supervisor first (its ExecStop kills its own children), radiod last
    ### the ka9q-radio package's udev rule would restart its radiod at the next USB event: take its switch away first
    if [[ -e ${KA9Q_AUTOSTART} ]]; then
        run sudo -n mv "${KA9Q_AUTOSTART}" "${BUNDLE}/"
        log "set aside ${KA9Q_AUTOSTART} (restore puts it back from etc-radio.tar)"
    fi
    for u in wsprdaemon.service $(awk '{print $1}' "${BUNDLE}/unit-state.txt" | grep -vE "^wsprdaemon\.service|${RADIOD_UNIT_RE}") \
             $(awk '{print $1}' "${BUNDLE}/unit-state.txt" | grep -E "${RADIOD_UNIT_RE}"); do
        [[ ${u} =~ ${KEEP_RE} ]] && continue
        [[ ${u} == wd-cpu-freq.service || ${u} == wd-resctrl.service || ${u} == wd-irq-affinity.service ]] && continue   ### prep handles these
        systemctl is-active -q "${u}" && run timeout 300 sudo -n systemctl stop "${u}"
        systemctl is-enabled -q "${u}" 2>/dev/null && run sudo -n systemctl disable "${u}"
    done
    ### WD's crontab entries restart the stack: comment them out (restore puts the crontab back from state.txt)
    if crontab -l 2>/dev/null | grep -qE '^[^#].*wsprdaemon'; then
        crontab -l > "${BUNDLE}/crontab.$(id -un).txt"
        [[ ${DRY_RUN} == yes ]] || crontab -l | sed -E 's/^([^#].*wsprdaemon.*)$/#wd-to-sigmond# \1/' | crontab -
        log "commented the wsprdaemon lines in $(id -un)'s crontab"
    fi
    sleep 3
    local stray
    stray=$( { pgrep -a -x 'radiod|wd-record|pcmrecord|ka9q-web|wd-jt9|pskreporter-sender|decode_ft8|dumphfdl'
               pgrep -af 'wsprdaemon\.sh -A|wd-ft-decode|http\.server 8088'; } 2>/dev/null | grep -vE 'pgrep|wd-to-sigmond|bash -c' )
    [[ -z ${stray} ]] || { log "stray processes:"; echo "${stray}" | tee -a "${LOG}"; RC=4; }
    log "RX888 on USB: $(lsusb | grep -c '04b4:00f')   tunnels: $(systemctl list-units --no-legend --plain 'wd-remote-access@*' | awk '{print $1"="$4}' | tr '\n' ' ')"
    [[ ${RC} == 0 ]] || die "handover incomplete (rc=${RC})"
    mark HANDED-OVER
    log "HANDOVER OK — next: $0 prep"
}

### ================================================================= prep
cmd_prep() {
    need_bundle; need_marker HANDED-OVER; LOG=${BUNDLE}/prep.log
    log "### prep — take WsprDaemon's host tuning off"
    pgrep -x radiod >/dev/null && die "a radiod is still running"

    log "## 1. legacy radiod confs out of sigmond's /etc/radio/radiod@*.conf glob"
    local f leg=/etc/radio.legacy-wd
    run sudo -n install -d -m 2775 "${leg}"
    for f in /etc/radio/radiod@*.conf /etc/radio/radiod@*.conf.d; do run sudo -n mv "${f}" "${leg}/"; done
    ### WD's radiod logged its FFTW misses to fft.log against WD's own (often old, half-size) wisdom. Sigmond reads
    ### that log as misses of the wisdom it installs, and on N6GN5 (2026-12-07) a three-month-old log helped send
    ### bring-up into a full multi-hour replan instead of using the bundled wisdom. Sigmond's radiod writes its own.
    local fl=/var/lib/ka9q-radio/fft.log
    [[ -s ${fl} ]] && run sudo -n mv "${fl}" "${fl}.wd-era-$(date -u +%Y%m%dT%H%M%SZ)"
    ### sigmond 1256c4e+ treats a radiod@ instance with no conf as orphaned and never starts it from start/bringup,
    ### but its ka9q-radio install path still re-enables it: on N6GN4 (2026-12-06) every `smd install` turned
    ### radiod@rx888-wsprdaemon back on, it crash-looped on exit 78 (1,300+ restarts) and tripped bringup's
    ### upload-hold check.  Disabled is not enough: mask each legacy instance; restore unmasks them.
    local u inst reporter; reporter=$(wd_reporter_id)
    for f in "${leg}"/radiod@*.conf; do
        [[ -e ${f} ]] || continue
        inst=$(basename "${f}" .conf); inst=${inst#radiod@}
        [[ ${inst} == "${reporter}" ]] && { log "radiod@${inst} is also sigmond's instance name: not masked"; continue; }
        u=radiod@${inst}.service
        [[ $(systemctl is-enabled "${u}" 2>&1) == masked ]] || run sudo -n systemctl mask "${u}"
        grep -qxF "${u}" "${BUNDLE}/${MASKED_LEGACY}" 2>/dev/null || echo "${u}" >> "${BUNDLE}/${MASKED_LEGACY}"
    done
    [[ -s ${BUNDLE}/${MASKED_LEGACY} ]] && log "masked (restore unmasks): $(echo $(cat "${BUNDLE}/${MASKED_LEGACY}"))"

    log "## 2. stop + disable the wd-* tuning oneshots, then undo what they applied"
    for u in wd-cpu-freq wd-resctrl wd-irq-affinity; do
        systemctl list-unit-files --no-legend "${u}.service" | grep -q . && run sudo -n systemctl disable --now "${u}.service"
    done
    local d
    for d in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
        [[ ${DRY_RUN} == yes ]] || sudo -n sh -c "cat ${d}/cpuinfo_max_freq > ${d}/scaling_max_freq; cat ${d}/cpuinfo_min_freq > ${d}/scaling_min_freq"
    done
    log "scaling_max_freq now: $(cat /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_max_freq | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
    mountpoint -q /sys/fs/resctrl && run sudo -n umount /sys/fs/resctrl

    log "## 3. WD's systemd manager CPUAffinity (it kept WD's radiod cores clear, and lets everything onto sigmond's)"
    if [[ -f ${WD_MANAGER_AFFINITY} ]]; then
        run sudo -n mv "${WD_MANAGER_AFFINITY}" "${BUNDLE}/"
        run sudo -n systemctl daemon-reexec
        ### daemon-reexec does not widen PID 1 (seen on KJ6MKI); do it and its inheritors by hand
        local old; old=$(awk '/^Cpus_allowed_list/{print $2}' /proc/1/status)
        if [[ ${old} != "$(all_cpus)" ]]; then
            local p n=0
            for p in $(ps -eo pid=); do
                [[ $(awk '/^PPid/{print $2}' /proc/"${p}"/status 2>/dev/null) == 2 ]] && continue
                [[ $(awk '/^Cpus_allowed_list/{print $2}' /proc/"${p}"/status 2>/dev/null) == "${old}" ]] || continue
                [[ ${DRY_RUN} == yes ]] || sudo -n taskset -apc "$(all_cpus)" "${p}" >/dev/null 2>&1 && n=$((n+1))
            done
            log "re-affined ${n} processes from ${old} to $(all_cpus)"
        fi
    fi

    log "## 4. packages sigmond's components build against"
    . /etc/os-release
    if [[ ${ID}:${VERSION_ID} == ubuntu:22.04 ]] && ! dpkg -s python3.11-dev >/dev/null 2>&1; then
        run sudo -n apt-get install -y python3.11-dev || warn "python3.11-dev did not install: hf-timestd will fail its build preflight"
    fi
    ### systemd-python (hamsci-physics, station-web) builds from source against libsystemd. Without the headers both
    ### builds fail, so station-web never starts (:8000 refused) and smd align reports failures (WB7ABP 2026-12-07).
    local p missing=()
    for p in libsystemd-dev pkg-config; do dpkg -s "${p}" >/dev/null 2>&1 || missing+=("${p}"); done
    if (( ${#missing[@]} )); then
        run sudo -n apt-get install -y "${missing[@]}" || warn "${missing[*]} did not install: hamsci-physics and station-web will fail to build"
    fi
    mark PREPPED
    log "PREP OK — next: $0 install"
}

### ================================================================= install
### Sigmond seeds FFTW wisdom only from a bundle whose sidecar names this exact CPU model. A sidecar-less
### /etc/fftw/wisdomf on a repo install is judged 'fresh' and replanned from scratch: hours with the station
### silent (N6GN4's 5500U, 2026-12-06: ~4 h). On a WD station that file was planned on THIS host by WD's own
### wisdom service, for the same radiod at the same sample rate. So when sigmond ships no bundle for this CPU,
### mark WD's file adopted (the same sidecar sigmond writes for an image's baked wisdom): bring-up then only tops
### up sizes radiod reports missing. Where a bundle exists, leave it alone and let sigmond seed the bundle.
### `smd admin wisdom plan` remeasures everything later, at a time that suits the operator.
adopt_wd_wisdom() {
    local wf=/etc/fftw/wisdomf sc=/etc/fftw/wisdomf.cpu bdir=${SIGMOND_BASE}/sigmond/wisdom model s
    [[ -s ${wf} ]] || { log "no WD-era ${wf}: sigmond seeds or plans wisdom itself"; return 0; }
    [[ -e ${sc} ]] && { log "${sc} already exists: wisdom left to sigmond"; return 0; }
    model=$(sed -n 's/^model name[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo | head -1)
    [[ -n ${model} ]] || { warn "no CPU model in /proc/cpuinfo: WD wisdom not adopted"; return 0; }
    [[ -d ${bdir} ]] || { warn "${bdir} missing: WD wisdom not adopted"; return 0; }
    for s in "${bdir}"/wisdomf-*.cpu; do
        [[ -f ${s} ]] || continue
        if grep -qxF "model=${model}" "${s}" || [[ $(head -1 "${s}") == "${model}" ]]; then
            log "sigmond bundles wisdom for '${model}' ($(basename "${s}" .cpu)): it seeds that, WD's file is not adopted"
            return 0
        fi
    done
    log "sigmond has no wisdom bundle for '${model}': adopting WD's ${wf} ($(stat -c %s "${wf}") B, planned on this host)"
    printf 'model=%s\nplanned_profiles=\nadopted=legacy-image\n# wd-to-sigmond %s: WD-era wisdom planned on this host; no sigmond bundle for this CPU\n' \
        "${model}" "$(date -u +%FT%TZ)" | run sudo -n tee "${sc}" >/dev/null
}

### HFDL does not fit on a Ryzen 5 5500U.  Its L3 is split between two 3-core CCXs: radiod gets one to itself, so every
### other service shares the 6 CPUs of the other.  K6FOD (2026-12-15): hfdl-recorder took ~1.4 of them, left them 4%
### idle and still lost packets itself; stopping it brought them back to ~20% idle.
hfdl_unsuited_cpu() { grep -qE '^model name.*[[:space:]]5500U([[:space:]]|$)' "${CPUINFO:-/proc/cpuinfo}"; }

finish_hf_timestd() {   ### the first `smd install hf-timestd` stops half way; complete it now that its config exists
    ### hf-timestd's installer defers phases 5-8 when there is no config ("re-run to install systemd units + start
    ### services"), and config init does not rerun it.  K6FOD (2026-12-15) was left with no metrology channels and no
    ### HPPS refclock in chrony, so timestd-chrony-monitor failed every 5 minutes.
    local conf=/etc/hf-timestd/timestd-config.toml
    run sg sigmond -c "${SMD} install hf-timestd --yes" || warn "hf-timestd's second install pass failed: read ${LOG}"
    ### the template's "rtp" profile turns metrology, L2 calibration and fusion OFF, which sigmond expects on
    run sudo -n "${SIGMOND_BASE}/hf-timestd/venv/bin/python3" -m hf_timestd profile set full --config "${conf}" \
        || warn "could not set hf-timestd's service profile to full in ${conf}"
    run sudo -n systemctl restart chrony    ### chronyd reads refclocks only at start
    run sg sigmond -c "${SMD} start hf-timestd" || warn "hf-timestd did not fully start: smd status"
}

cmd_install() {
    need_bundle; need_marker PREPPED; LOG=${BUNDLE}/install.log
    REPORTER=${REPORTER:-$(wd_reporter_id)}
    GRID=${GRID:-$(wd_reporter_grid)}
    CALLSIGN=${CALLSIGN:-$(echo "${REPORTER}" | sed 's|[/-].*||')}
    [[ -n ${REPORTER} && -n ${GRID} ]] || die "reporter/grid unknown: pass --reporter and --grid"
    log "### install — sigmond for reporter ${REPORTER}, grid ${GRID}, callsign ${CALLSIGN}, profile ${PROFILE}"
    if [[ ! -d ${SIGMOND_BASE}/sigmond/.git ]]; then
        run sudo -n mkdir -p "${SIGMOND_BASE}"
        run sudo -n chown "$(id -un)" "${SIGMOND_BASE}"
        run git clone https://github.com/HamSCI/sigmond "${SIGMOND_BASE}/sigmond"
    else
        log "sigmond already cloned; leaving it as is"
    fi
    ### Run install.sh whenever smd is missing, not only right after the clone: an install.sh that failed
    ### (VY0ERC 2026-12-10: an esm.ubuntu.com 500 on one .deb) left the clone behind, and the rerun then
    ### skipped install.sh and died at 'smd: not found'.
    if [[ ! -x /usr/local/bin/smd ]]; then
        ( cd "${SIGMOND_BASE}/sigmond" && run ./install.sh ) || die "sigmond install.sh failed: rerun install (it retries install.sh until smd exists)"
    fi
    if wd_kiwi_only; then
        install_kiwi_only
        mark INSTALLED
        log "INSTALL OK — next: $0 post"
        return 0
    fi
    adopt_wd_wisdom
    ### bring-up runs in a new group context: install.sh just added us to the sigmond group
    ### always --non-interactive: this is a working station, so everything bring-up would ask is already known.
    ### Without it bring-up interviews for the radiod instance id and antenna whenever stdin is a terminal, and
    ### the prompt sits behind `tee` looking like a hang (N6GN5 2026-12-07). The antenna description WD's radiod
    ### advertised is carried over just below.
    local args=(bringup "${PROFILE}" --reporter "${REPORTER}" --grid "${GRID}" --callsign "${CALLSIGN}" --skip-hardware-check --non-interactive)
    [[ ${DRY_RUN} == yes ]] && args+=(--dry-run)
    log "+ SIGMOND_NO_RAC=1 smd ${args[*]}   (can take up to an hour: radiod plans its FFTs first)"
    sg sigmond -c "SIGMOND_NO_RAC=1 ${SMD} $(printf '%q ' "${args[@]}")" 2>&1 | tee -a "${LOG}"
    local rc=${PIPESTATUS[0]}
    [[ ${rc} == 0 ]] || die "smd bringup exited ${rc}: read ${LOG}; rerun is safe (bring-up is idempotent)"
    fix_radiod_description
    if wd_uses_kiwi; then
        log "## the station's KiwiSDRs: one wspr-recorder instance each"
        seed_station || warn "cannot name the uploader in coordination.toml: read ${LOG}"
        install_kiwi_instances
        run sg sigmond -c "${SMD} admin uploader manifest --write --enable" || warn "uploader manifest failed: read ${LOG}"
    fi
    ### never --with-optional for a conversion; add GRAPE timing only where WD recorded WWV
    if wd_recorded_wwv; then
        log "wsprdaemon.conf recorded WWV: adding hf-timestd"
        ### hf-timestd depends on hamsci-physics (editable path dep): install it first (KJ6MKI 2026-11-12)
        run sg sigmond -c "${SMD} install hamsci-physics --yes" || warn "hamsci-physics install failed: read ${LOG}"
        run sg sigmond -c "${SMD} install hf-timestd --yes" || warn "hf-timestd install failed: read ${LOG}"
        run sg sigmond -c "${SMD} config init hf-timestd --non-interactive" || warn "hf-timestd config init failed"
        run sg sigmond -c "${SMD} config init hamsci-physics --non-interactive" || warn "hamsci-physics config init failed (grape-psws stays unrendered without it)"
        finish_hf_timestd
    fi
    ### sigmond enables station-web.service even where the profile does not install station-web: the alias unit names
    ### no User=, so its "service user exists" guard passes and station-web@default fails at every boot (K6FOD
    ### 2026-12-15, "Failed to determine user credentials").  Install and configure it for real.
    if systemctl is-enabled -q station-web.service 2>/dev/null && ! id -u stationweb >/dev/null 2>&1; then
        log "station-web is enabled but was never set up: installing it"
        run sg sigmond -c "${SMD} install station-web --yes" || warn "station-web install failed: read ${LOG}"
        run sg sigmond -c "${SMD} config init station-web --non-interactive" || warn "station-web config init failed"
        run sudo -n systemctl reset-failed station-web.service station-web@default.service
        run sg sigmond -c "${SMD} start station-web" || warn "station-web did not start: journalctl -u station-web@default"
    fi
    ### ka9q-radio installs hfdl.service disabled on every host: only a station that used it gets hfdl-recorder
    if hfdl_unsuited_cpu; then
        grep -qE '^hfdl\.service .*(enabled=enabled|active=active)' "${BUNDLE}/unit-state.txt" \
            && warn "the station ran dumphfdl, but HFDL stays off: a 5500U has too little CPU left for it beside WSPR/FT8"
        ### a rerun, or an install made before this rule, may have left it on
        if [[ -d ${SIGMOND_BASE}/hfdl-recorder ]]; then
            log "5500U: disabling hfdl-recorder"
            run sg sigmond -c "${SMD} stop hfdl-recorder" || warn "hfdl-recorder did not stop: read ${LOG}"
            run sg sigmond -c "${SMD} disable hfdl-recorder" || warn "hfdl-recorder is still enabled: read ${LOG}"
        fi
    elif grep -qE '^hfdl\.service .*(enabled=enabled|active=active)' "${BUNDLE}/unit-state.txt"; then
        log "the station ran dumphfdl (hfdl.service): adding hfdl-recorder, instance ${REPORTER}"
        run sg sigmond -c "${SMD} install hfdl-recorder --yes" || warn "hfdl-recorder install failed: read ${LOG}"
        run sg sigmond -c "${SMD} config init hfdl-recorder --non-interactive" || warn "hfdl-recorder config init failed"
        ### nothing else starts it: bring-up has already run (K6FOD: "enabled in topology, but not running")
        run sg sigmond -c "${SMD} start hfdl-recorder" || warn "hfdl-recorder did not start: read ${LOG}"
        log "  hfdl-recorder's instance must be the reporter (${REPORTER}); remove a placeholder hfdl-recorder@default (KJ6MKI)"
    fi
    mark INSTALLED
    log "INSTALL OK — next: $0 post"
}

### ================================================================= post
fix_checkout_ownership() {
    log "## checkout ownership (git refuses fetch/pull on mixed ownership; KJ6MKI had root and foreign files in .git)"
    local repo owner n
    for repo in "${SIGMOND_BASE}"/*/; do
        [[ -d ${repo}.git ]] || continue
        owner=$(stat -c %U "${repo}")
        if [[ ${owner} == root ]]; then
            run sudo -n chown -R sigmond:sigmond "${repo}"
            continue
        fi
        n=$(sudo -n find "${repo}.git" ! -user "${owner}" | wc -l)
        [[ ${n} -gt 0 ]] && run sudo -n chown -R --reference="${repo}" "${repo}.git"
    done
}

fix_ft_ssrc_collisions() {
    ### WD's radiod template carries 40.680 MHz in both [FT8] and [FT4].  The same frequency with the same
    ### preset/rate/encoding hashes to ONE ssrc in ka9q-python, which silently keeps one mode (FT4 won on
    ### KJ6MKI, so 8 m FT8 never decoded).  FT8 is the mode on those channels: drop the frequency from FT4.
    log "## FT4/FT8 SSRC collisions in psk-recorder config"
    local dup conf
    for dup in $(${SMD} status 2>&1 | strip_ansi | sed -n 's/.*SSRC collision: FT4 \([0-9]*\) Hz duplicates FT8.*/\1/p' | sort -u); do
        local pretty; pretty=$(printf '%d' "${dup}" | sed -E ':a;s/^([0-9]+)([0-9]{3})/\1_\2/;ta')
        for conf in /etc/psk-recorder/*.toml; do
            [[ ${conf} == *.toml ]] || continue
            grep -q '^\[radiod\.ft4\]' "${conf}" || continue
            run sudo -n cp -a "${conf}" "${conf}.wd-to-sigmond-$(date -u +%Y%m%d)"
            [[ ${DRY_RUN} == yes ]] && continue
            ### inside the [radiod.ft4] table only: delete the number (with or without _ separators) and say why
            sudo -n python3 - "${conf}" "${dup}" "${pretty}" <<'PY'
import re, sys
path, plain, pretty = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).read().split('\n')
out, in_ft4, changed = [], False, False
pat = re.compile(r'(?<![0-9_])(%s|%s)\s*,?' % (re.escape(plain), re.escape(pretty)))
for line in lines:
    if line.startswith('['):
        in_ft4 = line.strip().startswith('[radiod.ft4]')
    if in_ft4 and not line.lstrip().startswith('#') and pat.search(line.split('#')[0]):
        code, _, comment = line.partition('#')
        code = pat.sub('', code, count=1)
        out.append('# wd-to-sigmond: %s removed from FT4 - same ssrc as the FT8 channel' % pretty)
        if code.strip():
            out.append(code.rstrip() + ('  #' + comment if comment else ''))
        changed = True
        continue
    out.append(line)
if changed:
    open(path, 'w').write('\n'.join(out))
print(('fixed ' if changed else 'no change in ') + path)
PY
        done
        local unit
        for unit in $(systemctl list-units --no-legend --plain 'psk-recorder@*' | awk '{print $1}'); do run sudo -n systemctl restart "${unit}"; done
    done
}

fix_manager_affinity() {
    log "## systemd manager CPUAffinity = sigmond's other pool, so nothing unpinned starts on radiod's cores"
    local other; other=$(other_cpus) || { warn "no radiod drop-in yet: cannot compute the other pool"; return; }
    local want="[Manager]
# written by wd-to-sigmond.sh: radiod owns $(radiod_cpus); everything else defaults to ${other}
CPUAffinity=${other//,/ }"
    if [[ $(cat "${SIGMOND_MANAGER_AFFINITY}" 2>/dev/null) != "${want}" ]]; then
        log "+ write ${SIGMOND_MANAGER_AFFINITY}: CPUAffinity=${other}"
        [[ ${DRY_RUN} == yes ]] || { sudo -n install -d /etc/systemd/system.conf.d; echo "${want}" | sudo -n tee "${SIGMOND_MANAGER_AFFINITY}" >/dev/null; }
    fi
    [[ ${DRY_RUN} == yes ]] || sudo -n taskset -pc "${other}" 1 >/dev/null
    log "PID 1 now: $(awk '/^Cpus_allowed_list/{print $2}' /proc/1/status) (the rest follows at the reboot)"
}

fix_kernel_isolation() {
    log "## kernel isolation: isolcpus + nohz_full + rcu_nocbs on radiod's cores (FFT core included)"
    local topo=/etc/sigmond/topology.toml
    if ! sudo -n grep -q '^write_kernel_isolation *= *true' "${topo}"; then
        if sudo -n grep -q '^\[cpu_affinity\]' "${topo}"; then
            run sudo -n sed -i '/^\[cpu_affinity\]/a write_kernel_isolation = true' "${topo}"
        else
            [[ ${DRY_RUN} == yes ]] || printf '\n[cpu_affinity]\nwrite_kernel_isolation = true\n' | sudo -n tee -a "${topo}" >/dev/null
            log "+ appended [cpu_affinity] write_kernel_isolation = true to ${topo}"
        fi
    fi
    run "${SMD}" admin diag cpu-affinity --apply
    if [[ -f ${GRUB_ISOLATION} ]]; then
        ok "$(grep -o 'isolcpus=[^ "]*' "${GRUB_ISOLATION}") staged in ${GRUB_ISOLATION}"
        grep -q "$(grep -o 'isolcpus=[^ "]*' "${GRUB_ISOLATION}")" /boot/grub/grub.cfg 2>/dev/null || run sudo -n update-grub
    else
        bad "no ${GRUB_ISOLATION} after smd admin diag cpu-affinity --apply"
    fi
    log "## IRQs: irqbalance off, sigmond herds every movable IRQ to the first non-radiod core pair"
    systemctl list-unit-files --no-legend irqbalance.service | grep -q . && ! [[ $(systemctl is-enabled irqbalance 2>&1) == masked ]] \
        && run sudo -n systemctl mask --now irqbalance.service
    for u in sigmond-guest-irq-affinity.service; do
        systemctl is-enabled -q "${u}" 2>/dev/null || run sudo -n systemctl enable --now "${u}"
    done
}

fix_cpu_freq() {
    ### replaces the wd-cpu-freq clocks prep removed: radiod's cores held at their cap (min==max, or the
    ### performance governor), the rest capped (powersave).
    ### On amd-pstate active the cap floors at the nominal clock (KJ6MKI: 1.4 GHz asked, ~2.42 GHz real).
    log "## CPU clocks: smd admin diag cpu-freq --apply (smd-cpu-freq.service re-applies at every boot)"
    run "${SMD}" admin diag cpu-freq --apply
    [[ ${DRY_RUN} == yes ]] && return
    systemctl is-enabled -q smd-cpu-freq.service 2>/dev/null && ok "smd-cpu-freq.service enabled" \
        || bad "smd-cpu-freq.service not enabled: the clock policy will not survive the reboot"
    local c d
    for c in $(expand_cpus "$(radiod_cpus)"); do
        d=/sys/devices/system/cpu/cpu${c}/cpufreq
        log "cpu${c}: $(cat "${d}/scaling_governor") min $(cat "${d}/scaling_min_freq") max $(cat "${d}/scaling_max_freq") kHz"
    done
}

fix_igmp_querier() {
    log "## IGMP querier (130 s root listen; smd elevates itself for --listen)"
    local cls
    cls=$("${SMD}" admin diag net --listen 130 2>&1 | strip_ansi | sed -n 's/^ *Classification: *//p')
    log "network: ${cls:-unknown}"
    if [[ ${cls} == lan-needs-querier* ]]; then
        run "${SMD}" install igmp-querier --yes
        run "${SMD}" admin diag net --listen 130
    fi
}

fix_upload_routing() {
    ### Rob 2026-11-12: a converted station uploads ONLY to the WD servers, as it did under WD.  WD30's
    ### wsprnet-forwarder and the elected pskreporter-forwarder post onward; the station posts nowhere directly.
    log "## uploads go only to the WD servers, which forward to wsprnet.org and pskreporter.info"
    local rid; rid=${REPORTER:-$(wd_reporter_id)}
    [[ -n ${rid} ]] || { bad "no reporter id: cannot set per-instance upload routing"; return; }
    run "${SMD}" config reporters --wsprnet-proxy on
    local psk=yes; kiwi_only_station && psk=no        ### no FT8/FT4 from a Kiwi, so no psk-recorder
    [[ ${psk} == yes ]] && run "${SMD}" config upload psk-recorder "${rid}" --on --via server-merge
    systemctl list-units --all --no-legend --plain 'meteor-scatter@*' | grep -q . \
        && run "${SMD}" config upload meteor-scatter "${rid}" --on --via deposit
    local u
    for u in hs-uploader.service $(systemctl list-units --no-legend --plain 'psk-recorder@*' 'meteor-scatter@*' | awk '{print $1}'); do
        run sudo -n systemctl restart "${u}"
    done
    [[ ${DRY_RUN} == yes ]] && return
    sleep 10
    ### a hand-written legacy /etc/hs-uploader/pipelines.toml is not re-rendered (KJ6MKI): catch a direct wsprnet leg
    sudo -n journalctl -u hs-uploader --since -1min --no-pager -o cat | grep -q 'pipeline(s):.*wsprnet' \
        && bad "hs-uploader still runs a direct wsprnet pipeline: /etc/hs-uploader/pipelines.toml is legacy; set forward_to_wsprnet on the tar transport and drop that pipeline"
    [[ ${psk} == yes ]] || return 0
    sudo -n journalctl -u 'psk-recorder@*' --since -1min --no-pager -o cat | grep -q 'direct PSKReporter uploader disabled' \
        && ok "psk-recorder: server-merge, forward_to_pskreporter=True" || warn "psk-recorder did not confirm server-merge delivery"
}

fix_psws() {
    ### WD's GRAPE ids carry over; the station key must be registered at the PSWS portal by the operator
    systemctl list-unit-files --no-legend timestd-core-recorder.service | grep -q . || return 0
    log "## PSWS / GRAPE: carry over WD's station + instrument ids, then test the GRAPE upload key"
    local sid iid; sid=$(wd_conf_value PSWS_STATION_ID); iid=$(wd_conf_value PSWS_DEVICE_ID)
    if [[ -n ${sid} && -n ${iid} ]]; then
        run sg sigmond -c "${SMD} config psws --station ${sid} --instrument hf-timestd=${iid}"
    elif [[ -z $(psws_station_id) ]]; then
        warn "hf-timestd installed but no PSWS_STATION_ID/PSWS_DEVICE_ID in wsprdaemon.conf: run smd config psws --station Sxxxxxx --instrument hf-timestd=NNN"
        return 0
    fi
    sid=$(psws_station_id); [[ -n ${sid} ]] && carry_psws_key "${sid}"
    check_psws_key warn
}

cmd_post() {
    ### checked before anything changes: a mistyped path must not end in an align to the blessed release
    [[ -z ${MANIFEST} || -r ${MANIFEST} ]] || die "cannot read --manifest ${MANIFEST}"
    need_bundle; need_marker INSTALLED; LOG=${BUNDLE}/post.log
    log "### post — the fixes KJ6MKI needed after bring-up"
    fix_checkout_ownership
    local target=()
    if [[ -n ${MANIFEST} ]]; then
        log "## align every component to the release candidate in ${MANIFEST} (installs nothing new; never sigmond-rac)"
        target=(--manifest "${MANIFEST}")
    else
        log "## align every component to the blessed release (installs nothing new; never sigmond-rac)"
    fi
    run "${SMD}" align ${target[@]+"${target[@]}"} --apply || warn "smd align reported a failure; it names the stale services and the smd restart to run"
    if kiwi_only_station; then
        log "only Kiwis here: no radiod to tune CPUs, clocks or multicast for"
    else
        fix_ft_ssrc_collisions
        fix_manager_affinity
        fix_kernel_isolation
        fix_cpu_freq
        fix_igmp_querier
        fix_custom_channels
    fi

    fix_upload_routing
    log "## uploads: keep the ssh keys WD uploaded with, where the servers know them"
    carry_wd_gateway_key
    fix_psws

    log "## devices sigmond adopted that no client can read"
    if command -v gpsdo-monitor >/dev/null && systemctl is-enabled -q gpsdo-monitor 2>/dev/null; then
        gpsdo-monitor detect 2>&1 | grep -qi 'no leo bodnar\|not supported' && warn "gpsdo-monitor cannot read this GPSDO model; it stays installed (decide per station)"
    fi

    log "## uploads: hs-uploader must read its keys, and the WD gateways must accept its login, before release"
    uploader_keys fix
    log "## uploads: a repo install holds every upload until released"
    local sftp_rc=0; check_wd_sftp warn || sftp_rc=$?
    if [[ ${sftp_rc} == 1 ]]; then
        warn "uploads NOT released: a gateway refuses the login (above).  While held, sigmond keeps WSPR spots 24 h but"
        warn "FT8 only 1 h: get the accounts made, then run '$0 verify' (one login per gateway), which releases them"
        hold_uploads_if_released
    elif [[ ${sftp_rc} == 2 ]]; then
        warn "uploads NOT released: a gateway did not answer (above).  '$0 verify' releases them once both accept the login"
    else
        ### no prompt: this station uploaded under WD and the gateways just accepted its login, so release.
        ### A y/N here answered "no" whenever post ran without a terminal, leaving uploads held (N6GN5 2026-12-07).
        log "WD gateways accept the login: releasing this station's uploads"
        run "${SMD}" sink upload || warn "smd sink upload failed: uploads still held; run 'smd sink upload'"
    fi

    log "## status"
    "${SMD}" status 2>&1 | strip_ansi | grep -E '✓|✗|⚠' | tee -a "${LOG}"
    mark POSTED
    log "POST done (rc=${RC}) — next: $0 reboot   ($(kiwi_only_station && echo "proves that the recorders start by themselves" \
        || echo "activates the kernel isolation; the RX888 must be on USB 3 after it"))"
    return ${RC}
}

### ================================================================= reboot / verify
cmd_reboot() {
    need_bundle; need_marker POSTED; LOG=${BUNDLE}/reboot.log
    confirm "Reboot $(hostname) now?" || die "not confirmed"
    mark REBOOTED
    log "rebooting; after it: $0 verify"
    run sudo -n systemctl reboot
}

verify_radiod_host() {   ### isolation, clocks, IRQs, the RX888 and radiod
    local rc rcpus other
    rcpus=$(radiod_cpus); other=$(other_cpus)
    log "radiod CPUs: ${rcpus:-?}   other pool: ${other:-?}"
    local isol nohz rcu
    isol=$(cat /sys/devices/system/cpu/isolated); nohz=$(cat /sys/devices/system/cpu/nohz_full 2>/dev/null)
    rcu=$(grep -o 'rcu_nocbs=[^ ]*' /proc/cmdline | cut -d= -f2)
    ### sigmond isolates radiod's whole cache partition, not just radiod's own CPUs: on a 5500U (two 3-core CCXs)
    ### radiod runs on 10-11 but smd isolates 6-11 so nothing else shares its L3 (N6GN4, 2026-12-07).  The test is
    ### "the running kernel matches what smd staged, and radiod's CPUs are inside it".
    local want missing
    want=$(grep -o 'isolcpus=[^ "]*' "${GRUB_ISOLATION}" 2>/dev/null | cut -d= -f2)
    missing=$(comm -23 <(expand_cpus "${rcpus}" | sort) <(expand_cpus "${isol}" | sort) | collapse_cpus)
    [[ -n ${isol} && -z ${missing} ]] && ok "isolcpus=${isol} covers radiod CPUs ${rcpus}" || bad "isolated '${isol}' leaves radiod CPUs '${missing}' unisolated"
    if [[ -n ${want} ]]; then
        [[ ${isol} == "${want}" ]] && ok "running isolation matches smd's ${GRUB_ISOLATION}" || bad "isolated '${isol}' != staged '${want}' (reboot pending?)"
    else
        bad "no isolcpus staged in ${GRUB_ISOLATION}"
    fi
    [[ ${nohz} == "${isol}" ]] && ok "nohz_full=${nohz} (FFT core has no tick)" || bad "nohz_full '${nohz}' != isolated '${isol}'"
    [[ ${rcu} == "${isol}" ]] && ok "rcu_nocbs=${rcu}" || bad "rcu_nocbs '${rcu}' != isolated '${isol}'"
    local pid1; pid1=$(awk '/^Cpus_allowed_list/{print $2}' /proc/1/status)
    [[ ${pid1} == "${other}" ]] && ok "PID 1 on ${pid1}" || bad "PID 1 on ${pid1}, want ${other}"

    ### clocks: smd's policy holds radiod's cores at their cap, either min==max or (sigmond v3.96, smd-cpu-governor)
    ### the performance governor with min left at the floor; amd-pstate-epp + performance runs the core at its max.
    ### On a nohz_full core scaling_cur_freq and /proc/cpuinfo go stale (N6GN4 read 400 MHz; perf counted 3.17 GHz),
    ### so judge the policy, not the reading.  smd's own diag is the authority on whether every CPU matches it.
    systemctl is-enabled -q smd-cpu-freq.service 2>/dev/null && ok "smd-cpu-freq.service enabled" || bad "smd-cpu-freq.service not enabled"
    local c d fmin fmax gov
    for c in $(expand_cpus "${rcpus}"); do
        d=/sys/devices/system/cpu/cpu${c}/cpufreq
        fmin=$(cat "${d}/scaling_min_freq" 2>/dev/null); fmax=$(cat "${d}/scaling_max_freq" 2>/dev/null); gov=$(cat "${d}/scaling_governor" 2>/dev/null)
        if [[ -n ${fmin} && ${fmin} == "${fmax}" ]]; then ok "cpu${c} pinned at ${fmax} kHz"
        elif [[ ${gov} == performance ]]; then ok "cpu${c} performance governor, max ${fmax} kHz"
        else bad "cpu${c} floats: governor ${gov:-?} min ${fmin:-?} max ${fmax:-?} kHz"
        fi
    done
    "${SMD}" admin diag cpu-freq 2>&1 | strip_ansi | grep -q 'All CPUs match policy' && ok "smd cpu-freq: all CPUs match policy" \
        || bad "smd cpu-freq: CPUs do not match policy (smd admin diag cpu-freq --apply)"

    ### IRQs: nothing movable on radiod's cores except the kernel-managed per-CPU queues
    systemctl is-active -q irqbalance 2>/dev/null && bad "irqbalance running" || ok "irqbalance not running"
    local d irq eff name on_radiod=""
    for d in /proc/irq/[0-9]*; do
        irq=${d##*/}; eff=$(cat "${d}/effective_affinity_list" 2>/dev/null) || continue
        name=$(awk -v i="${irq}:" '$1==i{print $NF}' /proc/interrupts)
        [[ -n ${name} ]] || continue
        if comm -12 <(expand_cpus "${eff}" | sort) <(expand_cpus "${rcpus}" | sort) | grep -q .; then
            [[ ${name} =~ q[0-9]+$ ]] && continue      ### nvme/nic per-CPU managed queues cannot move (needs isolcpus=managed_irq)
            on_radiod+=" ${irq}:${name}@${eff}"
        fi
    done
    [[ -z ${on_radiod} ]] && ok "no movable IRQ on radiod's cores" || bad "IRQs on radiod's cores:${on_radiod}"

    for d in /sys/bus/usb/devices/*; do
        [[ $(cat "${d}/idVendor" 2>/dev/null) == 04b4 ]] || continue
        [[ $(cat "${d}/idProduct") == 00f1 && $(cat "${d}/speed") == 5000 ]] && ok "RX888 $(basename "${d}") firmware loaded, 5 Gbps" \
            || bad "RX888 $(basename "${d}") product $(cat "${d}/idProduct") at $(cat "${d}/speed") Mbps"
    done
    local u
    for u in $(systemctl list-units --all --no-legend --plain 'radiod@*' | awk '{print $1}'); do
        local inst=${u#radiod@}; inst=${inst%.service}
        if [[ -f /etc/radio/radiod@${inst}.conf ]]; then
            systemctl is-active -q "${u}" && ok "${u} active" || bad "${u} $(systemctl is-active "${u}")"
        else
            systemctl is-active -q "${u}" || systemctl is-enabled -q "${u}" 2>/dev/null && bad "${u} has no /etc/radio conf but is enabled or running"
        fi
    done
}

cmd_verify() {
    ### verify also works on a station converted before this script existed (no bundle): it just keeps no log
    [[ -n ${BUNDLE} ]] || BUNDLE=$(newest_bundle)
    if [[ -d ${BUNDLE} ]]; then LOG=${BUNDLE}/verify-$(date -u +%Y%m%dT%H%M%SZ).log; else LOG=/dev/null; DRY_RUN=yes; fi
    log "### verify $(hostname), up since $(uptime -s)"
    local kiwi_only=no; kiwi_only_station && kiwi_only=yes
    if [[ ${kiwi_only} == yes ]]; then log "only Kiwis here: CPU isolation, clocks, RX888 and radiod are not checked"; else verify_radiod_host; fi
    verify_kiwis
    local u
    systemctl --failed --no-legend --plain | awk '{print $1}' | while read -r u; do [[ -n ${u} ]] && warn "failed unit: ${u}"; done
    ### decoders: sigmond's default jt9/wsprd are the ubersdr builds (persistent shared-memory jt9 under jt9_decode -T)
    local b
    for b in jt9 wsprd; do
        [[ $(readlink -f /usr/local/bin/${b}) == */decoders/ubersdr/${b} ]] \
            && ok "${b} -> ubersdr ($(awk '{print $2}' /usr/local/libexec/sigmond/decoders/ubersdr/.provenance 2>/dev/null | cut -c1-9))" \
            || bad "/usr/local/bin/${b} -> $(readlink -f /usr/local/bin/${b}), not sigmond's ubersdr build"
    done
    local st; st=$("${SMD}" status 2>&1 | strip_ansi)
    echo "${st}" | grep -E '✗|⚠' | while read -r l; do warn "smd status: ${l}"; done
    ### smd prints "no contention" only when its CPU section has no warning at all, so a governor or foreign drop-in
    ### warning hid it (WWV-2: false FAIL).  Contention is a pinned process on radiod's cores or an unenforced radiod unit.
    if [[ ${kiwi_only} == yes ]]; then
        :
    elif echo "${st}" | grep -qE 'overlap radiod cores|radiod unit\(s\) unenforced'; then
        bad "smd reports CPU contention: $(echo "${st}" | grep -oE '[0-9]+ (pinned process\(es\) overlap radiod cores|radiod unit\(s\) unenforced)' | paste -sd ';' -)"
    elif echo "${st}" | grep -q 'radiod cores:'; then
        ok "smd: CPU plan applied, no contention"
    else
        warn "smd status shows no CPU affinity section"
    fi
    echo "${st}" | grep -qE 'lan-capable|single-host-safe' && ok "network: $(echo "${st}" | grep -oE 'lan-capable|single-host-safe' | head -1)"
    ### spots: the recorders log a line per cycle; want some within the last 10 minutes
    local ft wspr
    ft=$(sudo -n journalctl -u 'psk-recorder@*' --since -10min --no-pager -o cat 2>/dev/null | grep -c 'cycle_batcher.*spots')
    wspr=$(sudo -n journalctl -u 'wspr-recorder@*' --since -10min --no-pager -o cat | grep -c 'spot_sink:cycle')
    [[ ${kiwi_only} == yes ]] || { [[ ${ft} -gt 0 ]] && ok "${ft} FT cycles batched in 10 min" || bad "no FT cycles in 10 min"; }
    [[ ${wspr} -gt 0 ]] && ok "${wspr} WSPR cycles in 10 min" || warn "no WSPR cycle in 10 min (wait one 2-min cycle after boot)"
    if ! systemctl list-unit-files --no-legend grape-daily.timer | grep -q .; then
        :
    elif [[ -z $(psws_station_id) ]]; then
        ### the wd profile installs hf-timestd + the timer even where WD never recorded WWV (WB7ABP 2026-12-08)
        log "grape-daily.timer installed but PSWS not enabled: no GRAPE dataset expected, timer state not checked"
    else
        ### smd install starts it since sigmond 6ce1bc5 (KJ6MKI's install, before that, left it inactive)
        systemctl is-active -q grape-daily.timer && ok "grape-daily.timer active (packages each UTC day for PSWS)" || bad "grape-daily.timer inactive: no GRAPE dataset will be built or uploaded (sudo systemctl enable --now grape-daily.timer)"
    fi
    check_wwv_pruning
    check_custom_channels
    local inst; inst=$(sigmond_radiod_instances | head -1)
    check_wd_name_users "${inst:-<instance>}-status.local"
    check_rac
    uploader_keys check
    local sftp_rc=0; check_wd_sftp bad || sftp_rc=$?
    case ${sftp_rc} in
        0) release_uploads_if_held ;;
        1) [[ ${DRY_RUN} == yes ]] || hold_uploads_if_released ;;
        *) log "        no gateway refused the key, so the upload switch is left as it was; run '$0 verify' again" ;;
    esac
    check_psws_key bad
    [[ ${RC} == 0 ]] && { log "VERIFY OK"; mark VERIFIED; } || log "VERIFY found problems (above)"
    return ${RC}
}

### ================================================================= restore
cmd_restore() {
    local check=no
    [[ ${1:-} == --check ]] && check=yes
    need_bundle; LOG=${BUNDLE}/restore-$(date -u +%Y%m%dT%H%M%SZ).log
    log "### restore from ${BUNDLE} ($([[ ${check} == yes ]] && echo CHECK only || echo RESTORE))"
    local bundled_sha; bundled_sha=$(awk '/^[0-9a-f]{64} +\/usr\/local\/sbin\/radiod$/{print $1}' "${BUNDLE}/state.txt")
    local live_sha; live_sha=$(sha256sum /usr/local/sbin/radiod 2>/dev/null | awk '{print $1}')
    log "radiod binary: $([[ ${live_sha} == "${bundled_sha}" ]] && echo same as bundle || echo "differs (live ${live_sha:-missing})")"
    local sig
    sig=$(systemctl list-unit-files --no-legend --no-pager | awk '{print $1}' \
          | grep -E '^(sigmond|smd|hf-timestd|timestd|psk-recorder|wspr-recorder|meteor|hs-uploader|mag-recorder|station-web|gpsdo-monitor|igmp-querier|ka9q-web|grape|hamsci)' | grep -v '@\.')
    sig+=$'\n'$(systemctl list-units --all --no-legend --plain 'radiod@*' 'psk-recorder@*' 'wspr-recorder@*' | awk '{print $1}')
    ### sigmond's RAC tunnel may be the session restore runs in: leave every RAC/link unit running
    sig=$(echo "${sig}" | grep -vE '^sigmond-(rac|link)')
    local legacy_rac=""
    [[ -f ${BUNDLE}/${RAC_LEGACY_LIST} ]] && legacy_rac=$(sort -u "${BUNDLE}/${RAC_LEGACY_LIST}")
    if [[ ${check} == yes ]]; then
        log "sigmond-side units that restore would stop:"; echo "${sig}" | sort -u | grep . | sed 's/^/    /'
        [[ -n ${legacy_rac} ]] && log "WD tunnel(s) '$0 rac' retired, which restore re-enables first: $(echo ${legacy_rac})"
        local m; m=$(systemctl list-unit-files --no-legend --state=masked 'radiod@*' 'ka9q-radio@*' 2>/dev/null | awk '{print $1}')
        [[ -n ${m} ]] && log "masked legacy radiod unit(s) restore unmasks: $(echo ${m})"
        [[ -n $(sigmond_rac_units) ]] && log "sigmond tunnel(s) left running: $(echo $(sigmond_rac_units))"
        local t
        for t in etc-radio etc-systemd-system usr-local; do
            [[ -f ${BUNDLE}/${t}.tar ]] || continue
            log "## ${t}.tar vs live: $(sudo -n tar --diff -f "${BUNDLE}/${t}.tar" -C / 2>&1 | grep -vcE 'Mod time differs$|Uid differs$|Gid differs$') differences"
        done
        return 0
    fi
    confirm "Stop sigmond and put $(hostname) back on WsprDaemon?" || die "not confirmed"
    ### the WD tunnel comes back before anything stops, so a way in survives whatever follows
    for u in ${legacy_rac}; do
        run sudo -n systemctl enable --now "${u}"
        systemctl is-active -q "${u}" && ok "${u} re-enabled" || bad "${u} did not start"
    done
    local u pre=${BUNDLE}/pre-restore-$(date -u +%Y%m%dT%H%M%SZ)
    mkdir -p "${pre}"; echo "${sig}" | sort -u > "${pre}/sigmond-units.txt"
    [[ -d /etc/sigmond ]] && sudo -n tar -cpf "${pre}/etc-sigmond.tar" -C / etc/sigmond
    sudo -n tar -cpf "${pre}/etc-radio.tar" -C / etc/radio 2>/dev/null
    while read -r u; do
        [[ -n ${u} && ! ${u} =~ ${KEEP_RE} ]] || continue
        run sudo -n systemctl stop "${u}"; run sudo -n systemctl disable "${u}"
    done < "${pre}/sigmond-units.txt"
    for f in "${SIGMOND_MANAGER_AFFINITY}" "${GRUB_ISOLATION}"; do [[ -f ${f} ]] && run sudo -n mv "${f}" "${pre}/"; done
    pgrep -x radiod >/dev/null && die "a radiod survived; refusing to restore over it"
    [[ -d /etc/radio ]] && run sudo -n mv /etc/radio "${pre}/etc-radio.live"
    local t
    for t in etc-radio usr-local etc-systemd-system etc-cron etc-udev etc-misc etc-fftw var-lib-ka9q-radio etc-wd-remote-access; do
        [[ -f ${BUNDLE}/${t}.tar ]] && run sudo -n tar --unlink-first -xpf "${BUNDLE}/${t}.tar" -C /
    done
    run tar --unlink-first -xpf "${BUNDLE}/home-config.tar" -C "$(dirname "${WD_HOME}")"
    [[ -f ${BUNDLE}/crontab.$(id -un).txt ]] && run crontab "${BUNDLE}/crontab.$(id -un).txt"
    if [[ -n ${bundled_sha} ]]; then
        live_sha=$(sha256sum /usr/local/sbin/radiod | awk '{print $1}')
        [[ ${live_sha} == "${bundled_sha}" ]] || die "restored radiod ${live_sha} != bundled ${bundled_sha}"
    else
        log "the bundle had no /usr/local/sbin/radiod (a packaged radiod, e.g. /usr/sbin/radiod): not compared"
    fi
    ### prep masked the legacy radiod@ units (sigmond's install re-enables conf-less ones); a bundle made before
    ### that, or a hand-masked unit (N6GN4), has no list: unmask every WD radiod unit the bundle recorded as masked now
    for u in $( { cat "${BUNDLE}/${MASKED_LEGACY}" 2>/dev/null; awk '{print $1}' "${BUNDLE}/unit-state.txt" | grep -E "${RADIOD_UNIT_RE}"; } | sort -u); do
        [[ $(systemctl is-enabled "${u}" 2>&1) == masked ]] && run sudo -n systemctl unmask "${u}"
    done
    run sudo -n systemctl daemon-reload; run sudo -n udevadm control --reload-rules; run sudo -n update-grub
    for u in $(awk '$2=="enabled=enabled"{print $1}' "${BUNDLE}/unit-state.txt"); do run sudo -n systemctl enable "${u}"; done
    for u in $(cat "${BUNDLE}/legacy-order.txt"); do
        grep -q "^${u} .*active=active" "${BUNDLE}/unit-state.txt" || continue
        run timeout 900 sudo -n systemctl start "${u}"
        [[ ${u} =~ ${RADIOD_UNIT_RE} ]] && sleep 5
    done
    for u in $(awk '$3=="active=active"{print $1}' "${BUNDLE}/unit-state.txt"); do
        systemctl is-active -q "${u}" && ok "${u}" || bad "${u} $(systemctl is-active "${u}")"
    done
    log "a reboot drops sigmond's isolcpus from the kernel command line; WD's tuning oneshots were re-enabled above"
    [[ -n $(sigmond_rac_units) ]] && log "sigmond's RAC tunnel still runs ($(echo $(sigmond_rac_units))); once you are in over the WD one: sudo systemctl disable --now $(echo $(sigmond_rac_units))"
    [[ ${RC} == 0 ]] && { log "RESTORE OK"; mark RESTORED; } || log "RESTORE INCOMPLETE"
    return ${RC}
}

### ================================================================= main
[[ ${EUID} == 0 ]] && { echo "run as the WsprDaemon user, not root (smd refuses sudo)"; exit 2; }
CMD=${1:-}; shift || true
while [[ $# -gt 0 ]]; do
    case $1 in
        --bundle)   BUNDLE=$2; shift 2 ;;
        --dry-run)  DRY_RUN=yes; shift ;;
        --yes|-y)   YES=yes; shift ;;
        --profile)  PROFILE=$2; shift 2 ;;
        --reporter) REPORTER=$2; shift 2 ;;
        --grid)     GRID=$2; shift 2 ;;
        --callsign) CALLSIGN=$2; shift 2 ;;
        --manifest) MANIFEST=$2; shift 2 ;;
        --check)    RESTORE_CHECK=--check; shift ;;
        *) echo "unknown option $1"; exit 2 ;;
    esac
done
mkdir -p "${WORK_ROOT}"
case ${CMD} in
    check)    cmd_check ;;
    bundle)   cmd_bundle ;;
    login)    cmd_login ;;
    handover) cmd_handover ;;
    prep)     cmd_prep ;;
    install)  cmd_install ;;
    post)     cmd_post ;;
    reboot)   cmd_reboot ;;
    verify)   cmd_verify ;;
    rac)      cmd_rac ;;
    restore)  cmd_restore "${RESTORE_CHECK:-}" ;;
    *) sed -n '2,/^# Full description/p' "$0"; exit 2 ;;
esac
