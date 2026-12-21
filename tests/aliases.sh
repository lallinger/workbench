#!/bin/bash
set -eu

setup=$(cd "$(dirname "$0")/.." && pwd)/setup.sh
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT

# Exercise the installers and custom_install without installing packages.
cat >"$home/.workbench" <<'EOF'
PLATFORM=microos
TERMUX=false
INSTALL_ONLY=(miscelanious kubectl)
stage_packages() { :; }
prepare() { mkdir -p "$COMPLETION_FOLDER"; }
zoxide() { :; }
kubectl() {
  if [[ $1 == completion ]]; then
    echo '__kubectl_debug() { :; }
__start_kubectl() {
    __kubectl_debug "========= starting completion logic =========="
}'
  fi
}
custom_install() {
  git_alias gd diff
  git_alias gs "status --short"
  kubectl_alias kgp "get pod"
  if git_alias 'bad name' diff || kubectl_alias "kubectl get pod" kgp; then
    exit 1
  fi 2>/dev/null
}
EOF

for _ in 1 2; do
  env -i HOME="$home" PATH="$PATH" "$BASH" "$setup" >/dev/null
done
[[ $(grep -c '^alias gs=' "$home/.bashrc") == 1 ]]
[[ $(grep -c '^alias kgp=' "$home/.kubectl_aliases") == 1 ]]

# Stand in for the commands and Git completion functions used by the profile.
git() { :; }
tput() { :; }
__git_complete() { complete -F "$2" "$1"; }
__git_main() { [[ ${words[*]} == 'git status --short a' && $cword == 3 && $prev == --short ]]; }
# shellcheck disable=SC1091
source "$home/.bashrc"
[[ ${BASH_ALIASES[gd]} == 'git diff' && ${BASH_ALIASES[gs]} == 'git status --short' ]]
[[ ${BASH_ALIASES[k]} == kubectl && ${BASH_ALIASES[kgp]} == 'kubectl get pod' ]]
[[ $(complete -p gs) == *'-F __workbench_git_alias gs' ]]
[[ $(complete -p kgp) == *'-F __start_kubectl kgp' ]]
words=(gs a)
cword=1
prev=gs
__workbench_git_alias
words=(kgp a)
cword=1
__start_kubectl
[[ ${words[*]} == 'kubectl get pod a' && $cword == 3 ]]
echo "Alias checks passed"
