#!/bin/bash
# wd-to-sigmond.sh: run waits for smd's lock before it calls smd.   Run: bash tests/test_wd_to_sigmond_smd_lock.sh
# flock, sudo and smd are stand-ins: "$T/busy" present = another smd holds the lock; waiting (-w) lets it finish.
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1   [$2]"; FAILED=1; fi; }
T=$(mktemp -d); export T; trap 'rm -rf "${T}"' EXIT
mkdir "${T}/bin"; : > "${T}/lock"
printf '#!/bin/bash\n[[ $1 == -n ]] && shift\nexec "$@"\n' > "${T}/bin/sudo"
cat > "${T}/bin/flock" <<'EOF'
#!/bin/bash
echo "flock $1" >> "$T/calls"
[[ -e $T/busy ]] || exit 0
[[ $1 == -w ]] && { rm "$T/busy"; exit 0; }
exit 1
EOF
cat > "${T}/bin/smd" <<'EOF'
#!/bin/bash
[[ -e $T/busy ]] && { echo "smd: another lifecycle operation is in progress"; exit 1; }
echo "smd $*" >> "$T/calls"
EOF
chmod +x "${T}"/bin/*; export PATH=${T}/bin:${PATH} SMD_LOCK=${T}/lock
source <(sed -e '/^### =* main$/,$d' -e "s|^declare -r SMD=.*|declare -r SMD=${T}/bin/smd|" "${SCRIPT}") >/dev/null
LOG=/dev/null

: > "${T}/calls"; touch "${T}/busy"
run bash -c "${SMD} install hf-timestd --yes" >/dev/null; rc=$?
check "busy: smd runs once the lock is free" '[[ ${rc} == 0 && $(tail -1 ${T}/calls) == "smd install hf-timestd --yes" ]]'
: > "${T}/calls"; run "${SMD}" sink upload >/dev/null
check "free: no wait" '[[ $(cat ${T}/calls) == "flock -n
smd sink upload" ]]'
: > "${T}/calls"; run echo hello >/dev/null
check "another command: the lock is not looked at" '[[ ! -s ${T}/calls ]]'
: > "${T}/calls"; DRY_RUN=yes; run "${SMD}" sink upload >/dev/null
check "dry run: nothing runs" '[[ ! -s ${T}/calls ]]'
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
