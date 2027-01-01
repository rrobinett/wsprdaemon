#!/bin/bash
# wd-to-sigmond.sh post: WD's own ssh keys carry over to hs-uploader.   Run: bash tests/test_wd_to_sigmond_keys.sh
# Contacts no server: sudo, sftp and systemctl are stand-ins; the keys are real.
# Fake sftp accepts the first offered key whose public half is listed in $T/known.<host>, and logs each connection.
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1   [$2]"; FAILED=1; fi; }

setup() {   ### a fresh station: WD user keys id_ed25519 + id_rsa, and the install's id_ed25519_host
    T=$(mktemp -d); mkdir -p "${T}/bin" "${T}/home/.ssh" "${T}/keys"; : > "${T}/connections"; : > "${T}/restarts"
    export T HOME=${T}/home HSU_KEYS=${T}/keys HSU_MANIFEST=${T}/pipelines.toml
    ssh-keygen -q -t ed25519 -N "" -f "${HOME}/.ssh/id_ed25519"
    ssh-keygen -q -t rsa -b 2048 -N "" -f "${HOME}/.ssh/id_rsa"
    ssh-keygen -q -t ed25519 -N "" -f "${HSU_KEYS}/id_ed25519_host"
    cat > "${HSU_MANIFEST}" <<EOF
[identity]
call = "T3ST"
ssh_key_file = "${HSU_KEYS}/id_ed25519_host"

[[pipeline]]
name = "wspr-wsprdaemon"
ssh_key_file = "not-this-one"
EOF
    cat > "${T}/bin/sudo" <<'EOF'
#!/bin/bash
[[ $1 == -n ]] && shift
[[ $1 == -u ]] && shift 2
exec "$@"
EOF
    cat > "${T}/bin/systemctl" <<'EOF'
#!/bin/bash
[[ $1 == restart ]] && echo "$2" >> "$T/restarts"; exit 0
EOF
    cat > "${T}/bin/install" <<'EOF'
#!/bin/bash
# install -m 600 -o U -g G SRC DST, without root
cp "$7" "$8" && chmod "$2" "$8"
EOF
    cat > "${T}/bin/stat" <<'EOF'
#!/bin/bash
echo staff
EOF
    cat > "${T}/bin/sftp" <<'EOF'
#!/bin/bash
keys=(); dest=""
while [[ $# -gt 0 ]]; do case $1 in -i) keys+=("$2"); shift 2;; -o|-F) shift 2;; -*) shift;; *) dest=$1; shift;; esac; done
echo "${dest} ${#keys[@]}" >> "$T/connections"
for k in "${keys[@]}"; do
    pub=$(ssh-keygen -y -P "" -f "$k" | cut -d' ' -f1,2)
    if grep -qF "${pub}" "$T/known.${dest#*@}" 2>/dev/null; then
        echo "debug1: Server accepts key: $k ED25519 SHA256:xyz explicit" >&2; exit 0
    fi
done
echo "${dest}: Permission denied (publickey)." >&2; exit 255
EOF
    chmod +x "${T}"/bin/*; export PATH=${T}/bin:${ORIG_PATH}
}
ORIG_PATH=${PATH}
known() { cat "$2" >> "${T}/known.$1"; }
### the functions alone: everything above the main section, minus what needs a station
load() {
    source <(sed '/^### =* main$/,$d' "${SCRIPT}") >/dev/null
    LOG=/dev/null; DRY_RUN=no; RC=0
    uploader_user() { id -un; }
    wd_tar_uploads() { echo "$(sed -n 's/^ssh_key_file = "\(.*\)"/\1/p' "${HSU_MANIFEST}" | head -1) T3ST gw1.test gw2.test"; }
}
ident() { sed -n 's/^ssh_key_file = "\(.*\)"/\1/p' "${HSU_MANIFEST}" | head -1; }
PSWS=pswsnetwork.eng.ua.edu

( setup; load   ### K9TRV: gw knows id_rsa, PSWS knows id_ed25519
  known gw1.test "${HOME}/.ssh/id_rsa.pub"; known ${PSWS} "${HOME}/.ssh/id_ed25519.pub"
  cp "${HSU_KEYS}/id_ed25519_host" "${T}/generated"
  carry_wd_gateway_key >/dev/null; carry_psws_key S000999 >/dev/null
  check "K9TRV: identity moves to id_rsa_wsprdaemon" '[[ $(ident) == ${HSU_KEYS}/id_rsa_wsprdaemon ]]'
  check "K9TRV: that key is WD's id_rsa" 'cmp -s ${HOME}/.ssh/id_rsa ${HSU_KEYS}/id_rsa_wsprdaemon'
  check "K9TRV: it comes with its .pub" '[[ $(cut -d" " -f2 ${HSU_KEYS}/id_rsa_wsprdaemon.pub) == $(cut -d" " -f2 ${HOME}/.ssh/id_rsa.pub) ]]'
  check "K9TRV: PSWS key is WD's id_ed25519" 'cmp -s ${HOME}/.ssh/id_ed25519 ${HSU_KEYS}/id_ed25519_host'
  check "K9TRV: the generated key is kept" 'cmp -s ${T}/generated ${HSU_KEYS}/id_ed25519_host.before-wd-*'
  check "K9TRV: one connection to each server" '[[ $(cat ${T}/connections) == "T3ST@gw1.test 3
S000999@'${PSWS}' 3" ]]'
  check "K9TRV: only the identity line changed" '[[ $(diff ${HSU_MANIFEST}.before-wd-key ${HSU_MANIFEST} | grep -c "^>") == 1 ]] && grep -q not-this-one ${HSU_MANIFEST}'
  check "K9TRV: the uploader restarted to read it" '[[ $(cat ${T}/restarts) == hs-uploader.service ]]'
  : > "${T}/connections"; carry_wd_gateway_key >/dev/null
  check "a second run contacts no gateway" '[[ ! -s ${T}/connections ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### a station whose new key is already registered everywhere
  known gw1.test "${HSU_KEYS}/id_ed25519_host.pub"; known ${PSWS} "${HSU_KEYS}/id_ed25519_host.pub"
  before=$(cat "${HSU_MANIFEST}" "${HSU_KEYS}/id_ed25519_host")
  carry_wd_gateway_key >/dev/null; carry_psws_key S000999 >/dev/null
  check "registered new key: nothing changes" '[[ $(cat ${HSU_MANIFEST} ${HSU_KEYS}/id_ed25519_host) == "${before}" && $(ls ${HSU_KEYS} | wc -l) -eq 2 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### nobody knows any key (VK5ARG: no account)
  before=$(cat "${HSU_MANIFEST}" "${HSU_KEYS}/id_ed25519_host")
  carry_wd_gateway_key >/dev/null; carry_psws_key S000999 >/dev/null
  check "all refused: nothing changes" '[[ $(cat ${HSU_MANIFEST} ${HSU_KEYS}/id_ed25519_host) == "${before}" && ${RC} == 0 ]]'
  check "all refused: one try per server" '[[ $(wc -l < ${T}/connections) -eq 2 ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### the gateways know the new key, PSWS knows WD's: the swap must not cut the gateways off
  known gw1.test "${HSU_KEYS}/id_ed25519_host.pub"; known ${PSWS} "${HOME}/.ssh/id_ed25519.pub"
  cp "${HSU_KEYS}/id_ed25519_host" "${T}/generated"
  carry_wd_gateway_key >/dev/null; carry_psws_key S000999 >/dev/null
  check "PSWS swap keeps the gateways' key" 'cmp -s ${T}/generated $(ident) && [[ $(ident) == */id_ed25519_wsprdaemon_gw ]]'
  check "PSWS swap: PSWS gets WD's key" 'cmp -s ${HOME}/.ssh/id_ed25519 ${HSU_KEYS}/id_ed25519_host'
  exit ${FAILED} ) || FAILED=1

