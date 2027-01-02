#!/bin/bash
# wd-to-sigmond.sh: KiwiSDR stations and 64-bit ARM.   Run: bash tests/test_wd_to_sigmond_kiwi.sh
# Contacts nothing: curl, sudo, systemctl, lsusb, dpkg and smd are stand-ins.
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1   [$2]"; FAILED=1; fi; }
T=$(mktemp -d); trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/wd" "${T}/etc" "${T}/bundle"
stub() { printf '#!/bin/bash\n%s\n' "$2" > "${T}/bin/$1"; chmod +x "${T}/bin/$1"; }
stub sudo '[[ $1 == -n ]] && shift; exec "$@"'
stub curl 'exit 0'
stub timedatectl 'echo yes'
stub systemctl 'echo "$*" >> "'"${T}"'/systemctl-calls"; [[ $1 == is-active ]]'
stub lsusb 'cat "'"${T}"'/usb" 2>/dev/null'
stub dpkg 'echo "${ARCH:-arm64}"'
stub install 'while [[ $1 == -* ]]; do [[ $1 == -d ]] && { mkdir -p "${@: -1}"; exit; }; [[ $1 == -m ]] && m=$2; shift 2; done; cp "$1" "$2"; chmod "$m" "$2"'
stub journalctl 'echo "INFO:x:kiwisdr:1.2.3.4:8073: $(cat "'"${T}"'/channels") channels obtained"'
export PATH=${T}/bin:${PATH} ARCH=arm64

conf() { cat > "${T}/wd/wsprdaemon.conf"; }
in_script() {   ### run $1 with the script's own functions
    ( export WD_HOME=${T}/wd WSPR_ETC=${T}/etc WD_TO_SIGMOND_ROOT=${T}/root
      source <(sed -e '/^### =* main$/,$d' "${SCRIPT}") >/dev/null
      LOG=/dev/null; BUNDLE=${T}/bundle; eval "$1" ) 2>&1
}
plan() { in_script "kiwi_tool plan ${1:-}" > "${T}/plan"; }
write() { rm -rf "${T}/out"; mkdir "${T}/out"; in_script "kiwi_tool write '$1' ${T}/out ${2:-4000}" > "${T}/keys"; }
toml() { python3 - "$1" "$2" <<'PY'
import sys
try: import tomllib
except ImportError: import tomli as tomllib
d = tomllib.load(open(sys.argv[1], 'rb')); print(eval(sys.argv[2], {'d': d}))
PY
}

