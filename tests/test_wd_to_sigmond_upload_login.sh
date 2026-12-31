#!/bin/bash
# wd-to-sigmond.sh check: the account WD's uploads use, read from wsprdaemon.conf.   Run: bash tests/test_wd_to_sigmond_upload_login.sh
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0
export WD_HOME; WD_HOME=$(mktemp -d); trap 'rm -rf "${WD_HOME}"' EXIT
source <(sed '/^### =* main$/,$d' "${SCRIPT}") >/dev/null
t() {   ### $1 = name, $2 = conf text, $3 = expected logins on one line
    printf '%s\n' "$2" > "${WD_HOME}/wsprdaemon.conf"
    local got; got=$(wd_upload_logins | paste -sd' ' -)
    if [[ ${got} == "$3" ]]; then echo "ok    $1"; else echo "FAIL  $1: got '${got}', want '$3'"; FAILED=1; fi
}
t "two gateways, one account" 'WD_SERVER_USER_LIST=("K9TRV_2@gw1.wsprdaemon.org" "K9TRV_2@gw2.wsprdaemon.org")' "K9TRV_2"
t "a dash in the account"     'WD_SERVER_USER_LIST=("N3AGE-2@gw1.wsprdaemon.org" "N3AGE-2@gw2.wsprdaemon.org")' "N3AGE-2"
t "the single-server form"    'WD_SERVER_USER="K9TRV@gw1.wsprdaemon.org"  ### was old@gw2' "K9TRV"
t "commented out"             '#WD_SERVER_USER_LIST=("OLD@gw1.wsprdaemon.org")' ""
t "not set"                   'REPORTER_ID="K9TRV"' ""
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