( setup; load; DRY_RUN=yes   ### --dry-run writes nothing
  known gw1.test "${HOME}/.ssh/id_rsa.pub"; known ${PSWS} "${HOME}/.ssh/id_ed25519.pub"
  before=$(cat "${HSU_MANIFEST}" "${HSU_KEYS}/id_ed25519_host")
  carry_wd_gateway_key >/dev/null; carry_psws_key S000999 >/dev/null
  check "dry run writes nothing" '[[ $(cat ${HSU_MANIFEST} ${HSU_KEYS}/id_ed25519_host) == "${before}" && $(ls ${HSU_KEYS} | wc -l) -eq 2 && ! -s ${T}/restarts ]]'
  exit ${FAILED} ) || FAILED=1

( setup; load   ### a WD key with a passphrase is no use to a daemon
  ssh-keygen -q -p -P "" -N secret -f "${HOME}/.ssh/id_rsa"
  check "a key with a passphrase is not offered" '[[ $(wd_user_keys) == ${HOME}/.ssh/id_ed25519 ]]'
  exit ${FAILED} ) || FAILED=1
( setup; mkdir "${T}/rac"; export RAC_KEY=${T}/rac/id_ed25519; ssh-keygen -q -t ed25519 -N "" -f "${RAC_KEY}"; load   ### the account is the RAC tunnel's (K9TRV-5)
  known gw1.test "${RAC_KEY}.pub"
  carry_wd_gateway_key >/dev/null
  check "RAC account: hs-uploader gets the RAC key" '[[ $(ident) == ${HSU_KEYS}/id_ed25519_rac ]] && cmp -s ${RAC_KEY} ${HSU_KEYS}/id_ed25519_rac'
  exit ${FAILED} ) || FAILED=1
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