### one Kiwi, the schedule in another array as the template has it
conf <<'C'
declare RECEIVER_LIST=(
    "KA9Q_0   wspr-pcm.local     T3ST  CM88mc NULL"       ### defined, never scheduled
    "KIWI_0   10.1.2.3:8073      T3ST  CM88mc NULL"
)
declare WSPR_SCHEDULE_only_kiwi=( "00:00   KIWI_0,80,W2:F2:F5
                                           KIWI_0,40,W2:F2:F5  KIWI_0,20" )
declare WSPR_SCHEDULE=( "${WSPR_SCHEDULE_only_kiwi[@]}" )
C
plan T3ST; write T3ST
check "one Kiwi keeps the station's call" 'grep -qP "^OK\tKIWI_0 at 10.1.2.3:8073 -> reporter T3ST, CM88mc, Kiwi channels 3: 80\(W2:F2:F5\) 40\(W2:F2:F5\) 20\(W2\)$" ${T}/plan'
check "one Kiwi, one fixed schedule: nothing to warn about" '[[ $(wc -l < ${T}/plan) -eq 1 ]]'
check "an unscheduled RX888 does not count" '[[ $(in_script "wd_kiwi_only && echo yes") == yes ]]'
check "no password in the config when WD has NULL" '[[ $(toml ${T}/out/T3ST.toml "d[\"source\"][0][\"password\"]") == "" ]]'
check "a band with no modes gets W2, WD's default" '[[ $(toml ${T}/out/T3ST.toml "d[\"band\"][-1]") == "{'"'frequency': '14095600', 'modes': ['W2']"'}" ]]'
check "1 GB or more: no small-computer settings" '! grep -q WSPR_JT9_MAX_CONCURRENT ${T}/out/T3ST.env'
write T3ST 420
check "under 1 GB: small-computer settings" 'grep -qx WSPR_JT9_MAX_CONCURRENT=1 ${T}/out/T3ST.env'

### two Kiwis, one call, a merge, a password and a noise adjustment
conf <<'C'
RECEIVER_LIST=( "KIWI_0 k0.lan T3ST CM88mc NULL" "KIWI_1 10.1.2.4:8074 T3ST CM88mc se\"cret DEFAULT:-10"
                "KIWI_9 10.1.2.9:8073 T3ST CM88mc NULL" "MERG_A KIWI_0,KIWI_1 T3ST CM88mc NULL" )
WSPR_SCHEDULE=( "00:00 MERG_A,40,W2:F2 KIWI_0,630,W2:F2:F5:F15:F30" )
C
plan T3ST; write T3ST
check "two Kiwis with one call: the second gets /K2" '[[ $(tr "\n" " " < ${T}/keys) == "T3ST T3ST-K2 " ]]'
check "the recorder's id and call are T3ST/K2" '[[ $(toml ${T}/out/T3ST-K2.toml "d[\"instance\"][\"reporter_id\"]") == T3ST=K2 ]] && grep -qx WD_RECEIVER_CALL=T3ST/K2 ${T}/out/T3ST-K2.env'
check "the new name is announced" 'grep -q "^WARN.KIWI_1 will report as T3ST/K2" ${T}/plan'
check "a merge counts for both its Kiwis" '[[ $(toml ${T}/out/T3ST-K2.toml "len(d[\"band\"])") == 1 && $(toml ${T}/out/T3ST.toml "len(d[\"band\"])") == 2 ]]'
check "no port in WD: 8073" '[[ $(toml ${T}/out/T3ST.toml "d[\"source\"][0][\"kiwisdr\"]") == k0.lan:8073 ]]'
check "the password survives its quote" '[[ $(toml ${T}/out/T3ST-K2.toml "d[\"source\"][0][\"password\"]") == "se\"cret" ]]'
check "the plan never shows a password" '! grep -q cret ${T}/plan'
check "a DEFAULT noise adjustment carries over" '[[ $(toml ${T}/out/T3ST-K2.toml "d[\"source\"][0][\"noise_offset_db\"]") == -10.0 ]]'
check "a Kiwi outside the schedule is left out" 'grep -q "^INFO.KIWI_9 is not in WSPR_SCHEDULE" ${T}/plan'
check "the files are private" '[[ -z $(find ${T}/out -type f -perm -040) ]]'

### an RX888 with the same call; a call that already has a slash; one Kiwi under two names
conf <<'C'
RECEIVER_LIST=( "KA9Q_0 wspr-pcm.local T3ST CM88mc NULL" "KIWI_0 10.1.2.3:8073 T3ST CM88mc NULL"
                "KIWI_1 10.1.2.4:8073 CU8/T3ST CM88mc NULL" "KIWI_2 10.1.2.5:8073 CU8/T3ST CM88mc NULL" "KIWI_3 10.1.2.5:8073 CU8/T3ST CM88mc NULL" )
WSPR_SCHEDULE=( "00:00 KA9Q_0,20,W2 KIWI_0,40,W2 KIWI_1,40,W2 KIWI_2,40,W2 KIWI_3,20,W2" )
C
write T3ST
check "beside an RX888 with its call, a Kiwi gets /K1" '[[ $(tr "\n" " " < ${T}/keys) == "T3ST-K1 CU8-T3ST CU8-T3ST-K2 " ]]'
check "a second slash becomes a dash" 'grep -qx WD_RECEIVER_CALL=CU8/T3ST-K2 ${T}/out/CU8-T3ST-K2.env'
check "two names for one Kiwi become one recorder" '[[ $(toml ${T}/out/CU8-T3ST-K2.toml "[b[\"frequency\"] for b in d[\"band\"]]") == "['"'7038600', '14095600'"']" ]]'
check "RX888 and Kiwis: not a Kiwi-only station" '[[ -z $(in_script "wd_kiwi_only && echo yes") && $(in_script "wd_uses_kiwi && echo yes") == yes ]]'

### bands by time of day
conf <<'C'
RECEIVER_LIST=( "KIWI_0 10.1.2.3:8073 T3ST CM88mc NULL 80:-3" )
WSPR_SCHEDULE=( "sunset-01:00 KIWI_0,80,W2 KIWI_0,40,W2" "07:00 KIWI_0,20,W2 KIWI_0,40,W2" "10:00 KIWI_0,10,W2 KIWI_0,40,W2" "12:00 KIWI_0,6,W2 KIWI_0,WWV_10,W0" )
KIWI_AGC_LIST=( "KIWI_0 yes" )
C
plan T3ST; write T3ST
check "no more channels than WD used: the longest-used bands stay" '[[ $(toml ${T}/out/T3ST.toml "[b[\"frequency\"] for b in d[\"band\"]]") == "['"'3568600', '7038600'"']" ]]'
check "the dropped bands are named" 'grep -q "keeps the 2 bands WD used longest (all day) and drops 20 10$" ${T}/plan'
check "WWV, 6 m, AGC and per-band noise are called out" '[[ $(grep -cE "^WARN.*(WWV_10 stop|bands 6 m are outside|KIWI_AGC_LIST|per-band noise)" ${T}/plan) == 4 ]]'

### check: computers and receivers
ck() { in_script "${1:-}cmd_check" > "${T}/check"; }
ck; check "64-bit ARM with only Kiwis passes" 'grep -q "OK    64-bit ARM" ${T}/check && grep -q "no RX888: this station uses only KiwiSDRs" ${T}/check && ! grep -qE "FAIL  (arch|no RX888|armhf)" ${T}/check'
ARCH=armhf ck; check "a 32-bit system is refused" 'grep -q "FAIL  armhf system: sigmond needs 64-bit" ${T}/check'
ARCH=amd64 ck; check "x86-64 passes" 'grep -q "OK    x86-64" ${T}/check'
conf <<'C'
RECEIVER_LIST=( "KA9Q_0 wspr-pcm.local T3ST CM88mc NULL" "KIWI_0 10.1.2.3:8073 T3ST CM88mc NULL" )
WSPR_SCHEDULE=( "00:00 KA9Q_0,20,W2 KIWI_0,40,W2" )
C
ck; check "an RX888 in the schedule but not on USB is a blocker" 'grep -q "FAIL  no RX888 on USB" ${T}/check'
check "an RX888 on ARM gets a warning" 'grep -q "WARN  64-bit ARM with an RX888" ${T}/check'

### install and verify of the instances
keep() { in_script "REPORTER=T3ST; mem_mb() { echo 4000; }; install_kiwi_instances" > "${T}/install"; }
: > "${T}/systemctl-calls"; keep
check "the instance is written, private, enabled and started" '[[ -f ${T}/etc/T3ST-K1.toml && -z $(find ${T}/etc/T3ST-K1.toml -perm -004) && -f ${T}/etc/env/T3ST-K1.env ]] && grep -qx "enable --now wspr-recorder@T3ST-K1.service" ${T}/systemctl-calls'
check "no copy of the passwords is left in the bundle" '[[ -z $(ls ${T}/bundle) ]]'
echo "# mine" >> "${T}/etc/T3ST-K1.toml"; keep
check "a rerun keeps an edited instance" 'grep -q "^# mine" ${T}/etc/T3ST-K1.toml'
ln -s T3ST-K1.toml "${T}/etc/config.toml"
check "the config.toml link is not an instance" '[[ $(in_script kiwi_instances) == T3ST-K1 ]]'
echo "3 of 3" > "${T}/channels"; check "verify: all channels" 'in_script verify_kiwis | grep -q "OK    T3ST-K1: the Kiwi gives all 3 channels"'
echo "2 of 3" > "${T}/channels"; check "verify: some channels" 'in_script verify_kiwis | grep -q "WARN  T3ST-K1: the Kiwi gives 2 of 3"'
echo "0 of 3" > "${T}/channels"; check "verify: no channel" 'in_script verify_kiwis | grep -q "FAIL  T3ST-K1: the Kiwi gives none"'

### swap while building, on a small computer
for c in fallocate mkswap swapon swapoff; do stub ${c} 'echo "${0##*/}" >> "'"${T}"'/swap-calls"; [[ ${0##*/} == fallocate ]] && : > "${@: -1}"; exit 0'; done
swap() { : > "${T}/swap-calls"; printf 'MemAvailable: %s000 kB\nSwapFree: 0 kB\n' "$1" > "${T}/meminfo"
         in_script "export MEMINFO=${T}/meminfo; add_build_swap; ls ${T}/swapfile; $2" > "${T}/swap"; }
export BUILD_SWAP=${T}/swapfile
swap 700 "die stopped"
check "700 MB free: swap is added" '[[ $(tr "\n" " " < ${T}/swap-calls) == "fallocate mkswap swapon swapoff " ]] && grep -qx ${T}/swapfile ${T}/swap'
check "the swap file goes even when install stops" '[[ ! -e ${T}/swapfile ]]'
swap 6000 :; check "plenty of memory: no swap" '[[ ! -s ${T}/swap-calls ]]'
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
