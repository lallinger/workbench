#!/bin/bash
set -eu

setup=$(cd "$(dirname "$0")/.." && pwd)/setup.sh
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT

# Expose a kubectl on PATH, but no real package managers or download tools.
mkdir "$home/bin"
ln -s "$(command -v uname)" "$home/bin/uname"
ln -s /bin/false "$home/bin/kubectl"
ln -s /bin/false "$home/bin/apt-get"

check() {
  local platform=$1 selection=$2 expected=${3:-}
  local -a args=()
  rm -f "$home/bin/termux-info"
  case $platform in
    termux) ln -s /bin/false "$home/bin/termux-info" ;;
    microos) args=(--print-packages) ;;
  esac

  # A valid selection reaches prepare or prints the MicroOS package list.
  # Stop before any package or profile changes.
  cat >"$home/.workbench" <<EOF
$selection
prepare() { echo validated; exit 0; }
EOF
  if env -i HOME="$home" PATH="$home/bin" PREFIX="$home" "$BASH" "$setup" "${args[@]}" \
      >"$home/out" 2>"$home/err"; then
    if [[ -z $expected ]]; then
      if [[ $platform == microos ]]; then
        grep -qx curl "$home/out"
      else
        grep -qx validated "$home/out"
      fi
      return 0
    fi
  elif [[ -n $expected ]] && grep -Fq "$expected" "$home/err"; then
    return 0
  fi
  echo "Unexpected result for $platform: $selection (expected: ${expected:-success})" >&2
  cat "$home/err" >&2
  exit 1
}

for platform in debian termux microos; do
  check "$platform" ''
  check "$platform" 'INSTALL_NOT=(kubectl)' 'kubectl_neat requires kubectl'
  check "$platform" 'INSTALL_ONLY=(kubectl krew kubectl_neat)'
  for plugin in kubectx netshoot kubectl_neat virtctl kubecolor; do
    check "$platform" "INSTALL_ONLY=($plugin)" "$plugin requires kubectl"
  done
done

for plugin in kubectx netshoot kubectl_neat virtctl; do
  check debian "INSTALL_ONLY=(kubectl $plugin)" "$plugin requires krew"
  check microos "INSTALL_ONLY=(kubectl $plugin)"
  check termux "INSTALL_ONLY=(kubectl $plugin)"
done
check debian 'INSTALL_ONLY=(krew)' 'krew requires kubectl'
check debian 'INSTALL_ONLY=(kubectl kubecolor)' 'kubecolor requires go'
check debian 'INSTALL_ONLY=(go kubectl kubecolor)'
check microos 'INSTALL_ONLY=(kubectl kubecolor)'
check termux 'INSTALL_ONLY=(kubectl kubecolor)'

for tool in kustomize ccat operator_sdk neovim; do
  check termux "INSTALL_ONLY=($tool)" "$tool requires go"
  check termux "INSTALL_ONLY=(go $tool)"
  check debian "INSTALL_ONLY=($tool)"
done
echo "Dependency checks passed"
