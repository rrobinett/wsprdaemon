#!/bin/bash
# wd-to-sigmond.sh login / handover: a working upload login on gw1+gw2 before WD stops.
# Run: bash tests/test_wd_to_sigmond_gateway_login.sh
# Contacts no server: sudo, sftp and curl are stand-ins; the keys are real.  $T/acct.<host> holds one account:
# "ready" or "norights" on line 1, then its keys.  The fake curl plays the WD server (wsprdaemon_server 2.31.2).
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0; ORIG_PATH=${PATH}
G1=gw1.wsprdaemon.org; G2=gw2.wsprdaemon.org
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1   [$2]"; FAILED=1; fi; }

setup() {   ### a WD station K9TRV-5: id_ed25519 and id_rsa in ~/.ssh, and a RAC key
    T=$(mktemp -d); mkdir -p "${T}/bin" "${T}/home/.ssh" "${T}/home/wsprdaemon" "${T}/work"; : > "${T}/connections"; : > "${T}/uploads"
    export T HOME=${T}/home WD_HOME=${T}/home/wsprdaemon WD_TO_SIGMOND_ROOT=${T}/work RAC_KEY=${T}/rac/id_ed25519
    mkdir "${T}/rac"
    ssh-keygen -q -t ed25519 -N "" -C wd@host -f "${HOME}/.ssh/id_ed25519"
    ssh-keygen -q -t ecdsa -N "" -C wd@host -f "${HOME}/.ssh/id_ecdsa"
    ssh-keygen -q -t ed25519 -N "" -C wd-rac-K9TRV-5 -f "${RAC_KEY}"
    echo 'REPORTER_ID="K9TRV-5"' > "${WD_HOME}/wsprdaemon.conf"
    cat > "${T}/bin/sudo" <<'EOF'
#!/bin/bash
[[ $1 == -n ]] && shift
exec "$@"
EOF
    cat > "${T}/bin/sftp" <<'EOF'
#!/bin/bash
cat >/dev/null
keys=(); dest=""
while [[ $# -gt 0 ]]; do case $1 in -i) keys+=("$2"); shift 2;; -o|-F|-b) shift 2;; -*) shift;; *) dest=$1; shift;; esac; done
h=${dest#*@}; echo "${dest} ${#keys[@]}" >> "$T/connections"
[[ $h == gw1.* && ! -s $T/acct.$h ]] && : > "$T/gw1-banned"
[[ -e $T/down.$h ]] && { echo "ssh: connect to host $h port 22: Connection timed out" >&2; exit 255; }
for k in "${keys[@]}"; do
    if grep -qF "$(ssh-keygen -y -P "" -f "$k" | cut -d' ' -f1,2)" "$T/acct.$h" 2>/dev/null; then
        echo "debug1: Server accepts key: $k ED25519 SHA256:xyz explicit" >&2; echo "Authenticated to $h" >&2
        [[ $(head -1 "$T/acct.$h") == ready ]] && exit 0
        echo "Connection closed" >&2; exit 255
    fi
done
echo "${dest}: Permission denied (publickey)." >&2; exit 255
EOF
    cat > "${T}/bin/curl" <<'EOF'
#!/bin/bash
while [[ $# -gt 0 ]]; do case $1 in -T) f=$2; shift 2;; *) url=$1; shift;; esac; done
[[ -e $T/ftpdown ]] && exit 7
echo "${url##*/}" >> "$T/uploads"; tar -xOf "$f" wsprdaemon/client_upload_info.txt > "$T/info"; tar -tf "$f" > "$T/list"
[[ -e $T/noserver ]] && exit 0
key=$(sed -n 's/^ssh_public_key=//p' "$T/info")
for h in gw1.wsprdaemon.org gw2.wsprdaemon.org; do
    a=$T/acct.$h
    if [[ ! -s $a ]]; then printf 'ready\n%s\n' "$key" > "$a"
    elif grep -qF "$(cut -d' ' -f1,2 <<< "$key")" "$a"; then { echo ready; tail -n +2 "$a"; } > "$a.n"; mv "$a.n" "$a"; fi
done
EOF
    chmod +x "${T}"/bin/*; export PATH=${T}/bin:${ORIG_PATH}
}
load() {
    source <(sed '/^### =* main$/,$d' "${SCRIPT}") >/dev/null
    LOG=/dev/null; DRY_RUN=no; RC=0; WD_SFTP_RETRY_SECS=0; REGISTER_WAIT_SECS=0
}
acct() { local h=$1 s=$2 k; shift 2; { echo "${s}"; for k in "$@"; do cat "${k}.pub"; done; } > "${T}/acct.${h}"; }
go() { ensure_gateway_login > "${T}/out" 2>&1; GOT=$?; }
n() { wc -l < "${T}/$1" | tr -d ' '; }

( setup; load   ### already uploads under this name
  echo "WD_SERVER_USER_LIST=(\"K9TRV-5@${G1}\" \"K9TRV-5@${G2}\")" >> "${WD_HOME}/wsprdaemon.conf"
  acct ${G1} ready "${HOME}/.ssh/id_ecdsa"; acct ${G2} ready "${HOME}/.ssh/id_ecdsa"; go
  check "working login: accepted" '[[ ${GOT} == 0 ]]'
  check "working login: one connection each, nothing registered" '[[ $(n connections) == 2 && $(n uploads) == 0 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### K9TRV-5: the account is the RAC tunnel's
  acct ${G1} norights "${RAC_KEY}"; acct ${G2} norights "${RAC_KEY}"; go
  check "RAC account: ends working" '[[ ${GOT} == 0 ]]'
  check "RAC account: registers the RAC key line unchanged" '[[ $(sed -n "s/^ssh_public_key=//p" ${T}/info) == "$(cat ${RAC_KEY}.pub)" ]]'
  check "RAC account: under the name with its dash" 'grep -qx "reporter_id=K9TRV-5" ${T}/info'
  check "RAC account: no login was refused" '[[ ! -e ${REFUSALS} ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load; go   ### no account at all
  check "no account: made, with the WD user's key" '[[ ${GOT} == 0 ]] && grep -qF "$(cat ${HOME}/.ssh/id_ed25519.pub)" ${T}/info'
  check "no account: one refusal, on gw2; gw1 never sees an unknown name" '[[ $(wc -l < ${REFUSALS}) -eq 1 && ! -e ${T}/gw1-banned ]]'
  check "no account: the tar holds no spots" '[[ $(grep -c "txt$" ${T}/list) == 2 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load; rm "${HOME}"/.ssh/*; rm "${RAC_KEY}"*; go   ### no key either
  check "no key: one is made and registered" '[[ ${GOT} == 0 && -f ${HOME}/.ssh/id_ed25519 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### reinstalled: the account has a key this station lost
  ssh-keygen -q -t ed25519 -N "" -f "${T}/lost"; acct ${G1} ready "${T}/lost"; acct ${G2} ready "${T}/lost"; go
  check "lost key: fails and prints the key for the admin" '[[ ${GOT} == 1 ]] && grep -qF "$(cut -d" " -f2 ${HOME}/.ssh/id_ed25519.pub)" ${T}/out'
  check "lost key: two refusals on gw2, gw1 not contacted" '[[ $(n connections) == 2 ]] && ! grep -q "${G1}" ${T}/connections'
  go; check "lost key: an immediate second run tries no login" '[[ ${GOT} == 1 && $(n connections) == 2 ]]'
  now=$(date +%s); for h in ${G1} ${G2}; do for d in 4000 5000 6000; do echo "$((now-d)) $h K9TRV-5"; done; done > "${REFUSALS}"
  go; check "three refusals in a day: no login" '[[ ${GOT} == 1 && $(n connections) == 2 ]]'
  for h in ${G1} ${G2}; do for d in 90000 91000 92000; do echo "$((now-d)) $h K9TRV-5"; done; done > "${REFUSALS}"
  go; check "a day later it tries again" '[[ $(n connections) -gt 2 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### gw2 has the account and gw1 does not: it is asked for before gw1 is contacted
  acct ${G2} ready "${HOME}/.ssh/id_ecdsa"; go
  check "account only on gw2: made on gw1 first" '[[ ${GOT} == 0 && $(n uploads) == 1 && ! -e ${T}/gw1-banned ]]'
  check "account only on gw2: with the key gw2 knows" 'grep -qF "$(cat ${HOME}/.ssh/id_ecdsa.pub)" ${T}/info'
  exit ${FAILED} ) || FAILED=1

( setup; load; : > "${T}/noserver"; go   ### the WD servers never act on the registration
  check "nothing made: fails without contacting gw1" '[[ ${GOT} == 1 && ! -e ${T}/gw1-banned ]] && ! grep -q "${G1}" ${T}/connections'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### gateways down
  acct ${G1} ready "${HOME}/.ssh/id_ed25519"; acct ${G2} ready "${HOME}/.ssh/id_ed25519"; : > "${T}/down.${G1}"; go
  check "gw1 down: goes on with a warning" '[[ ${GOT} == 0 ]] && grep -q "WARN.*${G1} did not answer" ${T}/out'
  : > "${T}/down.${G2}"; : > "${T}/connections"; : > "${T}/uploads"; go
  check "gw2 down: fails, registers nothing, leaves gw1 alone" '[[ ${GOT} == 1 && $(n uploads) == 0 && ! -e ${REFUSALS} ]] && ! grep -q "${G1}" ${T}/connections'
  exit ${FAILED} ) || FAILED=1

( setup; load; : > "${T}/ftpdown"; go
  check "registration upload fails: says so" '[[ ${GOT} == 1 ]] && grep -q "registration upload .* failed" ${T}/out'
  exit ${FAILED} ) || FAILED=1

( setup; load; DRY_RUN=yes; go
  check "dry run registers nothing" '[[ ${GOT} == 0 && $(n uploads) == 0 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load; : > "${T}/noserver"   ### handover must not stop WD without a login
  need_bundle() { BUNDLE=${T}; }; systemctl() { echo "$*" >> "${T}/systemctl"; }; YES=yes
  ( cmd_handover ) > "${T}/out" 2>&1; rc=$?
  check "handover: no login, WsprDaemon is not stopped" '[[ ${rc} == 3 && ! -e ${T}/systemctl ]] && grep -q "WsprDaemon was NOT stopped" ${T}/out'
  exit ${FAILED} ) || FAILED=1

( setup; load; echo 'REPORTER_ID="AC0G/B1"' > "${WD_HOME}/wsprdaemon.conf"; go
  check "a slash becomes an underscore" 'grep -qx "reporter_id=AC0G_B1" ${T}/info'
  echo 'REPORTER_ID=""' > "${WD_HOME}/wsprdaemon.conf"; go
  check "no reporter: fails" '[[ ${GOT} == 1 ]]'
  exit ${FAILED} ) || FAILED=1
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
