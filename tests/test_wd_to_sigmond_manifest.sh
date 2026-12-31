#!/bin/bash
# wd-to-sigmond.sh post: which release it aligns to.   Run: bash tests/test_wd_to_sigmond_manifest.sh
# Touches nothing: every step of post but the align is a stand-in, and so is smd.
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1   [$2]"; FAILED=1; fi; }
T=$(mktemp -d); trap 'rm -rf "${T}"' EXIT
printf '#!/bin/bash\necho "$*" >> "%s/smd-calls"\n' "${T}" > "${T}/smd"; chmod +x "${T}/smd"
echo x > "${T}/v9.manifest.txt"

post() {   ### $1 = MANIFEST; runs post with the script's own align code
    : > "${T}/smd-calls"
    ( source <(sed -e '/^### =* main$/,$d' -e "s|^declare -r SMD=.*|declare -r SMD=${T}/smd|" "${SCRIPT}") >/dev/null
      BUNDLE=${T}; LOG=/dev/null; MANIFEST=$1
      need_bundle() { :; }; need_marker() { :; }; mark() { :; }
      for f in fix_checkout_ownership fix_ft_ssrc_collisions fix_manager_affinity fix_kernel_isolation fix_cpu_freq \
               fix_igmp_querier fix_custom_channels fix_upload_routing carry_wd_gateway_key fix_psws uploader_keys check_wd_sftp; do
          eval "${f}() { :; }"
      done
      cmd_post ) > "${T}/out" 2>&1
}
post ""
check "no --manifest: the blessed release" '[[ $(grep ^align ${T}/smd-calls) == "align --apply" ]]'
post "${T}/v9.manifest.txt"
check "--manifest: the candidate it names" '[[ $(grep ^align ${T}/smd-calls) == "align --manifest ${T}/v9.manifest.txt --apply" ]]'
post "${T}/missing.txt"; rc=$?
check "unreadable --manifest: post stops" '[[ ${rc} == 3 ]]'
check "unreadable --manifest: smd is never called" '[[ ! -s ${T}/smd-calls ]]'
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
