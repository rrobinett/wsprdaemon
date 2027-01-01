#!/bin/bash
# wd-to-sigmond.sh install: which sigmond it installs.   Run: bash tests/test_wd_to_sigmond_release.sh
# Contacts no server: GitHub is a local repository, and curl, sudo and sg are stand-ins.
set -u
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/wd-to-sigmond.sh
FAILED=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1   [$2]"; FAILED=1; fi; }
T=$(mktemp -d); trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/origin/release"
export T GIT_CONFIG_GLOBAL=${T}/gitconfig GIT_CONFIG_SYSTEM=/dev/null PATH=${T}/bin:${PATH}
git config --global user.name t; git config --global user.email t@t; git config --global init.defaultBranch main
git config --global "url.${T}/origin.insteadOf" https://github.com/HamSCI/sigmond
( cd "${T}/origin" && git init -q && echo 'version = "v9.1"' > release/components.toml \
  && printf '#!/bin/bash\n' > install.sh && chmod +x install.sh && git add -A && git commit -qm v9.1 && git tag v9.1 \
  && echo more > work && git add -A && git commit -qm freeze )
cat > "${T}/bin/curl" <<'EOF'
#!/bin/bash
[[ -s $T/latest ]] || exit 22
printf %s "$(cat "$T/latest")"
EOF
printf '#!/bin/bash\n[[ $1 == -n ]] && shift\nexec "$@"\n' > "${T}/bin/sudo"
printf '#!/bin/bash\nshift 2; echo "$*" >> "$T/smd-calls"\n' > "${T}/bin/sg"
chmod +x "${T}"/bin/*
URL=https://github.com/HamSCI/sigmond/releases

install_run() {   ### $1 = SIGMOND_REF; the script's own install code over stand-ins
    : > "${T}/smd-calls"
    ( source <(sed -e '/^### =* main$/,$d' -e "s|^declare -r SIGMOND_BASE=.*|declare -r SIGMOND_BASE=${T}/opt|" "${SCRIPT}") >/dev/null
      BUNDLE=${T}; LOG=/dev/null; SIGMOND_REF=$1; REPORTER=T3ST GRID=AA00 CALLSIGN=T3ST
      need_bundle() { :; }; need_marker() { :; }; mark() { :; }; wait_smd_lock() { :; }
      for f in adopt_wd_wisdom fix_radiod_description finish_hf_timestd; do eval "${f}() { :; }"; done
      wd_recorded_wwv() { true; }; hfdl_unsuited_cpu() { false; }; : > "${BUNDLE}/unit-state.txt"
      cmd_install ) > "${T}/out" 2>&1
}
at() { git -C "${T}/opt/sigmond" describe --tags --always --exact-match 2>/dev/null || git -C "${T}/opt/sigmond" branch --show-current; }

echo "${URL}/tag/v9.1" > "${T}/latest"; install_run ""
check "default: the blessed release, not main" '[[ $(at) == v9.1 ]]'
check "default: bring-up gets the release's list" 'grep "bringup" ${T}/smd-calls | grep -q -- "--release-list ${T}/opt/sigmond/release/components.toml"'
check "default: so does every install after it" '[[ $(grep -c "install .*--release-list" ${T}/smd-calls) == $(grep -c " install " ${T}/smd-calls) && $(grep -c " install " ${T}/smd-calls) -ge 2 ]]'
rm -rf "${T}/opt"; install_run main
check "--sigmond-ref main: main" '[[ $(at) == main ]]'
check "--sigmond-ref main: no release list" '! grep -q -- --release-list ${T}/smd-calls'
install_run ""
check "an existing clone stays where it is" '[[ $(at) == main ]] && ! grep -q -- --release-list ${T}/smd-calls'
rm -rf "${T}/opt"; : > "${T}/latest"; install_run ""; rc=$?
check "GitHub unreachable: install stops" '[[ ${rc} == 3 ]]'
check "GitHub unreachable: no clone, smd never called" '[[ ! -e ${T}/opt/sigmond && ! -s ${T}/smd-calls ]]'
echo "${URL}" > "${T}/latest"; install_run ""; rc=$?
check "an answer that names no release: install stops" '[[ ${rc} == 3 && ! -e ${T}/opt/sigmond ]]'
install_run v0.0; rc=$?
check "a tag sigmond lacks: install stops, and a rerun clones afresh" '[[ ${rc} == 3 && ! -e ${T}/opt/sigmond ]]'
[[ ${FAILED} == 0 ]] && echo "all passed"; exit ${FAILED}
