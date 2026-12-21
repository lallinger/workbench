#!/bin/bash

set -e -o pipefail

export USE_SUDO=
export COMPLETION_FOLDER="$HOME/completions"
_bashrc=$HOME/.bashrc

export _CURL="curl -sS"
export _WGET="wget -q --show-progress"

# curl for GitHub; adds auth header only if GITHUB_TOKEN is set (avoids API rate limits)
_gh_curl() {
  if [ -n "$GITHUB_TOKEN" ]; then
    $_CURL -H "Authorization: Bearer $GITHUB_TOKEN" "$@"
  else
    $_CURL "$@"
  fi
}
export -f _gh_curl

log_red() {
  echo -e "\e[31m$1\e[0m"
}

# set -e aborts on the first failing command; report which one. -E: functions inherit the trap.
# Only from the main shell: a failure inside $(...) or ( ) resurfaces there, so it's reported once.
# stderr so the message can never end up captured inside a $(...)
set -E
trap '((BASH_SUBSHELL)) || log_red "failed: ${FUNCNAME[0]:-main}:$LINENO: $BASH_COMMAND" >&2' ERR

# Latest release of a GitHub repo, leading "v" stripped.
# Resolves the github.com/<repo>/releases/latest redirect instead of calling the REST API: that has no
# 60 requests/hour limit and picks the same release the .../releases/latest/download/... URLs serve.
# Repos publishing several products: pass the tag prefix of the one you want (e.g. "kustomize/v"); if
# "latest" belongs to another product, it falls back to searching the release list via the API.
gh_latest() {
  local repo=$1 prefix=${2:-} tag
  tag=$($_CURL -fLI -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest") || true
  if [[ "$tag" == */releases/tag/* ]]; then
    tag=${tag##*/releases/tag/}
  else
    tag=
  fi
  if [[ -z "$tag" || "$tag" != "$prefix"* ]]; then
    tag=$(_gh_curl -f "https://api.github.com/repos/$repo/releases" |
      jq -er --arg p "$prefix" 'first(.[] | select(.prerelease == false and .draft == false) | .tag_name | select(startswith($p)))') ||
      {
        log_red "could not determine latest release of $repo (GitHub API rate limit? set GITHUB_TOKEN)" >&2
        return 1
      }
  fi
  tag=${tag#"$prefix"}
  echo "${tag#v}"
}

# Installed version of a tool: first x.y.z in the output of the given command, empty if not installed.
# usage: installed_version k9s version
installed_version() {
  "$@" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true
}

# Runs a command as root for everything that depends on the environment (apt, npm, installers): sudo resets it
# (env_reset), so an exported DEBIAN_FRONTEND or proxy never arrived. Passed explicitly via env instead, which also
# works without sudo (running as root, Termux) where it just sets them for the command.
# usage: as_root apt-get install -y jq
as_root() {
  $USE_SUDO env ${DEBIAN_FRONTEND:+"DEBIAN_FRONTEND=$DEBIAN_FRONTEND"} \
    ${http_proxy:+"http_proxy=$http_proxy"} ${https_proxy:+"https_proxy=$https_proxy"} ${no_proxy:+"no_proxy=$no_proxy"} \
    "$@"
}

# Termux: linux builds look for DNS servers and CA certificates in /etc, which Android doesn't provide. Writes the
# wrapper $BIN_PATH/<name>, which runs the binary $PROOT_BIN_PATH/<name> through proot with Termux' files bound there.
# Arguments get passed on quoted: unquoted they were split at spaces (terraform -chdir="a b" failed).
# usage: proot_wrapper terraform
proot_wrapper() {
  echo "#!$PREFIX/bin/bash
exec $PROOT_DNS_CERTS $PROOT_BIN_PATH/$1 \"\$@\"" >"$BIN_PATH/$1"
  chmod +x "$BIN_PATH/$1"
}

# Puts a downloaded linux build that uses the network in place as $BIN_PATH/<name>. On Termux behind the proot wrapper:
# without it, it can't resolve any host name there.
# usage: install_linux_bin "$tmpdir/argocd" argocd
install_linux_bin() {
  if [[ "$TERMUX" == "true" ]]; then
    mv -f "$1" "$PROOT_BIN_PATH/$2"
    proot_wrapper "$2"
  elif [[ $PLATFORM == microos ]]; then
    # Keep upstream binaries off the read-only root filesystem.
    install -m 755 "$1" "$BIN_PATH/$2"
  else
    $USE_SUDO mv -f "$1" "$BIN_PATH/$2"
  fi
}

# Generate completions as the user, replacing the previous file only on success.
# usage: write_completion helm; write_completion bitwarden bws completions bash
write_completion() {
  local name=$1 tmp
  shift
  if (( $# == 0 )); then
    set -- "$name" completion bash
  fi
  tmp=$(mktemp "$COMPLETION_FOLDER/.$name.XXXXXXXX")
  if ! "$@" >"$tmp"; then
    rm -f "$tmp"
    log_red "Failed to generate completions for $name" >&2
    return 1
  fi
  mv -f "$tmp" "$COMPLETION_FOLDER/$name"
}

# For CLIs provided by a staged RPM on MicroOS and downloaded elsewhere.
# The component still sets up its aliases and checks the installed version.
setup_cli() {
  local name=$1 download=$2
  log_red "Installing $name"
  if [[ $PLATFORM != microos ]]; then
    "$download"
  fi
  write_completion "$name"
}

# Writes code into $_bashrc as a block between the lines "#<section>" and "#/<section>", replacing the block if it
# already exists. Only lines consisting of exactly these markers count: matched as substrings, a comment like
# "#gopls ..." started a second block of the go section, which then got deleted up to the end of the file.
# Unbalanced markers (e.g. an end line deleted by hand) abort instead of guessing where the block ends.
add_to_profile() {
  local section=$1 code=$2 tmp
  touch "$_bashrc"
  if [[ $(grep -cxF "#$section" "$_bashrc") != $(grep -cxF "#/$section" "$_bashrc") ]]; then
    log_red "unbalanced #$section / #/$section markers in $_bashrc, fix them by hand" >&2
    return 1
  fi

  tmp=$(mktemp)
  # drops the old block together with the blank line(s) in front of it, blank lines elsewhere stay as they are
  awk -v begin="#$section" -v end="#/$section" '
    $0 == begin { skip = 1; blank = 0 }
    skip        { if ($0 == end) skip = 0; next }
    /^$/        { blank++; next }
                { while (blank) { print ""; blank-- } print }' "$_bashrc" >"$tmp"
  printf '\n#%s\n%s\n#/%s\n' "$section" "$code" "$section" >>"$tmp"
  # written back into the existing file instead of replacing it like sed -i: a symlinked .bashrc (stow, chezmoi)
  # stays a symlink and keeps its permissions
  cat "$tmp" >"$_bashrc"
  rm -f "$tmp"
}

# Collect aliases until finish so ~/.workbench can declare them before validation.
# Usage: ssh_alias server1 root@server.1.example.com
declare -A _ssh_aliases=()
ssh_alias() {
  local name=${1:-} destination=${2:-}
  if [[ $# != 2 || ! $name =~ ^[[:alnum:]_][[:alnum:]_.-]*$ ||
        ! $destination =~ ^([[:alnum:]_][[:alnum:]_.-]*@)?[[:alnum:]_:][[:alnum:]_.:%-]*$ ]]; then
    log_red "Usage: ssh_alias NAME [USER@]HOST (example: ssh_alias server1 root@server.1.example.com)" >&2
    return 1
  fi
  _ssh_aliases[$name]="alias $name='ssh $destination'"
}

function proxy() {
  $_CURL google.de || log_red "Proxy needed? set HTTP_PROXY"
  sleep 5
  if [ -n "$HTTP_PROXY" ]; then
    log_red "using proxy $HTTP_PROXY"
    export https_proxy=$HTTP_PROXY
    export http_proxy=$HTTP_PROXY
    export HTTP_PROXY=$HTTP_PROXY
    export HTTPS_PROXY=$HTTP_PROXY

    add_to_profile proxy "export https_proxy=$HTTP_PROXY
export http_proxy=$HTTP_PROXY
export HTTP_PROXY=$HTTP_PROXY
export HTTPS_PROXY=$HTTP_PROXY"
    if [[ $PLATFORM != microos ]]; then
      echo "Acquire::http::Proxy \"$HTTP_PROXY\";
Acquire::https::Proxy \"$HTTP_PROXY\";" | $USE_SUDO tee /etc/apt/apt.conf
    fi
  fi
}

detect_platform() {
  OS_ARCH=$(uname -m)
  case $OS_ARCH in
    x86_64) PKG_ARCH=amd64 ;;
    aarch64) PKG_ARCH=arm64 ;;
    *) log_red "Unsupported architecture: $OS_ARCH" >&2; return 1 ;;
  esac
  export OS_ARCH PKG_ARCH

  export TERMUX=false BIN_PATH=/usr/local/bin
  # The RPM list can be previewed on any host, without sudo or package managers.
  if [[ ${1:-} == --print-packages ]]; then
    PLATFORM=microos
  elif command -v termux-info >/dev/null; then
    PLATFORM=termux
    TERMUX=true
  elif command -v transactional-update >/dev/null && command -v rpm >/dev/null; then
    PLATFORM=microos
  elif command -v apt-get >/dev/null; then
    PLATFORM=debian
  else
    log_red "Expected Debian/Ubuntu, Termux or openSUSE MicroOS with transactional-update and rpm." >&2
    return 1
  fi
  export PLATFORM
  if [[ $PLATFORM == microos ]]; then
    BIN_PATH="$HOME/.local/bin"
    if (( EUID != 0 )); then
      USE_SUDO=sudo
    fi
  else
    # Keep these available to ~/.workbench before package preparation.
    if (( EUID != 0 )) && command -v sudo >/dev/null; then
      USE_SUDO=sudo
    fi
    export TZ=Europe/Berlin DEBIAN_FRONTEND=noninteractive
    if [[ $PLATFORM == termux ]]; then
      BIN_PATH=$PREFIX/bin
      export PROOT_BIN_PATH=$PREFIX/libexec/workbench
      export PROOT_DNS_CERTS="proot -b $PREFIX/etc/resolv.conf:/etc/resolv.conf -b $PREFIX/etc/tls/cert.pem:/etc/ssl/certs/ca-certificates.crt"
      export PATH=$PATH:$BIN_PATH
    fi
  fi
}

# Check the booted RPM database, including virtual provides (e.g. python3-pip).
# --continue preserves updates already staged for the next boot by MicroOS.
stage_packages() {
  local package
  local -a missing=()
  for package in "$@"; do
    if ! rpm -q --quiet --whatprovides "$package"; then
      missing+=("$package")
    fi
  done
  if ((${#missing[@]})); then
    if [[ -n $USE_SUDO ]] && ! command -v sudo >/dev/null; then
      echo "Missing sudo. Stage the RPMs as root, then rerun as your normal user:" >&2
      printf 'transactional-update --continue --non-interactive pkg install --no-recommends' >&2
      printf ' %q' "${missing[@]}" >&2
      printf '\n' >&2
      exit 1
    fi
    printf 'Staging RPMs: %s\n' "${missing[*]}"
    as_root transactional-update --continue --non-interactive pkg install --no-recommends "${missing[@]}"
    log_red "Reboot into the new snapshot, then rerun ./setup.sh to finish setup."
    exit 0
  fi
}

function prepare() {
  mkdir -p "$COMPLETION_FOLDER"
  if [[ $PLATFORM == microos ]]; then
    mkdir -p "$BIN_PATH" "$HOME/.config"
    export PATH="$BIN_PATH:$PATH"
    add_to_profile workbench_path "export PATH=\"\$HOME/.local/bin:\$PATH\""
  else
    if [[ -n $USE_SUDO ]] && ! sudo -v; then
      USE_SUDO=
    fi
    if [[ "$TERMUX" == "true" ]]; then
      termux_install
    fi

    as_root apt-get update
    as_root apt-get install -y curl wget git bash-completion jq unzip # unzip: terraform, vault and bitwarden ship as zip
    as_root apt-get upgrade -y --with-new-pkgs                        # what "apt upgrade" does: may install new dependencies
  fi

  # The completions of the components (kubectl, helm, docker, ...) call functions of bash-completion
  # (_init_completion, _get_comp_words_by_ref, ...), without it every <TAB> on them fails with "command not found".
  # Debian/Ubuntu only load it in login shells (/etc/profile.d) and in the skel .bashrc of normal users, the .bashrc of
  # root and /etc/bash.bashrc have it commented out (e.g. the Docker image). Skipped if something loaded it already.
  local bash_completion=/usr/share/bash-completion/bash_completion
  if [[ "$TERMUX" == "true" ]]; then
    bash_completion=$PREFIX/share/bash-completion/bash_completion
  fi
  add_to_profile bash_completion "if [[ \$- == *i* && -z \${BASH_COMPLETION_VERSINFO-} && -r $bash_completion ]] && ! shopt -oq posix; then
  source $bash_completion
fi"
}

function terraform_install() {
  begin_install || return 0
  log_red "Installing terraform"

  VERSION=$(gh_latest hashicorp/terraform)
  if [[ "$(installed_version terraform version)" == "$VERSION" ]]; then
    echo "terraform $VERSION already installed, skipping download"
    if [[ "$TERMUX" == "true" ]]; then
      proot_wrapper terraform # refresh wrappers written by earlier versions
    fi
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://releases.hashicorp.com/terraform/$VERSION/terraform_${VERSION}_linux_${PKG_ARCH}.zip -O "$tmpdir/terraform.zip"
    unzip "$tmpdir/terraform.zip" -d "$tmpdir"
    install_linux_bin "$tmpdir/terraform" terraform
    rm -rf "$tmpdir"
  fi

  terraform -install-autocomplete || echo "probably already added terraform autoinstall"

  local terraform_bin=$BIN_PATH/terraform home_exports="export TF_VAR_home=$HOME"
  if [[ "$TERMUX" == "true" ]]; then
    home_exports+="
export TF_VAR_prefix=$PREFIX"
  elif [[ $PLATFORM == microos ]]; then
    terraform_bin=$(command -v terraform)
  fi
  add_to_profile terraform "complete -C $terraform_bin tf
complete -C $terraform_bin terraform"'
alias tf="terraform"
alias tfi="terraform init"
alias tfp="terraform plan"
alias tfa="terraform apply"
alias tfaa="terraform apply -auto-approve"
alias tfd="terraform destroy"
alias tfda="terraform destroy -auto-approve"'"
if [[ -n \${BWS_ACCESS_TOKEN:-} ]] && command -v bws >/dev/null; then
  export PASSWORD=\$(bws secret list | jq -r '.[] | select(.key == \"password\") | .value')
  export TF_VAR_password=\$PASSWORD
fi
export TF_VAR_bitwarden_access_token=\$BWS_ACCESS_TOKEN
$home_exports
export TF_VAR_portainer_endpoint=\$TF_VAR_portainer_endpoint" # -> set via .secure_vars

  terraform --version

  log_red "Installing tflint"

  VERSION=$(gh_latest terraform-linters/tflint)
  if [[ "$(installed_version tflint --version)" == "$VERSION" ]]; then
    echo "tflint $VERSION already installed, skipping download"
  else
    local release="https://github.com/terraform-linters/tflint/releases/download/v$VERSION"
    local asset="tflint_linux_${PKG_ARCH}.zip"
    tmpdir="$(mktemp -d)"
    $_WGET "$release/$asset" -O "$tmpdir/$asset"
    $_WGET "$release/checksums.txt" -O "$tmpdir/checksums.txt"
    (cd "$tmpdir" && sha256sum -c --ignore-missing checksums.txt)
    unzip "$tmpdir/$asset" tflint -d "$tmpdir"
    install_linux_bin "$tmpdir/tflint" tflint
    rm -rf "$tmpdir"
  fi
  tflint --version
}

download_kustomize() {
  # repo also releases api/, kyaml/, cmd/config/ -> only consider kustomize/vX.Y.Z tags
  VERSION=$(gh_latest kubernetes-sigs/kustomize kustomize/v)
  if [[ "$(installed_version kustomize version)" == "$VERSION" ]]; then
    echo "kustomize $VERSION already installed, skipping download"
  else
    if [[ "$TERMUX" == "true" ]]; then
      tmpdir="$(mktemp -d)"
      git clone https://github.com/kubernetes-sigs/kustomize.git "$tmpdir/kustomize"
      pushd "$tmpdir/kustomize"
      git checkout kustomize/v$VERSION
      make kustomize
      popd
      rm -rf "$tmpdir"
    else
      # direct download instead of hack/install_kustomize.sh, which queries the GitHub API itself (rate limit)
      tmpdir="$(mktemp -d)"
      $_WGET "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${VERSION}/kustomize_v${VERSION}_linux_${PKG_ARCH}.tar.gz" -O "$tmpdir/kustomize.tar.gz"
      tar -xzf "$tmpdir/kustomize.tar.gz" -C "$tmpdir"
      $USE_SUDO mv -f "$tmpdir/kustomize" $BIN_PATH
      rm -rf "$tmpdir"
    fi
  fi
}

function kustomize_install() {
  begin_install termux:go || return 0
  setup_cli kustomize download_kustomize
  add_to_profile kustomize 'source'" $COMPLETION_FOLDER/kustomize"'
alias touchk="touch kustomization.yaml && (kustomize edit remove resource \$(yq '"'.resources[]'"' kustomization.yaml) 2> /dev/null || \:) && kustomize edit add resource *.yaml && kustomize edit add resource */ 2>/dev/null || \:"'
  kustomize version
}

function helm_install() {
  begin_install || return 0
  log_red "Installing helm"

  if [[ "$TERMUX" == "true" ]]; then
    apt install -y helm
  elif [[ $PLATFORM == debian ]]; then
    # Helm 4: Helm 3 only gets security fixes, until Feb 2027. The installer skips the download if the latest version
    # is installed already and verifies the checksum. Runs as root: it reads USE_SUDO itself and only uses sudo for
    # "true", with our exported USE_SUDO=sudo it would try to copy into /usr/local/bin as the normal user.
    tmpdir="$(mktemp -d)"
    $_WGET https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 -O "$tmpdir/get-helm-4"
    as_root bash "$tmpdir/get-helm-4"
    rm -rf "$tmpdir"
  fi

  write_completion helm
  add_to_profile helm "source $COMPLETION_FOLDER/helm"
  helm version
}

# Alias that tab-completes like the command it stands for: "kgp <TAB>" offers the pods like "kubectl get pods <TAB>".
# Writes the alias and its completion to $HOME/.kubectl_aliases (created by kubectl_install), the kubectl completion
# expands the alias itself (__kubectl_expand_alias). Defining an alias again replaces it, so this can also be used in
# custom_install of $HOME/.workbench, to add own aliases or to change the built-in ones.
# usage: kubectl_alias "kubectl get pods" kgp
kubectl_alias() {
  local command=$1 name=$2 aliases=$HOME/.kubectl_aliases
  if [[ "$command" != kubectl && "$command" != "kubectl "* || ! "$name" =~ ^[[:alnum:]_-]+$ ]]; then
    log_red "kubectl_alias: invalid alias '$name' for '$command', usage: kubectl_alias \"kubectl get pods\" kgp" >&2
    return 1
  fi
  if [[ ! -f "$aliases" ]]; then
    log_red "kubectl_alias: skipping $name, kubectl is not installed ($aliases missing)" >&2
    return 0
  fi

  sed -i "/^alias $name=/d;/^complete .* $name\$/d" "$aliases"
  # -o default like kubectl's own registration: falls back to file names when kubectl has no suggestions
  echo "alias $name=\"$command\"
complete -o default -F __start_kubectl $name" >>"$aliases"
}

function kubectl_install() {
  begin_install || return 0
  log_red "Installing kubectl"

  if [[ "$TERMUX" == "true" ]]; then
    apt install -y kubectl
  elif [[ $PLATFORM == debian ]]; then
    VERSION=$(curl -LsS https://dl.k8s.io/release/stable.txt)
    if [[ "$(installed_version kubectl version --client)" == "${VERSION#v}" ]]; then
      echo "kubectl $VERSION already installed, skipping download"
    else
      tmpdir="$(mktemp -d)"
      wget https://dl.k8s.io/release/$VERSION/bin/linux/$PKG_ARCH/kubectl -O "$tmpdir/kubectl"
      chmod +x "$tmpdir/kubectl"
      $USE_SUDO mv -f "$tmpdir/kubectl" $BIN_PATH
      rm -rf "$tmpdir"
    fi
  fi

  write_completion kubectl
  local completion="$COMPLETION_FOLDER/kubectl"
  # Makes aliases created via kubectl_alias complete like the command they stand for: __start_kubectl calls this
  # right before asking kubectl for completions. It expands the alias in the local words and cword of
  # __start_kubectl (bash variables are dynamically scoped), e.g. "kgp a<TAB>": words (kgp a), cword 1
  # -> words (kubectl get pods a), cword 3. Generic, aliases need no completion code of their own.
  cat >>"$completion" <<'EOF'

# added by workbench setup.sh, see kubectl_install there
__kubectl_expand_alias()
{
    local expansion=${BASH_ALIASES[${words[0]}]-}
    local -a alias_words
    if [[ "$expansion" != kubectl && "$expansion" != "kubectl "* ]]; then
        return
    fi
    read -ra alias_words <<<"$expansion"
    words=("${alias_words[@]}" "${words[@]:1}")
    cword=$((cword + ${#alias_words[@]} - 1))
    __kubectl_debug "expanded alias to words '${words[*]}', cword '$cword'"
}
EOF
  local anchor='__kubectl_debug "========= starting completion logic =========="'
  sed -i "s/^\( *\)$anchor\$/\1__kubectl_expand_alias\n&/" "$completion"
  grep -q '^ *__kubectl_expand_alias$' "$completion" ||
    log_red "kubectl completion changed, adapt kubectl_install: aliases like kgp won't complete correctly"

  # somehow completion only works when it's sourced last, see finish
  echo "source $COMPLETION_FOLDER/kubectl" >"$HOME/.kubectl_aliases"
  echo 'alias kake="kustomize build --enable-helm . | kubectl apply -f -"' >>"$HOME/.kubectl_aliases"
  kubectl_alias "kubectl" k
  kubectl_alias "kubectl apply" ka
  kubectl_alias "kubectl apply -k" kak
  kubectl_alias "kubectl apply -f" kaf
  kubectl_alias "kubectl delete" krm
  kubectl_alias "kubectl delete --all" krma
  kubectl_alias "kubectl delete -k" krmk
  kubectl_alias "kubectl delete -f" krmf
  kubectl_alias "kubectl get" kg
  kubectl_alias "kubectl get pods" kgp
  kubectl_alias "kubectl create ns" kcns
  kubectl_alias "kubectl neat get" kng

  kubectl version --client
}

function oc_install() {
  begin_install || return 0
  log_red "Installing oc"

  if [[ "$TERMUX" == "true" ]]; then
    log_red "skipping"
    return
  fi

  local mirror=https://mirror.openshift.com/pub/openshift-v4/clients/ocp
  # release.txt starts with "Name: <version>". awk reads all of it, exiting at the first match would make curl fail
  # writing into the closed pipe (pipefail)
  VERSION=$($_CURL -fL "$mirror/latest/release.txt" | awk '/^Name:/ && !version { version = $2 } END { print version }')
  if [[ -z "$VERSION" ]]; then
    log_red "could not determine the latest oc version from $mirror/latest/release.txt" >&2
    return 1
  fi

  if [[ "$(installed_version oc version --client)" == "$VERSION" ]]; then
    echo "oc $VERSION already installed, skipping download"
  else
    # openshift-client-linux-<version> is amd64, other architectures carry theirs: openshift-client-linux-arm64-<version>
    local arch_suffix=
    if [[ "$PKG_ARCH" != "amd64" ]]; then
      arch_suffix=-$PKG_ARCH
    fi
    tmpdir="$(mktemp -d)"
    $_WGET "$mirror/$VERSION/openshift-client-linux$arch_suffix-$VERSION.tar.gz" -O "$tmpdir/oc.tar.gz"
    tar -xzf "$tmpdir/oc.tar.gz" -C "$tmpdir" oc # the archive also contains a kubectl
    install_linux_bin "$tmpdir/oc" oc
    rm -rf "$tmpdir"
  fi

  write_completion oc
  add_to_profile oc "source $COMPLETION_FOLDER/oc
alias o=oc"
  oc version --client
}

function krew_install() {
  begin_install debian:kubectl microos:kubectl || return 0
  log_red "Installing krew"

  if [[ "$TERMUX" == "true" ]]; then
    log_red "skipping"
    return
  fi

  VERSION=$(gh_latest kubernetes-sigs/krew)
  # krew installs itself into ${KREW_ROOT:-$HOME/.krew}; bin/kubectl-krew links to the current version
  export KREW_BIN="${KREW_ROOT:-$HOME/.krew}/bin/kubectl-krew"
  if [[ "$(installed_version "$KREW_BIN" version)" == "$VERSION" ]]; then
    echo "krew $VERSION already installed, skipping download"
  else
    OS="$(uname | tr '[:upper:]' '[:lower:]')"
    KREW="krew-${OS}_${PKG_ARCH}"
    tmpdir="$(mktemp -d)"
    $_WGET "https://github.com/kubernetes-sigs/krew/releases/latest/download/${KREW}.tar.gz" -O "$tmpdir/krew.tar.gz"
    tar -xvf "$tmpdir/krew.tar.gz" -C "$tmpdir"
    "$tmpdir/${KREW}" install krew
    rm -rf "$tmpdir"
  fi

  # the plugins (ctx, ns, neat, netshoot, virt) get installed once by their components and never updated otherwise.
  # Updates the index first. Not fatal: if it fails (network, plugin gone from its index), the installed versions stay
  "$KREW_BIN" upgrade || log_red "krew upgrade failed, keeping the installed plugin versions"

  add_to_profile krew 'export PATH="$PATH:${KREW_ROOT:-$HOME/.krew}/bin"'
  # completion not yet working: https://github.com/kubernetes-sigs/krew/issues/812
  export PATH="$PATH:${KREW_ROOT:-$HOME/.krew}/bin"
  "$KREW_BIN" version
}

# Expose MicroOS tools as kubectl plugins without replacing user plugins
# or installing duplicate copies through Krew.
kubectl_plugin() {
  local path="$BIN_PATH/kubectl-$1"
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    ln -s "$2" "$path"
  fi
}

function kubectx_install() {
  begin_install kubectl debian:krew || return 0
  log_red "Installing kubectx"

  if [[ $PLATFORM == microos ]]; then
    kubectl_plugin ctx /usr/bin/kubectx
    kubectl_plugin ns /usr/bin/kubens
  else
    # Use master for the shell scripts: updates rarely get releases.
    tmpdir="$(mktemp -d)"
    git clone https://github.com/ahmetb/kubectx.git "$tmpdir/kubectx"
    $USE_SUDO mv -f "$tmpdir/kubectx/kubectx" "$BIN_PATH"
    $USE_SUDO mv -f "$tmpdir/kubectx/kubens" "$BIN_PATH"
    rm -rf "$tmpdir"
    if [[ $PLATFORM == debian ]]; then
      "$KREW_BIN" install ctx
      "$KREW_BIN" install ns
    fi
  fi

  add_to_profile kubectx 'alias kctx="kubectx"
alias kns="kubens"'
  kubectx --help
  kubens --help
}

function netshoot_install() {
  begin_install kubectl debian:krew || return 0
  log_red "Installing netshoot"

  if command -v netshoot >/dev/null 2>&1; then
    echo "netshoot already installed, skipping download"
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/nilic/kubectl-netshoot/releases/download/v0.1.0/kubectl-netshoot_v0.1.0_linux_$PKG_ARCH.tar.gz -O "$tmpdir/netshoot.tar.gz"
    tar -xvf "$tmpdir/netshoot.tar.gz" -C "$tmpdir"
    install_linux_bin "$tmpdir/kubectl-netshoot" netshoot
    rm -rf "$tmpdir"
    if [[ $PLATFORM == debian ]]; then
      "$KREW_BIN" index add netshoot https://github.com/nilic/kubectl-netshoot.git || echo "index already added"
      "$KREW_BIN" install netshoot/netshoot
    fi
  fi

  if [[ $PLATFORM == microos ]]; then
    kubectl_plugin netshoot "$(command -v netshoot)"
  fi
  write_completion netshoot
  add_to_profile netshoot "alias netshoot='k netshoot run tmp'
source $COMPLETION_FOLDER/netshoot"
  netshoot version
}

function k9s_install() {
  begin_install || return 0
  log_red "Installing k9s"

  if [[ "$TERMUX" == "true" ]]; then
    apt install -y k9s
  elif [[ $PLATFORM == debian ]]; then
    VERSION=$(gh_latest derailed/k9s)
    if [[ "$(installed_version k9s version)" == "$VERSION" ]]; then
      echo "k9s $VERSION already installed, skipping download"
    else
      tmpdir="$(mktemp -d)"
      $_WGET https://github.com/derailed/k9s/releases/latest/download/k9s_linux_$PKG_ARCH.deb -O "$tmpdir/k9s.deb"
      $USE_SUDO cp "$tmpdir/k9s.deb" /tmp/
      as_root apt-get install -y --fix-missing /tmp/k9s.deb
      rm -rf "$tmpdir"
    fi
  fi

  write_completion k9s
  add_to_profile k9s "source $COMPLETION_FOLDER/k9s
alias kd=k9s"

  mkdir -p "$HOME/.config/k9s"

  echo 'k9s:
  liveViewAutoRefresh: true
  refreshRate: 1
  reactive: true
  noIcons: false' >"$HOME/.config/k9s/config.yaml"

  echo 'hotKeys:
  F1:
    shortCut: F1
    description: ns
    command: ns
  F2:
    shortCut: F2
    description: pods
    command: pods
  F3:
    shortCut: F3
    description: deployments
    command: deployments
  F4:
    shortCut: F4
    description: service
    command: service
  F5:
    shortCut: F5
    description: ingress
    command: ingress
  F6:
    shortCut: F6
    description: secrets
    command: secrets
  F7:
    shortCut: F7
    description: configmaps
    command: configmaps
  F8:
    shortCut: F8
    description: application
    command: application
  F12:
    shortCut: F12
    description: context
    command: context' >"$HOME/.config/k9s/hotkeys.yaml"

  k9s version
}

function go_install() {
  begin_install || return 0
  log_red "Installing go"

  export GO_HOME=$HOME/go
  if [[ "$TERMUX" == "true" ]]; then
    apt install -y golang
  fi
  if [[ $PLATFORM != debian ]]; then
    # Go itself is packaged; only go install targets need to go on PATH.
    add_to_profile go "export PATH=\"\$PATH:$GO_HOME/bin\""
    export PATH="$PATH:$GO_HOME/bin"
  else
    export GO_PATH_BASE=/usr/local
    export GO_PATH=$GO_PATH_BASE/go
    # first line is the version: "go1.25.5"
    GO_VERSION=$($_CURL -f 'https://go.dev/VERSION?m=text' | sed -n '1s/^go//p')
    if [[ -z "$GO_VERSION" ]]; then
      log_red "could not determine the latest go version from https://go.dev/VERSION?m=text" >&2
      return 1
    fi

    # asks the go in GO_PATH itself: "go" on PATH may be missing (ssh host ./setup.sh doesn't load .bashrc) or
    # another installation, e.g. apt's golang
    if [[ "$(installed_version "$GO_PATH/bin/go" version)" == "$GO_VERSION" ]]; then
      echo "go $GO_VERSION already installed, skipping download"
    else
      tmpdir="$(mktemp -d)"
      $_WGET "https://go.dev/dl/go$GO_VERSION.linux-$PKG_ARCH.tar.gz" -O "$tmpdir/go.tar.gz"
      # never extract over an existing tree (Go's install docs): files removed upstream would linger and can break
      # builds. Removed only once the download succeeded, so a failed one keeps the old version working.
      $USE_SUDO rm -rf "$GO_PATH"
      $USE_SUDO tar -C $GO_PATH_BASE -xzf "$tmpdir/go.tar.gz"
      rm -rf "$tmpdir"
    fi

    # GO_PATH/bin first, so this go wins over other ones on PATH (apt's golang); go install targets in GO_HOME/bin last
    add_to_profile go "export PATH=\"$GO_PATH/bin:\$PATH:$GO_HOME/bin\""
    export PATH="$GO_PATH/bin:$PATH:$GO_HOME/bin"
  fi
  go version
}

function kubecolor_install() {
  begin_install kubectl debian:go || return 0
  log_red "Installing kubecolor"

  if [[ "$TERMUX" == "true" ]]; then
    apt install -y kubecolor # packaged there, no go build
  elif [[ $PLATFORM == debian ]]; then
    go install github.com/kubecolor/kubecolor@latest
  fi

  add_to_profile kubecolor "alias kc=kubecolor
  alias kubectl=kubecolor
complete -F __start_kubectl kubecolor"
  kubecolor version --client
}

function docker_install() {
  begin_install || return 0
  log_red "Installing docker"

  if [[ "$TERMUX" == "true" ]]; then
    VERSION=$(gh_latest moby/buildkit)
    if [[ "$(installed_version buildctl --version)" == "$VERSION" ]]; then
      echo "buildctl $VERSION already installed, skipping download"
    else
      tmpdir="$(mktemp -d)"
      # the device's own architecture: 64-bit only phones can't run the 32-bit arm-v7 build
      $_WGET https://github.com/moby/buildkit/releases/latest/download/buildkit-v$VERSION.linux-$PKG_ARCH.tar.gz -O "$tmpdir/buildkit.tar.gz"
      tar -xvf "$tmpdir/buildkit.tar.gz" -C "$tmpdir"
      install_linux_bin "$tmpdir/bin/buildctl" buildctl
      rm -rf "$tmpdir"
    fi

    add_to_profile docker 'function dbt () {
  buildctl --addr=$BUILDKIT_SERVER build --frontend dockerfile.v0 --local context=. --local dockerfile=. --output type=image,name=$1,push=true
}

function run-it() {
  local pod_name="${image//[:\/]/-}-$(date +%s)"
  run_command="kubectl run \"$pod_name\" --image=\"$1\" -it --rm --restart=Never --"
  $run_command /bin/bash -c : || ( echo fallback to sh && $run_command /bin/sh ) && $run_command /bin/bash
}'
    return
  fi

  if [[ $PLATFORM == debian ]]; then
    as_root apt-get -y install docker.io docker-buildx
  fi

  write_completion docker
  add_to_profile docker 'function run-it() {
  docker run -v "${PWD}:/pwd" "$1" /bin/bash -c : || ( echo fallback to sh && docker run -it -v "${PWD}:/pwd" "$1" /bin/sh ) && docker run -it -v "${PWD}:/pwd" "$1" /bin/bash
}
export -f run-it
alias rit=run-it
alias dbt="docker build . -t"'"
source $COMPLETION_FOLDER/docker
complete -F __start_docker docker"
  if [[ $PLATFORM == debian ]]; then
    as_root systemctl enable --now docker
    docker run --rm hello-world
  fi
  docker --version
}

function kubectl_neat_install() {
  begin_install kubectl debian:krew || return 0
  log_red "Installing kubectl-neat"

  if [[ "$TERMUX" == "true" ]]; then
    VERSION=$(gh_latest itaysk/kubectl-neat)
    if [[ "$(installed_version kubectl-neat version)" == "$VERSION" ]]; then
      echo "kubectl-neat $VERSION already installed, skipping download"
    else
      tmpdir="$(mktemp -d)"
      $_WGET https://github.com/itaysk/kubectl-neat/releases/latest/download/kubectl-neat_linux_$PKG_ARCH.tar.gz -O "$tmpdir/kubectl-neat.tar.gz"
      tar -xvf "$tmpdir/kubectl-neat.tar.gz" -C "$tmpdir"
      mv -f "$tmpdir/kubectl-neat" $BIN_PATH
      rm -rf "$tmpdir"
    fi
  elif [[ $PLATFORM == debian ]]; then
    "$KREW_BIN" install neat
  fi

  add_to_profile neat "alias kn='kubectl-neat'"
  kubectl-neat version
}

download_kyverno() {
  VERSION=$(gh_latest kyverno/kyverno)
  F_ARCH=$OS_ARCH
  if [[ "$F_ARCH" == "aarch64" ]]; then
    # kyverno using arch inconsistently with other tools..
    F_ARCH=$PKG_ARCH
  fi
  if [[ "$(installed_version kyverno version)" == "$VERSION" ]]; then
    echo "kyverno $VERSION already installed, skipping download"
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/kyverno/kyverno/releases/download/v$VERSION/kyverno-cli_v${VERSION}_linux_${F_ARCH}.tar.gz -O "$tmpdir/kyverno.tar.gz"
    tar -xvf "$tmpdir/kyverno.tar.gz" -C "$tmpdir"
    install_linux_bin "$tmpdir/kyverno" kyverno
    rm -rf "$tmpdir"
  fi
}

function kyverno_install() {
  begin_install || return 0
  setup_cli kyverno download_kyverno
  add_to_profile kyverno "source $COMPLETION_FOLDER/kyverno"
  kyverno version
}

download_istioctl() {
  VERSION=$(gh_latest istio/istio)
  if [[ "$(installed_version istioctl version --remote=false)" == "$VERSION" ]]; then
    echo "istioctl $VERSION already installed, skipping download"
  else
    # pin the version we compared against; otherwise downloadIstio picks its own. It extracts into the current directory
    tmpdir="$(mktemp -d)"
    (cd "$tmpdir" && $_CURL -L https://istio.io/downloadIstio | ISTIO_VERSION=$VERSION sh -)
    install_linux_bin "$tmpdir"/istio-*/bin/istioctl istioctl
    rm -rf "$tmpdir"
  fi
}

function istioctl_install() {
  begin_install || return 0
  setup_cli istioctl download_istioctl
  add_to_profile istioctl "source $COMPLETION_FOLDER/istioctl"
  istioctl version --remote=false
}

function silo_install() {
  begin_install || return 0
  log_red "Installing silo"

  # Silo: MinIO fork by Pigsty. Only its S3 client (pgsty/mc), shipped as mcli. mc is a shell alias (profile below) instead of
  # a symlink, as the config dir follows the invoked name: both stay on ~/.mcli. MinIO's mc used ~/.mc (cp -a ~/.mc ~/.mcli)
  VERSION=$(gh_latest pgsty/mc) # RELEASE.<date> tags, not semver -> keeps its own version check below
  if [[ "$(mcli --version 2>/dev/null | sed -n 's/^mcli version \(.*\) (.*)/\1/p')" == "$VERSION" ]]; then
    echo "mcli $VERSION already installed, skipping download"
  else
    # asset names carry the package version: RELEASE.2026-12-07T07-00-00Z -> 20261207070000.0.0
    PKG_VERSION=${VERSION//[!0-9]/}.0.0
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/pgsty/mc/releases/download/$VERSION/mcli_${PKG_VERSION}_linux_$PKG_ARCH.tar.gz -O "$tmpdir/mcli.tar.gz"
    tar --no-same-owner -xzf "$tmpdir/mcli.tar.gz" -C "$tmpdir" mcli # as root tar would keep the archive's uid 1001
    install_linux_bin "$tmpdir/mcli" mcli
    rm -rf "$tmpdir"
  fi

  # Midnight Commander can stay installed: in interactive shells the mc alias below takes precedence over /usr/bin/mc
  # instead of mcli --autocompletion: that appends to the passwd user's .bashrc (ignores $HOME), outside of any section.
  # Completion works for the alias too: mcli treats calls for "mc" as completion requests, whatever its own name
  local mcli_bin=$BIN_PATH/mcli
  if [[ $PLATFORM == microos ]]; then
    mcli_bin=$(command -v mcli)
  fi
  add_to_profile silo "complete -C $mcli_bin mcli
alias mc=mcli
complete -C $mcli_bin mc"
  mcli --version
}

download_yq() {
  VERSION=$(gh_latest mikefarah/yq)
  if [[ "$(installed_version yq --version)" == "$VERSION" ]]; then
    echo "yq $VERSION already installed, skipping download"
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/mikefarah/yq/releases/latest/download/yq_linux_$PKG_ARCH -O "$tmpdir/yq"
    chmod +x "$tmpdir/yq"
    $USE_SUDO mv -f "$tmpdir/yq" $BIN_PATH
    rm -rf "$tmpdir"
  fi
}

function yq_install() {
  begin_install || return 0
  setup_cli yq download_yq
  add_to_profile yq "source $COMPLETION_FOLDER/yq"
  yq --version
}

function ccat_install() {
  begin_install termux:go || return 0
  log_red "Installing ccat"

  VERSION=$(gh_latest batmac/ccat)
  if [[ "$(installed_version ccat --version)" == "$VERSION" ]]; then
    echo "ccat $VERSION already installed, skipping build"
  else
    if [[ "$TERMUX" == "true" ]]; then
      tmpdir="$(mktemp -d)"
      git clone https://github.com/batmac/ccat.git "$tmpdir/ccat"
      pushd "$tmpdir/ccat"
      git checkout v$VERSION
      sed -i 's/var Default = BuildDefaultAndTest/var Default = BuildDefault/g' magefiles/magefile.go
      make build
      mv -f ccat $BIN_PATH
      popd
      rm -rf "$tmpdir"
    else
      tmpdir="$(mktemp -d)"
      $_WGET https://github.com/batmac/ccat/releases/download/v$VERSION/ccat-$VERSION-linux-$PKG_ARCH.tar.gz -O "$tmpdir/ccat.tar.gz"
      tar -xvf "$tmpdir/ccat.tar.gz" -C "$tmpdir"
      install_linux_bin "$tmpdir/ccat" ccat
      rm -rf "$tmpdir"
    fi
  fi

  add_to_profile ccat "alias cat=ccat
alias _cat='command cat'"
  ccat --version
}

download_talosctl() {
  VERSION=$(gh_latest siderolabs/talos)
  if [[ "$(installed_version talosctl version --client)" == "$VERSION" ]]; then
    echo "talosctl $VERSION already installed, skipping download"
  else
    # direct download instead of talos.dev/install: that one exits early whenever talosctl exists (so it never
    # upgraded) and ignores TALOSCTL_VERSION. Checked against the release's checksums, as the installer did.
    local asset=talosctl-linux-$PKG_ARCH
    tmpdir="$(mktemp -d)"
    $_WGET "https://github.com/siderolabs/talos/releases/download/v$VERSION/$asset" -O "$tmpdir/$asset"
    $_WGET "https://github.com/siderolabs/talos/releases/download/v$VERSION/sha256sum.txt" -O "$tmpdir/sha256sum.txt"
    (cd "$tmpdir" && grep " $asset\$" sha256sum.txt | sha256sum -c -)
    chmod +x "$tmpdir/$asset"
    install_linux_bin "$tmpdir/$asset" talosctl
    rm -rf "$tmpdir"
  fi
}

function talosctl_install() {
  begin_install || return 0
  setup_cli talosctl download_talosctl
  add_to_profile talosctl "source $COMPLETION_FOLDER/talosctl
alias tctl=talosctl"
  talosctl version --client
}

function python_install() {
  begin_install || return 0
  log_red "Installing python"
  if [[ "$TERMUX" == "true" ]]; then
    apt install -y python
    pip install pipx
  elif [[ $PLATFORM == microos ]]; then
    if ! command -v python >/dev/null; then
      ln -s /usr/bin/python3 "$BIN_PATH/python"
    fi
  else
    as_root apt-get install -y python3 python3-pip python-is-python3 python3-setuptools pip pipx
  fi
  python --version
}

function speedtest_install() {
  begin_install || return 0
  log_red "Installing speedtest"

  add_to_profile speedtest 'alias speedtest="wget -O /dev/null https://proof.ovh.net/files/10Gb.dat"
alias fast=speedtest'
}

download_operator_sdk() {
  VERSION=$(gh_latest operator-framework/operator-sdk)
  if [[ "$(installed_version operator-sdk version)" == "$VERSION" ]]; then
    echo "operator-sdk $VERSION already installed, skipping build"
  else
    if [[ "$TERMUX" == "true" ]]; then
      tmpdir="$(mktemp -d)"
      git clone https://github.com/operator-framework/operator-sdk.git "$tmpdir/operator-sdk"
      pushd "$tmpdir/operator-sdk"
      git checkout v$VERSION
      make install
      popd
      rm -rf "$tmpdir"
    else
      tmpdir="$(mktemp -d)"
      $_WGET https://github.com/operator-framework/operator-sdk/releases/latest/download/operator-sdk_linux_${PKG_ARCH} -O "$tmpdir/operator-sdk"
      chmod +x "$tmpdir/operator-sdk"
      $USE_SUDO mv -f "$tmpdir/operator-sdk" $BIN_PATH
      rm -rf "$tmpdir"
    fi
  fi
}

function operator_sdk_install() {
  begin_install termux:go || return 0
  setup_cli operator-sdk download_operator_sdk
  add_to_profile operator_sdk "source $COMPLETION_FOLDER/operator-sdk"
  operator-sdk version
}

download_argocd() {
  VERSION=$(gh_latest argoproj/argo-cd)
  if [[ "$(installed_version argocd version --client --short)" == "$VERSION" ]]; then
    echo "argocd $VERSION already installed, skipping download"
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/argoproj/argo-cd/releases/latest/download/argocd-linux-$PKG_ARCH -O "$tmpdir/argocd"
    chmod +x "$tmpdir/argocd"
    install_linux_bin "$tmpdir/argocd" argocd
    rm -rf "$tmpdir"
  fi
}

function argocd_install() {
  begin_install || return 0
  setup_cli argocd download_argocd
  add_to_profile argocd "source $COMPLETION_FOLDER/argocd"
  argocd version --client
}

download_virtctl() {
  VERSION=$($_CURL https://storage.googleapis.com/kubevirt-prow/release/kubevirt/kubevirt/stable.txt)

  if [[ $PLATFORM == debian ]]; then
    kubectl krew install virt
  fi

  if [[ "$(installed_version virtctl version --client)" == "${VERSION#v}" ]]; then
    echo "virtctl $VERSION already installed, skipping download"
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/kubevirt/kubevirt/releases/download/${VERSION}/virtctl-${VERSION}-linux-$PKG_ARCH -O "$tmpdir/virtctl"
    chmod +x "$tmpdir/virtctl"
    install_linux_bin "$tmpdir/virtctl" virtctl
    rm -rf "$tmpdir"
  fi
}

function virtctl_install() {
  begin_install kubectl debian:krew || return 0
  log_red "Installing virtctl"
  if [[ $PLATFORM == microos ]]; then
    kubectl_plugin virt /usr/bin/virtctl
  else
    download_virtctl
  fi
  write_completion virtctl
  add_to_profile virtctl "source $COMPLETION_FOLDER/virtctl
alias v=virtctl
alias vc=virtctl
complete -F __start_virtctl v
complete -F __start_virtctl vc"
  virtctl version --client
}

function node_install() {
  begin_install || return 0
  log_red "Installing Node.js and npm"

  if [[ $PLATFORM == termux ]]; then
    # npm depends on either nodejs or nodejs-lts, preserving the user's choice.
    apt install -y npm
  elif [[ $PLATFORM == debian ]]; then
    as_root apt-get -y install libatomic1 # needed by the official Node.js binaries

    # node comes from n, not from apt's npm: that one pulls in ~540 packages (~750 MB) whose node n shadows anyway.
    # Bootstrap n directly when it's missing; afterwards npm keeps it updated.
    if ! command -v n >/dev/null; then
      $_CURL -fL https://raw.githubusercontent.com/tj/n/master/bin/n | as_root bash -s install lts
    fi

    if [ -n "$http_proxy" ]; then
      echo using proxy for npm
      npm config set proxy "$http_proxy"
      npm config set https-proxy "$http_proxy"
    fi

    as_root npm install -g n
    as_root n lts
  fi
  node --version
  npm --version
}

# Fetch the same binary as the tree-sitter-cli npm installer, so Neovim can
# install without Node.js or a global npm install-script exception.
download_tree_sitter() {
  local version tmpdir arch=${PKG_ARCH/amd64/x64}
  version=$(gh_latest tree-sitter/tree-sitter)
  if [[ $(installed_version tree-sitter --version) == "$version" ]]; then
    echo "tree-sitter $version already installed, skipping download"
    return 0
  fi
  tmpdir=$(mktemp -d)
  $_WGET "https://github.com/tree-sitter/tree-sitter/releases/download/v$version/tree-sitter-linux-$arch.gz" -O "$tmpdir/tree-sitter.gz"
  gzip -d "$tmpdir/tree-sitter.gz"
  chmod 755 "$tmpdir/tree-sitter"
  install_linux_bin "$tmpdir/tree-sitter" tree-sitter
  rm -rf "$tmpdir"
}

function neovim_install() {
  begin_install termux:go || return 0
  log_red "Installing neovim"

  if [[ "$TERMUX" == "true" ]]; then
    # stylua packaged instead of cargo install: that compiled it, with a rust toolchain (~600 MB) installed just for it
    apt install -y ruby neovim lua54 luarocks lua-language-server stylua tree-sitter
    go install github.com/hashicorp/terraform-ls@latest
  elif [[ $PLATFORM == debian ]]; then
    # build-essential provides make and gcc for LuaRocks and LuaSocket.
    as_root apt-get -y install ruby-full fd-find lua5.4 liblua5.4-0 liblua5.4-dev build-essential
    download_tree_sitter

    # tarball instead of AppImage: AppImages need FUSE, which containers and minimal hosts don't have.
    # Checks /opt/nvim explicitly so an old AppImage in $BIN_PATH gets replaced too.
    NVIM_DIR=/opt/nvim
    NVIM_ARCH=$OS_ARCH
    if [[ "$OS_ARCH" == "aarch64" ]]; then
      NVIM_ARCH=arm64 # release assets: nvim-linux-x86_64 / nvim-linux-arm64
    fi
    VERSION=$(gh_latest neovim/neovim)
    if [[ "$(installed_version $NVIM_DIR/bin/nvim --version)" == "$VERSION" ]]; then
      echo "neovim $VERSION already installed, skipping download"
    else
      tmpdir="$(mktemp -d)"
      $_WGET https://github.com/neovim/neovim/releases/download/v$VERSION/nvim-linux-$NVIM_ARCH.tar.gz -O "$tmpdir/nvim.tar.gz"
      $USE_SUDO rm -rf $NVIM_DIR
      $USE_SUDO mkdir -p $NVIM_DIR
      $USE_SUDO tar -xzf "$tmpdir/nvim.tar.gz" -C $NVIM_DIR --strip-components=1
      $USE_SUDO ln -sf $NVIM_DIR/bin/nvim $BIN_PATH/nvim
      rm -rf "$tmpdir"
    fi

    tmpdir="$(mktemp -d)"
    $_WGET https://luarocks.org/releases/luarocks-3.13.0.tar.gz -O "$tmpdir/luarocks.tar.gz"
    pushd $tmpdir
    tar -xvf luarocks.tar.gz
    pushd luarocks-*
    as_root bash -c './configure && make && make install'
    as_root luarocks install luasocket
    popd
    popd
    $USE_SUDO rm -rf "$tmpdir"
  fi

  if [[ "$TERMUX" == "true" ]]; then
    # plenary.nvim's curl writes a temp file to $XDG_RUNTIME_DIR, without it to /tmp, which Android doesn't have. Set for
    # nvim instead of running it in proot with a /tmp bound: that made every process nvim starts about 6 times slower.
    add_to_profile neovim "alias vim='XDG_RUNTIME_DIR=\${XDG_RUNTIME_DIR:-\$TMPDIR} nvim'
git config --global core.editor nvim
export EDITOR=nvim
export VISUAL=nvim"
  else
    add_to_profile neovim "alias vim='nvim'
git config --global core.editor nvim
export EDITOR=nvim
export VISUAL=nvim"
  fi

  NEOVIM_SOURCE_GIT=${NEOVIM_SOURCE_GIT:-"https://github.com/lallinger/neovim.git"}

  # NEOVIM_NO_TOUCHY: an existing $HOME/.config/nvim is left completely alone, no re-clone and no patches.
  # Only cloned if missing (fresh machine), as is.
  if [[ "${NEOVIM_NO_TOUCHY}" == "true" ]]; then
    if [[ -e "$HOME/.config/nvim" || -L "$HOME/.config/nvim" ]]; then
      echo "NEOVIM_NO_TOUCHY set, leaving $HOME/.config/nvim untouched"
    else
      git clone "$NEOVIM_SOURCE_GIT" "$HOME/.config/nvim"
    fi
    return 0
  fi

  rm -rf "$HOME/.config/nvim"
  git clone "$NEOVIM_SOURCE_GIT" "$HOME/.config/nvim"

  if [[ "$TERMUX" == "true" ]]; then
    echo 'return {
  {
    "mason-org/mason-lspconfig.nvim",
    opts = function(_, opts)
      -- Ensure ensure_installed exists
      opts.ensure_installed = opts.ensure_installed or {}

      -- Filter out lua_ls from mason-lspconfig specifically
      opts.ensure_installed = vim.tbl_filter(function(server)
        return server ~= "lua_ls"
      end, opts.ensure_installed)
    end,
  },
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        terraformls = {
          mason = false,
          cmd = { vim.fn.expand("$HOME/go/bin/terraform-ls"), "serve" },
        },
        lua_ls = {
          mason = false,
          cmd = { "lua-language-server" },
        },
      },
    },
  },
}' >$HOME/.config/nvim/lua/plugins/lsp.lua

    echo 'return {
  {
    "mason-org/mason.nvim",
    opts = function(_, opts)
      -- Add both variations just to be safe
      local unsupported = { "stylua", "lua-language-server", "lua_ls", "terraformls" }
      opts.ensure_installed = opts.ensure_installed or {}

      local filtered = {}
      for _, pkg in ipairs(opts.ensure_installed) do
        local is_unsupported = false
        for _, unsupp_name in ipairs(unsupported) do
          if pkg == unsupp_name then
            is_unsupported = true
            break
          end
        end
        if not is_unsupported then
          table.insert(filtered, pkg)
        end
      end
      opts.ensure_installed = filtered
    end,
  },
}' >$HOME/.config/nvim/lua/plugins/mason.lua

    # appended: a config from NEOVIM_SOURCE_GIT may set its own options there
    echo 'vim.opt.smoothscroll = false' >>$HOME/.config/nvim/lua/config/options.lua
  fi

  if [[ $PLATFORM != microos ]]; then
    as_root gem install --no-document neovim
  fi

  export OSC52_FIX='-- fix for terminal copy/paste timeout
function no_paste(reg)
    return function(lines)
        -- Do nothing! We cant paste with OSC52
    end
end

vim.g.clipboard = {
    name = "OSC 52",
    copy = {
         ["+"] = require("vim.ui.clipboard.osc52").copy("+"),
         ["*"] = require("vim.ui.clipboard.osc52").copy("*"),
    },
    paste = {
        ["+"] = no_paste("+"), -- Pasting disabled
        ["*"] = no_paste("*"), -- Pasting disabled
    }
}'

  export OSC52_FIX_TERMUX='-- fix for windows terminal copy/paste timeout
function no_paste(reg)
    return function(lines)
        -- Do nothing! We cant paste with OSC52
    end
end

vim.g.clipboard = {
    name = "OSC 52",
    copy = {
         ["+"] = "termux-clipboard-set",
         ["*"] = "termux-clipboard-set",
    },
    paste = {
        ["+"] = "termux-clipboard-get",
         ["*"] = "termux-clipboard-get",
    }
}
vim.opt.clipboard = "unnamedplus"'

  if [[ "$TERMUX" == "true" ]]; then
    log_red "on termux"
    echo "$OSC52_FIX_TERMUX" >>"$HOME/.config/nvim/init.lua"
  else
    log_red "on normal linux"
    echo "$OSC52_FIX" >>"$HOME/.config/nvim/init.lua"
  fi

}

function antigravity_install() {
  begin_install || return 0
  log_red "Installing antigravity"

  # native installer puts the binary in ~/.local/bin and self-updates; must not run with sudo.
  # It picks the matching build itself (glibc/musl, and the Bionic one on termux).
  if [[ $PLATFORM != microos ]]; then
    export PATH="$PATH:$HOME/.local/bin"
    add_to_profile antigravity 'export PATH="$PATH:$HOME/.local/bin"'
  fi
  if command -v agy >/dev/null; then
    # the installer exits early once agy exists, updates go through agy itself
    agy update || log_red "agy update failed, keeping the installed version"
  else
    $_CURL -fL https://antigravity.google/cli/install.sh | bash
  fi

  # GEMINI_API_KEY only gets used by agy with "modelProvider": "gemini" in settings.json, by default it signs in with a Google account
  # merge instead of overwrite: agy keeps its own state (chosen model, trusted workspaces) in this file.
  # Telemetry has no settings.json key, it's stored with the account -> disable via /config
  local settings=$HOME/.gemini/antigravity-cli/settings.json
  mkdir -p "$(dirname "$settings")"
  [[ -s "$settings" ]] || echo '{}' >"$settings"
  jq '. + {"editorMode": "vim"}' "$settings" >"$settings.tmp"
  mv -f "$settings.tmp" "$settings"

  agy --version
}

function codex_install() {
  begin_install || return 0
  log_red "Installing codex"

  if [[ "$TERMUX" == "true" ]]; then
    apt install -y codex
  elif [[ $PLATFORM == debian ]]; then
    # Standalone installer instead of npm: no node needed, puts the binary in ~/.local/bin and self-updates; must not
    # run with sudo. Only downloads if a newer release exists. Non-interactive: it would ask on /dev/tty whether to
    # uninstall an npm-installed codex and whether to start codex.
    # Earlier versions of this script installed codex via npm: removed first, otherwise two codex binaries end up on
    # PATH and the installer appends its own PATH block to .bashrc. It leaves .bashrc alone with ~/.local/bin on PATH,
    # that goes into the profile section below instead.
    if command -v npm >/dev/null && as_root npm ls -g @openai/codex >/dev/null 2>&1; then
      as_root npm uninstall -g @openai/codex
    fi
    export PATH="$PATH:$HOME/.local/bin"
    $_CURL -fL https://chatgpt.com/codex/install.sh | CODEX_INSTALL_DIR="$HOME/.local/bin" CODEX_NON_INTERACTIVE=1 sh
  fi

  write_completion codex
  local profile="source $COMPLETION_FOLDER/codex"
  if [[ $PLATFORM != microos ]]; then
    profile+='
export PATH="$PATH:$HOME/.local/bin"'
  fi
  add_to_profile codex "$profile"'
alias co=codex'
  codex --version
}

function opencode_install() {
  begin_install || return 0
  log_red "Installing opencode"

  if [[ "$TERMUX" == "true" ]]; then
    # No opencode build for Android, the official installer downloads the glibc linux one: Android can't run that.
    # opencode-bionic (https://github.com/bd-loser/opencode-bionic) builds every upstream release natively for Termux,
    # into a signed apt repository. From then on the apt-get update and upgrade in prepare keep it updated.
    if [[ "$OS_ARCH" != "aarch64" ]]; then
      log_red "skipping, opencode-bionic only builds aarch64"
      return
    fi
    local repo=https://bd-loser.github.io/opencode-bionic keyring=$PREFIX/etc/apt/keyrings/opencode-bionic.gpg
    local list=$PREFIX/etc/apt/sources.list.d/opencode-bionic.list
    # The key is only fetched on the first run, a later run can't swap it unnoticed. signed-by: it only counts for this
    # repository, not for all of them like a key in trusted.gpg.d
    if [[ ! -f "$keyring" ]]; then
      mkdir -p $PREFIX/etc/apt/keyrings
      $_CURL -fL "$repo/opencode-bionic.gpg" -o "$keyring.part"
      mv "$keyring.part" "$keyring"
    fi
    # a third party repository: nothing but opencode may come from it, so it can't replace any other package
    echo 'Package: *
Pin: origin bd-loser.github.io
Pin-Priority: -1

Package: opencode
Pin: origin bd-loser.github.io
Pin-Priority: 500' >$PREFIX/etc/apt/preferences.d/opencode-bionic
    local source="deb [arch=aarch64 signed-by=$keyring] $repo stable main"
    if [[ ! -f "$list" || "$(<"$list")" != "$source" ]]; then
      echo "$source" >"$list"
      apt-get update
    fi
    apt install -y opencode
    # earlier versions of this script ran the official installer here too: its glibc build can't run, and its bin dir
    # came first on PATH
    rm -rf "$HOME/.opencode/bin"
    rmdir "$HOME/.opencode" 2>/dev/null || true
  elif [[ $PLATFORM == debian ]]; then
    # native installer puts the binary in ~/.opencode/bin; must not run with sudo.
    # --no-modify-path: PATH goes into the profile section below instead of an unmanaged .bashrc line
    export PATH="$HOME/.opencode/bin:$PATH"
    if [[ -x $HOME/.opencode/bin/opencode ]]; then
      # the installer downloads on every run, upgrade skips by itself if already on the latest version
      opencode upgrade --method curl || log_red "opencode upgrade failed, keeping the installed version"
    else
      $_CURL -fL https://opencode.ai/v2/install | bash -s -- --no-modify-path
    fi
  fi

  # V2 permission rules, the last matching rule wins: everything asks, read-only tools and shell commands are allowed.
  # - shell allow patterns only use a trailing "*" ("ls *" also matches a bare "ls"). A "*" in the middle could
  #   swallow a mutating subcommand: "kubectl * get *" would match "kubectl delete ns prod get".
  # - pipes, ";", "&&" and $(...) are split by opencode, every part has to match on its own.
  # - the shell resource is the raw command text incl. redirects, so "cat *" also matches "cat > file". The ask rules
  #   at the end send write/exec flags of allowed commands, redirects into files and .env files back to a prompt.
  #   Best effort: "2>/dev/null" and "2>&1" stay allowed, but so do "2>file" and unspaced "cmd>file".
  # - external_directory is only a gate in front of read/edit/shell outside the project; those keep their own rules
  if [[ ! -f $HOME/.config/opencode/opencode.json ]]; then
    mkdir -p "$HOME/.config/opencode"
    local package_rules
    if [[ $PLATFORM == microos ]]; then
      package_rules='    { "action": "shell", "resource": "rpm -qa", "effect": "allow" },
    { "action": "shell", "resource": "zypper repos", "effect": "allow" },'
    else
      package_rules='    { "action": "shell", "resource": "dpkg -l *", "effect": "allow" },
    { "action": "shell", "resource": "dpkg -L *", "effect": "allow" },
    { "action": "shell", "resource": "dpkg -s *", "effect": "allow" },
    { "action": "shell", "resource": "dpkg -S *", "effect": "allow" },
    { "action": "shell", "resource": "dpkg-query *", "effect": "allow" },
    { "action": "shell", "resource": "apt list *", "effect": "allow" },
    { "action": "shell", "resource": "apt show *", "effect": "allow" },
    { "action": "shell", "resource": "apt policy *", "effect": "allow" },
    { "action": "shell", "resource": "apt-cache *", "effect": "allow" },'
    fi
    echo '{
  "$schema": "https://opencode.ai/config.json",
  "permissions": [
    { "action": "*", "resource": "*", "effect": "ask" },
    { "action": "webfetch", "resource": "*", "effect": "allow" },
    { "action": "read", "resource": "*", "effect": "allow" },
    { "action": "read", "resource": "*.env", "effect": "ask" },
    { "action": "read", "resource": "*.env.*", "effect": "ask" },
    { "action": "read", "resource": "*.env.example", "effect": "allow" },
    { "action": "glob", "resource": "*", "effect": "allow" },
    { "action": "grep", "resource": "*", "effect": "allow" },
    { "action": "external_directory", "resource": "*", "effect": "allow" },

    { "action": "shell", "resource": "ls *", "effect": "allow" },
    { "action": "shell", "resource": "tree *", "effect": "allow" },
    { "action": "shell", "resource": "pwd *", "effect": "allow" },
    { "action": "shell", "resource": "cd *", "effect": "allow" },
    { "action": "shell", "resource": "cat *", "effect": "allow" },
    { "action": "shell", "resource": "head *", "effect": "allow" },
    { "action": "shell", "resource": "tail *", "effect": "allow" },
    { "action": "shell", "resource": "nl *", "effect": "allow" },
    { "action": "shell", "resource": "wc *", "effect": "allow" },
    { "action": "shell", "resource": "file *", "effect": "allow" },
    { "action": "shell", "resource": "stat *", "effect": "allow" },
    { "action": "shell", "resource": "realpath *", "effect": "allow" },
    { "action": "shell", "resource": "readlink *", "effect": "allow" },
    { "action": "shell", "resource": "basename *", "effect": "allow" },
    { "action": "shell", "resource": "dirname *", "effect": "allow" },
    { "action": "shell", "resource": "du *", "effect": "allow" },
    { "action": "shell", "resource": "df *", "effect": "allow" },
    { "action": "shell", "resource": "find *", "effect": "allow" },
    { "action": "shell", "resource": "locate *", "effect": "allow" },
    { "action": "shell", "resource": "grep *", "effect": "allow" },
    { "action": "shell", "resource": "egrep *", "effect": "allow" },
    { "action": "shell", "resource": "zgrep *", "effect": "allow" },
    { "action": "shell", "resource": "zcat *", "effect": "allow" },
    { "action": "shell", "resource": "rg *", "effect": "allow" },
    { "action": "shell", "resource": "sort *", "effect": "allow" },
    { "action": "shell", "resource": "uniq *", "effect": "allow" },
    { "action": "shell", "resource": "cut *", "effect": "allow" },
    { "action": "shell", "resource": "tr *", "effect": "allow" },
    { "action": "shell", "resource": "column *", "effect": "allow" },
    { "action": "shell", "resource": "paste *", "effect": "allow" },
    { "action": "shell", "resource": "join *", "effect": "allow" },
    { "action": "shell", "resource": "comm *", "effect": "allow" },
    { "action": "shell", "resource": "diff *", "effect": "allow" },
    { "action": "shell", "resource": "cmp *", "effect": "allow" },
    { "action": "shell", "resource": "tac *", "effect": "allow" },
    { "action": "shell", "resource": "strings *", "effect": "allow" },
    { "action": "shell", "resource": "hexdump *", "effect": "allow" },
    { "action": "shell", "resource": "od *", "effect": "allow" },
    { "action": "shell", "resource": "base64 *", "effect": "allow" },
    { "action": "shell", "resource": "jq *", "effect": "allow" },
    { "action": "shell", "resource": "yq *", "effect": "allow" },
    { "action": "shell", "resource": "md5sum *", "effect": "allow" },
    { "action": "shell", "resource": "sha256sum *", "effect": "allow" },
    { "action": "shell", "resource": "echo *", "effect": "allow" },
    { "action": "shell", "resource": "printf *", "effect": "allow" },
    { "action": "shell", "resource": "true", "effect": "allow" },
    { "action": "shell", "resource": "false", "effect": "allow" },
    { "action": "shell", "resource": "test *", "effect": "allow" },
    { "action": "shell", "resource": "[ *", "effect": "allow" },
    { "action": "shell", "resource": "seq *", "effect": "allow" },
    { "action": "shell", "resource": "sleep *", "effect": "allow" },
    { "action": "shell", "resource": "date *", "effect": "allow" },
    { "action": "shell", "resource": "env", "effect": "allow" },
    { "action": "shell", "resource": "printenv *", "effect": "allow" },
    { "action": "shell", "resource": "which *", "effect": "allow" },
    { "action": "shell", "resource": "whereis *", "effect": "allow" },
    { "action": "shell", "resource": "type *", "effect": "allow" },
    { "action": "shell", "resource": "command -v *", "effect": "allow" },

    { "action": "shell", "resource": "uname *", "effect": "allow" },
    { "action": "shell", "resource": "nproc *", "effect": "allow" },
    { "action": "shell", "resource": "uptime *", "effect": "allow" },
    { "action": "shell", "resource": "free *", "effect": "allow" },
    { "action": "shell", "resource": "vmstat *", "effect": "allow" },
    { "action": "shell", "resource": "lscpu *", "effect": "allow" },
    { "action": "shell", "resource": "lsblk *", "effect": "allow" },
    { "action": "shell", "resource": "lspci *", "effect": "allow" },
    { "action": "shell", "resource": "lsusb *", "effect": "allow" },
    { "action": "shell", "resource": "lsmod", "effect": "allow" },
    { "action": "shell", "resource": "lsb_release *", "effect": "allow" },
    { "action": "shell", "resource": "findmnt *", "effect": "allow" },
    { "action": "shell", "resource": "mount", "effect": "allow" },
    { "action": "shell", "resource": "whoami", "effect": "allow" },
    { "action": "shell", "resource": "id *", "effect": "allow" },
    { "action": "shell", "resource": "groups *", "effect": "allow" },
    { "action": "shell", "resource": "who *", "effect": "allow" },
    { "action": "shell", "resource": "w", "effect": "allow" },
    { "action": "shell", "resource": "last *", "effect": "allow" },
    { "action": "shell", "resource": "getent *", "effect": "allow" },
    { "action": "shell", "resource": "crontab -l", "effect": "allow" },
    { "action": "shell", "resource": "hostname", "effect": "allow" },
    { "action": "shell", "resource": "hostname -f", "effect": "allow" },
    { "action": "shell", "resource": "hostname -s", "effect": "allow" },
    { "action": "shell", "resource": "hostname -I", "effect": "allow" },
    { "action": "shell", "resource": "hostnamectl", "effect": "allow" },
    { "action": "shell", "resource": "hostnamectl status *", "effect": "allow" },
    { "action": "shell", "resource": "timedatectl", "effect": "allow" },
    { "action": "shell", "resource": "timedatectl status *", "effect": "allow" },

    { "action": "shell", "resource": "ps *", "effect": "allow" },
    { "action": "shell", "resource": "pgrep *", "effect": "allow" },
    { "action": "shell", "resource": "pidof *", "effect": "allow" },
    { "action": "shell", "resource": "pstree *", "effect": "allow" },
    { "action": "shell", "resource": "top -b*", "effect": "allow" },
    { "action": "shell", "resource": "lsof *", "effect": "allow" },
    { "action": "shell", "resource": "journalctl *", "effect": "allow" },
    { "action": "shell", "resource": "dmesg *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl", "effect": "allow" },
    { "action": "shell", "resource": "systemctl --failed", "effect": "allow" },
    { "action": "shell", "resource": "systemctl status *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl show *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl cat *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl list-units *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl list-unit-files *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl list-timers *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl list-dependencies *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl is-active *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl is-enabled *", "effect": "allow" },
    { "action": "shell", "resource": "systemctl is-failed *", "effect": "allow" },

    { "action": "shell", "resource": "ip a", "effect": "allow" },
    { "action": "shell", "resource": "ip addr", "effect": "allow" },
    { "action": "shell", "resource": "ip link", "effect": "allow" },
    { "action": "shell", "resource": "ip route", "effect": "allow" },
    { "action": "shell", "resource": "ip r", "effect": "allow" },
    { "action": "shell", "resource": "ip neigh", "effect": "allow" },
    { "action": "shell", "resource": "ip -br a", "effect": "allow" },
    { "action": "shell", "resource": "ip -br link", "effect": "allow" },
    { "action": "shell", "resource": "ip a show *", "effect": "allow" },
    { "action": "shell", "resource": "ip addr show *", "effect": "allow" },
    { "action": "shell", "resource": "ip link show *", "effect": "allow" },
    { "action": "shell", "resource": "ip route show *", "effect": "allow" },
    { "action": "shell", "resource": "ip route get *", "effect": "allow" },
    { "action": "shell", "resource": "ss *", "effect": "allow" },
    { "action": "shell", "resource": "netstat *", "effect": "allow" },
    { "action": "shell", "resource": "ping *", "effect": "allow" },
    { "action": "shell", "resource": "dig *", "effect": "allow" },
    { "action": "shell", "resource": "nslookup *", "effect": "allow" },
    { "action": "shell", "resource": "host *", "effect": "allow" },
    { "action": "shell", "resource": "traceroute *", "effect": "allow" },
    { "action": "shell", "resource": "openssl x509 *", "effect": "allow" },
    { "action": "shell", "resource": "openssl version *", "effect": "allow" },

'"$package_rules"'
    { "action": "shell", "resource": "pip list *", "effect": "allow" },
    { "action": "shell", "resource": "pip show *", "effect": "allow" },
    { "action": "shell", "resource": "pip freeze *", "effect": "allow" },
    { "action": "shell", "resource": "npm ls *", "effect": "allow" },
    { "action": "shell", "resource": "npm list *", "effect": "allow" },
    { "action": "shell", "resource": "npm view *", "effect": "allow" },
    { "action": "shell", "resource": "python --version", "effect": "allow" },
    { "action": "shell", "resource": "python3 --version", "effect": "allow" },
    { "action": "shell", "resource": "node --version", "effect": "allow" },
    { "action": "shell", "resource": "go version *", "effect": "allow" },
    { "action": "shell", "resource": "go env *", "effect": "allow" },

    { "action": "shell", "resource": "git --version", "effect": "allow" },
    { "action": "shell", "resource": "git version *", "effect": "allow" },
    { "action": "shell", "resource": "git status *", "effect": "allow" },
    { "action": "shell", "resource": "git diff *", "effect": "allow" },
    { "action": "shell", "resource": "git log *", "effect": "allow" },
    { "action": "shell", "resource": "git show *", "effect": "allow" },
    { "action": "shell", "resource": "git --no-pager diff *", "effect": "allow" },
    { "action": "shell", "resource": "git --no-pager log *", "effect": "allow" },
    { "action": "shell", "resource": "git --no-pager show *", "effect": "allow" },
    { "action": "shell", "resource": "git blame *", "effect": "allow" },
    { "action": "shell", "resource": "git shortlog *", "effect": "allow" },
    { "action": "shell", "resource": "git describe *", "effect": "allow" },
    { "action": "shell", "resource": "git rev-parse *", "effect": "allow" },
    { "action": "shell", "resource": "git rev-list *", "effect": "allow" },
    { "action": "shell", "resource": "git ls-files *", "effect": "allow" },
    { "action": "shell", "resource": "git ls-tree *", "effect": "allow" },
    { "action": "shell", "resource": "git ls-remote *", "effect": "allow" },
    { "action": "shell", "resource": "git cat-file *", "effect": "allow" },
    { "action": "shell", "resource": "git grep *", "effect": "allow" },
    { "action": "shell", "resource": "git merge-base *", "effect": "allow" },
    { "action": "shell", "resource": "git for-each-ref *", "effect": "allow" },
    { "action": "shell", "resource": "git show-ref *", "effect": "allow" },
    { "action": "shell", "resource": "git check-ignore *", "effect": "allow" },
    { "action": "shell", "resource": "git diff-tree *", "effect": "allow" },
    { "action": "shell", "resource": "git reflog", "effect": "allow" },
    { "action": "shell", "resource": "git reflog show *", "effect": "allow" },
    { "action": "shell", "resource": "git stash list *", "effect": "allow" },
    { "action": "shell", "resource": "git stash show *", "effect": "allow" },
    { "action": "shell", "resource": "git worktree list *", "effect": "allow" },
    { "action": "shell", "resource": "git submodule status *", "effect": "allow" },
    { "action": "shell", "resource": "git remote", "effect": "allow" },
    { "action": "shell", "resource": "git remote -v", "effect": "allow" },
    { "action": "shell", "resource": "git remote show *", "effect": "allow" },
    { "action": "shell", "resource": "git remote get-url *", "effect": "allow" },
    { "action": "shell", "resource": "git config get *", "effect": "allow" },
    { "action": "shell", "resource": "git config list *", "effect": "allow" },
    { "action": "shell", "resource": "git config --get *", "effect": "allow" },
    { "action": "shell", "resource": "git config --get-all *", "effect": "allow" },
    { "action": "shell", "resource": "git config --get-regexp *", "effect": "allow" },
    { "action": "shell", "resource": "git config --list *", "effect": "allow" },
    { "action": "shell", "resource": "git config -l *", "effect": "allow" },
    { "action": "shell", "resource": "git branch", "effect": "allow" },
    { "action": "shell", "resource": "git branch -a", "effect": "allow" },
    { "action": "shell", "resource": "git branch -r", "effect": "allow" },
    { "action": "shell", "resource": "git branch -v", "effect": "allow" },
    { "action": "shell", "resource": "git branch -vv", "effect": "allow" },
    { "action": "shell", "resource": "git branch --show-current", "effect": "allow" },
    { "action": "shell", "resource": "git branch --list *", "effect": "allow" },
    { "action": "shell", "resource": "git branch --contains *", "effect": "allow" },
    { "action": "shell", "resource": "git branch --merged *", "effect": "allow" },
    { "action": "shell", "resource": "git branch --no-merged *", "effect": "allow" },
    { "action": "shell", "resource": "git tag", "effect": "allow" },
    { "action": "shell", "resource": "git tag -l *", "effect": "allow" },
    { "action": "shell", "resource": "git tag --list *", "effect": "allow" },
    { "action": "shell", "resource": "git tag --contains *", "effect": "allow" },
    { "action": "shell", "resource": "git tag --points-at *", "effect": "allow" },

    { "action": "shell", "resource": "kubectl get *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl describe *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl logs *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl top *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl explain *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl events *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl api-resources *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl api-versions *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl cluster-info *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl version *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl auth can-i *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl auth whoami *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl config view *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl config get-contexts *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl config get-clusters *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl config current-context *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl rollout status *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl rollout history *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl diff *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl kustomize *", "effect": "allow" },
    { "action": "shell", "resource": "kubectl plugin list *", "effect": "allow" },
    { "action": "shell", "resource": "kustomize build *", "effect": "allow" },
    { "action": "shell", "resource": "kubectx", "effect": "allow" },
    { "action": "shell", "resource": "kubectx -c", "effect": "allow" },
    { "action": "shell", "resource": "kubens", "effect": "allow" },
    { "action": "shell", "resource": "kubens -c", "effect": "allow" },

    { "action": "shell", "resource": "oc get *", "effect": "allow" },
    { "action": "shell", "resource": "oc describe *", "effect": "allow" },
    { "action": "shell", "resource": "oc logs *", "effect": "allow" },
    { "action": "shell", "resource": "oc top *", "effect": "allow" },
    { "action": "shell", "resource": "oc adm top *", "effect": "allow" },
    { "action": "shell", "resource": "oc explain *", "effect": "allow" },
    { "action": "shell", "resource": "oc events *", "effect": "allow" },
    { "action": "shell", "resource": "oc api-resources *", "effect": "allow" },
    { "action": "shell", "resource": "oc api-versions *", "effect": "allow" },
    { "action": "shell", "resource": "oc cluster-info *", "effect": "allow" },
    { "action": "shell", "resource": "oc version *", "effect": "allow" },
    { "action": "shell", "resource": "oc whoami *", "effect": "allow" },
    { "action": "shell", "resource": "oc project", "effect": "allow" },
    { "action": "shell", "resource": "oc projects *", "effect": "allow" },
    { "action": "shell", "resource": "oc status *", "effect": "allow" },
    { "action": "shell", "resource": "oc auth can-i *", "effect": "allow" },
    { "action": "shell", "resource": "oc config view *", "effect": "allow" },
    { "action": "shell", "resource": "oc config get-contexts *", "effect": "allow" },
    { "action": "shell", "resource": "oc config current-context *", "effect": "allow" },
    { "action": "shell", "resource": "oc rollout status *", "effect": "allow" },
    { "action": "shell", "resource": "oc rollout history *", "effect": "allow" },
    { "action": "shell", "resource": "oc diff *", "effect": "allow" },
    { "action": "shell", "resource": "oc kustomize *", "effect": "allow" },

    { "action": "shell", "resource": "terraform version *", "effect": "allow" },
    { "action": "shell", "resource": "terraform -version", "effect": "allow" },
    { "action": "shell", "resource": "terraform validate *", "effect": "allow" },
    { "action": "shell", "resource": "terraform fmt -check *", "effect": "allow" },
    { "action": "shell", "resource": "terraform plan *", "effect": "allow" },
    { "action": "shell", "resource": "terraform show *", "effect": "allow" },
    { "action": "shell", "resource": "terraform output *", "effect": "allow" },
    { "action": "shell", "resource": "terraform state list *", "effect": "allow" },
    { "action": "shell", "resource": "terraform state show *", "effect": "allow" },
    { "action": "shell", "resource": "terraform providers", "effect": "allow" },
    { "action": "shell", "resource": "terraform providers schema *", "effect": "allow" },
    { "action": "shell", "resource": "terraform graph *", "effect": "allow" },
    { "action": "shell", "resource": "terraform workspace list *", "effect": "allow" },
    { "action": "shell", "resource": "terraform workspace show *", "effect": "allow" },

    { "action": "shell", "resource": "talosctl version *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl health *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl get *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl dmesg *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl logs *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl service *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl services *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl containers *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl stats *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl processes *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl ps *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl memory *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl mounts *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl netstat *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl list *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl ls *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl read *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl cat *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl usage *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl events *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl time *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl inspect dependencies *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl config info *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl config contexts *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl etcd members *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl etcd status *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl etcd alarm list *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl image list *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl image ls *", "effect": "allow" },
    { "action": "shell", "resource": "talosctl validate *", "effect": "allow" },

    { "action": "shell", "resource": "helm version *", "effect": "allow" },
    { "action": "shell", "resource": "helm env *", "effect": "allow" },
    { "action": "shell", "resource": "helm list *", "effect": "allow" },
    { "action": "shell", "resource": "helm ls *", "effect": "allow" },
    { "action": "shell", "resource": "helm status *", "effect": "allow" },
    { "action": "shell", "resource": "helm history *", "effect": "allow" },
    { "action": "shell", "resource": "helm get *", "effect": "allow" },
    { "action": "shell", "resource": "helm show *", "effect": "allow" },
    { "action": "shell", "resource": "helm search *", "effect": "allow" },
    { "action": "shell", "resource": "helm template *", "effect": "allow" },
    { "action": "shell", "resource": "helm lint *", "effect": "allow" },
    { "action": "shell", "resource": "helm repo list *", "effect": "allow" },
    { "action": "shell", "resource": "helm dependency list *", "effect": "allow" },
    { "action": "shell", "resource": "helm dep list *", "effect": "allow" },
    { "action": "shell", "resource": "helm plugin list *", "effect": "allow" },

    { "action": "shell", "resource": "docker --version", "effect": "allow" },
    { "action": "shell", "resource": "docker version *", "effect": "allow" },
    { "action": "shell", "resource": "docker info *", "effect": "allow" },
    { "action": "shell", "resource": "docker ps *", "effect": "allow" },
    { "action": "shell", "resource": "docker container ls *", "effect": "allow" },
    { "action": "shell", "resource": "docker images *", "effect": "allow" },
    { "action": "shell", "resource": "docker image ls *", "effect": "allow" },
    { "action": "shell", "resource": "docker inspect *", "effect": "allow" },
    { "action": "shell", "resource": "docker container inspect *", "effect": "allow" },
    { "action": "shell", "resource": "docker image inspect *", "effect": "allow" },
    { "action": "shell", "resource": "docker network inspect *", "effect": "allow" },
    { "action": "shell", "resource": "docker volume inspect *", "effect": "allow" },
    { "action": "shell", "resource": "docker logs *", "effect": "allow" },
    { "action": "shell", "resource": "docker container logs *", "effect": "allow" },
    { "action": "shell", "resource": "docker top *", "effect": "allow" },
    { "action": "shell", "resource": "docker port *", "effect": "allow" },
    { "action": "shell", "resource": "docker diff *", "effect": "allow" },
    { "action": "shell", "resource": "docker history *", "effect": "allow" },
    { "action": "shell", "resource": "docker image history *", "effect": "allow" },
    { "action": "shell", "resource": "docker stats *", "effect": "allow" },
    { "action": "shell", "resource": "docker events *", "effect": "allow" },
    { "action": "shell", "resource": "docker system df *", "effect": "allow" },
    { "action": "shell", "resource": "docker network ls *", "effect": "allow" },
    { "action": "shell", "resource": "docker volume ls *", "effect": "allow" },
    { "action": "shell", "resource": "docker context ls *", "effect": "allow" },
    { "action": "shell", "resource": "docker manifest inspect *", "effect": "allow" },
    { "action": "shell", "resource": "docker compose version *", "effect": "allow" },
    { "action": "shell", "resource": "docker compose ls *", "effect": "allow" },
    { "action": "shell", "resource": "docker compose ps *", "effect": "allow" },
    { "action": "shell", "resource": "docker compose logs *", "effect": "allow" },
    { "action": "shell", "resource": "docker compose images *", "effect": "allow" },
    { "action": "shell", "resource": "docker compose top *", "effect": "allow" },

    { "action": "shell", "resource": "argocd version *", "effect": "allow" },
    { "action": "shell", "resource": "argocd context", "effect": "allow" },
    { "action": "shell", "resource": "argocd app list *", "effect": "allow" },
    { "action": "shell", "resource": "argocd app get *", "effect": "allow" },
    { "action": "shell", "resource": "argocd app diff *", "effect": "allow" },
    { "action": "shell", "resource": "argocd app history *", "effect": "allow" },
    { "action": "shell", "resource": "argocd app manifests *", "effect": "allow" },
    { "action": "shell", "resource": "argocd app resources *", "effect": "allow" },
    { "action": "shell", "resource": "argocd app logs *", "effect": "allow" },
    { "action": "shell", "resource": "argocd appset list *", "effect": "allow" },
    { "action": "shell", "resource": "argocd appset get *", "effect": "allow" },
    { "action": "shell", "resource": "argocd proj list *", "effect": "allow" },
    { "action": "shell", "resource": "argocd proj get *", "effect": "allow" },
    { "action": "shell", "resource": "argocd repo list *", "effect": "allow" },
    { "action": "shell", "resource": "argocd repo get *", "effect": "allow" },
    { "action": "shell", "resource": "argocd cluster list *", "effect": "allow" },
    { "action": "shell", "resource": "argocd cluster get *", "effect": "allow" },
    { "action": "shell", "resource": "argocd account get-user-info *", "effect": "allow" },
    { "action": "shell", "resource": "argocd account can-i *", "effect": "allow" },
    { "action": "shell", "resource": "argocd account list *", "effect": "allow" },

    { "action": "shell", "resource": "find *-exec*", "effect": "ask" },
    { "action": "shell", "resource": "find *-ok*", "effect": "ask" },
    { "action": "shell", "resource": "find *-delete*", "effect": "ask" },
    { "action": "shell", "resource": "find *-fprint*", "effect": "ask" },
    { "action": "shell", "resource": "find *-fls*", "effect": "ask" },
    { "action": "shell", "resource": "rg *--pre*", "effect": "ask" },
    { "action": "shell", "resource": "sort *-o*", "effect": "ask" },
    { "action": "shell", "resource": "sort *--compress-program*", "effect": "ask" },
    { "action": "shell", "resource": "tree *-o*", "effect": "ask" },
    { "action": "shell", "resource": "tree *-R*", "effect": "ask" },
    { "action": "shell", "resource": "yq *-i*", "effect": "ask" },
    { "action": "shell", "resource": "yq *-s*", "effect": "ask" },
    { "action": "shell", "resource": "date *-s*", "effect": "ask" },
    { "action": "shell", "resource": "dmesg *-c*", "effect": "ask" },
    { "action": "shell", "resource": "dmesg *-C*", "effect": "ask" },
    { "action": "shell", "resource": "dmesg *-n*", "effect": "ask" },
    { "action": "shell", "resource": "dmesg *-D*", "effect": "ask" },
    { "action": "shell", "resource": "dmesg *-E*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *--vacuum*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *--rotate*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *--flush*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *--sync*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *relinquish-var*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *--setup-keys*", "effect": "ask" },
    { "action": "shell", "resource": "journalctl *--update-catalog*", "effect": "ask" },
    { "action": "shell", "resource": "ss *K*", "effect": "ask" },
    { "action": "shell", "resource": "ss *--kill*", "effect": "ask" },
    { "action": "shell", "resource": "ss *D*", "effect": "ask" },
    { "action": "shell", "resource": "ss *--diag*", "effect": "ask" },
    { "action": "shell", "resource": "openssl *-out*", "effect": "ask" },
    { "action": "shell", "resource": "go env *-w*", "effect": "ask" },
    { "action": "shell", "resource": "go env *-u*", "effect": "ask" },
    { "action": "shell", "resource": "git *--output*", "effect": "ask" },
    { "action": "shell", "resource": "git *--upload-pack*", "effect": "ask" },
    { "action": "shell", "resource": "git *grep*-O*", "effect": "ask" },
    { "action": "shell", "resource": "git *grep*--open-files-in-pager*", "effect": "ask" },
    { "action": "shell", "resource": "kubectl get *secret*", "effect": "ask" },
    { "action": "shell", "resource": "kubectl config view *--raw*", "effect": "ask" },
    { "action": "shell", "resource": "kubectl cluster-info *--output-directory*", "effect": "ask" },
    { "action": "shell", "resource": "kubectl kustomize *-o*", "effect": "ask" },
    { "action": "shell", "resource": "kubectl kustomize *--enable-alpha-plugins*", "effect": "ask" },
    { "action": "shell", "resource": "kubectl kustomize *--enable-exec*", "effect": "ask" },
    { "action": "shell", "resource": "kustomize build *-o*", "effect": "ask" },
    { "action": "shell", "resource": "kustomize build *--enable-alpha-plugins*", "effect": "ask" },
    { "action": "shell", "resource": "kustomize build *--enable-exec*", "effect": "ask" },
    { "action": "shell", "resource": "oc get *secret*", "effect": "ask" },
    { "action": "shell", "resource": "oc config view *--raw*", "effect": "ask" },
    { "action": "shell", "resource": "oc cluster-info *--output-directory*", "effect": "ask" },
    { "action": "shell", "resource": "oc kustomize *-o*", "effect": "ask" },
    { "action": "shell", "resource": "oc kustomize *--enable-alpha-plugins*", "effect": "ask" },
    { "action": "shell", "resource": "oc kustomize *--enable-exec*", "effect": "ask" },
    { "action": "shell", "resource": "oc whoami *-t*", "effect": "ask" },
    { "action": "shell", "resource": "terraform plan *-out*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl service* *start*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl service* *stop*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl health *--run-e2e*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl get *secret*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl get *machineconfig*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl get mc *", "effect": "ask" },
    { "action": "shell", "resource": "talosctl get * mc *", "effect": "ask" },
    { "action": "shell", "resource": "talosctl read */system/*", "effect": "ask" },
    { "action": "shell", "resource": "talosctl cat */system/*", "effect": "ask" },
    { "action": "shell", "resource": "helm get values *", "effect": "ask" },
    { "action": "shell", "resource": "helm get all *", "effect": "ask" },
    { "action": "shell", "resource": "helm get manifest *", "effect": "ask" },
    { "action": "shell", "resource": "helm template *--output-dir*", "effect": "ask" },
    { "action": "shell", "resource": "helm *--post-renderer*", "effect": "ask" },
    { "action": "shell", "resource": "helm *--dependency-update*", "effect": "ask" },
    { "action": "shell", "resource": "argocd *refresh*", "effect": "ask" },

    { "action": "shell", "resource": "* >*", "effect": "ask" },
    { "action": "shell", "resource": "*>>*", "effect": "ask" },
    { "action": "shell", "resource": "*&>*", "effect": "ask" },
    { "action": "shell", "resource": "* 1>*", "effect": "ask" },
    { "action": "shell", "resource": "*\">*", "effect": "ask" },
    { "action": "shell", "resource": "*.env*", "effect": "ask" }
  ]
}' >"$HOME/.config/opencode/opencode.json"
  fi

  if [[ $PLATFORM != debian ]]; then
    add_to_profile opencode 'alias oco=opencode'
  else
    add_to_profile opencode 'export PATH="$HOME/.opencode/bin:$PATH"
alias oco=opencode'
  fi
  opencode --version
}

function claude_install() {
  begin_install || return 0
  log_red "Installing claude"

  local profile='alias cl=claude'
  # native installer puts the binary in ~/.local/bin and auto-updates; must not run with sudo
  if [[ $PLATFORM != microos ]]; then
    export PATH="$PATH:$HOME/.local/bin"
    profile='export PATH="$PATH:$HOME/.local/bin"
alias cl=claude'
  fi

  if [[ "$TERMUX" == "true" ]]; then
    if [[ "$OS_ARCH" != "aarch64" ]]; then
      # its installer fails on anything else
      log_red "skipping, claude-code-android only supports aarch64"
      return
    fi
    # No claude build for Android: claude-code-android runs the official linux-arm64 build through glibc-runner, started
    # by its launcher $PREFIX/bin/claude (~/.local/bin/claude links to it). The launcher looks for a new claude release
    # once a day. Rerunning the installer is safe: on an existing install it refreshes the launcher, then checks for a
    # new release right away.
    # The installer appends a PATH line for ~/.local/bin to .bashrc unless .bashrc already contains its marker
    # comment: written first, the line stays inside this section.
    add_to_profile claude "# claude-code-android: native-install launcher discovery
$profile"
    tmpdir="$(mktemp -d)"
    $_CURL -fL https://raw.githubusercontent.com/ferrumclaudepilgrim/claude-code-android/main/install.sh -o "$tmpdir/install.sh"
    # A new install asks two questions. Run from a file, it reads the answers from stdin: developer tools (git, gh,
    # make, clang, python, ...) yes, Termux:API commands no (termux_install installs termux-api).
    # The CLAUDECODE variables are removed: inside a claude session it would first ask whether to continue anyway,
    # as Android may kill a heavy install under memory pressure. The builds in setup.sh are far heavier than that.
    printf 'y\nn\n' | env -u CLAUDECODE -u CLAUDE_CODE_EXECPATH bash "$tmpdir/install.sh"
    rm -rf "$tmpdir"
    # It backs up settings.json on every run before merging autoUpdates=false and LD_PRELOAD into it. Drop backups
    # identical to the result: the merge changed nothing for them.
    local backup
    for backup in "$HOME"/.claude/settings.json.bak-*; do
      if [[ -f "$backup" ]] && cmp -s "$backup" "$HOME/.claude/settings.json"; then
        rm -f "$backup"
      fi
    done
  else
    VERSION=$($_CURL -f https://downloads.claude.ai/claude-code-releases/latest)
    if [[ "$(installed_version claude --version)" == "$VERSION" ]]; then
      echo "claude $VERSION already installed, skipping download"
    else
      $_CURL -fL https://claude.ai/install.sh | bash
    fi
    add_to_profile claude "$profile"
  fi

  claude --version
}

function vault_install() {
  begin_install || return 0
  log_red "Installing vault"

  VERSION=$(gh_latest hashicorp/vault)
  # Termux: the binary behind the proot wrapper, run directly, printing its version needs neither DNS nor certificates.
  # A vault built from source by earlier versions of this script doesn't count, the wrapper replaces it.
  local vault_bin=vault
  if [[ "$TERMUX" == "true" ]]; then
    vault_bin=$PROOT_BIN_PATH/vault
  fi
  if [[ "$(installed_version "$vault_bin" version)" == "$VERSION" ]]; then
    echo "vault $VERSION already installed, skipping download"
    if [[ "$TERMUX" == "true" ]]; then
      proot_wrapper vault
    fi
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://releases.hashicorp.com/vault/$VERSION/vault_${VERSION}_linux_${PKG_ARCH}.zip -O "$tmpdir/vault.zip"
    unzip "$tmpdir/vault.zip" -d "$tmpdir"
    install_linux_bin "$tmpdir/vault" vault
    rm -rf "$tmpdir"
  fi

  if [[ "$TERMUX" == "true" ]]; then
    # Not -autocomplete-install: without $USER, which Termux doesn't set, the linux build doesn't find the home directory
    # and installs nothing. It would also complete with the binary directly, where secret paths read from the server lack DNS.
    add_to_profile vault "complete -C $BIN_PATH/vault vault"
  else
    vault -autocomplete-install || echo "vault autocomplete already installed"
  fi
  vault version
}

function bitwarden_install() {
  begin_install || return 0
  log_red "Installing bitwarden"

  # repo also releases the SDKs (python-v*, ...) -> only consider bws-vX.Y.Z tags
  VERSION=$(gh_latest bitwarden/sdk-sm bws-v)

  if [[ "$TERMUX" == "true" ]]; then
    export BWS_ARCH=musl
  else
    export BWS_ARCH=gnu
  fi

  if [[ "$(installed_version bws --version)" == "$VERSION" ]]; then
    echo "bitwarden (bws) $VERSION already installed, skipping download"
    if [[ "$TERMUX" == "true" ]]; then
      proot_wrapper bws
    fi
  else
    tmpdir="$(mktemp -d)"
    $_WGET https://github.com/bitwarden/sdk-sm/releases/download/bws-v$VERSION/bws-$OS_ARCH-unknown-linux-$BWS_ARCH-$VERSION.zip -O "$tmpdir/bws.zip"
    unzip "$tmpdir/bws.zip" -d "$tmpdir"
    install_linux_bin "$tmpdir/bws" bws
    rm -rf "$tmpdir"
  fi
  write_completion bitwarden bws completions bash

  add_to_profile bitwarden "source $COMPLETION_FOLDER/bitwarden
source $HOME/.secure_vars"

  chmod 600 "$HOME/.secure_vars"
  source "$HOME/.secure_vars"
  log_red "Set BWS_ACCESS_TOKEN in $HOME/.secure_vars"
  bws --version
}

function linux_desktop_install() {
  begin_install || return 0
  echo
  if systemctl is-enabled display-manager >/dev/null 2>&1; then
    log_red "Display manager enabled (GUI expected)"
  else
    log_red "No enabled display manager"
    return 0
  fi

  as_root apt-get install xfce4-settings thunar brave-browser terminator
  mkdir -p "$HOME/.config/terminator"
  xdg-mime default thunar.desktop inode/directory application/x-gnome-saved-search
  echo '[Default Applications]
text/html=brave-browser.desktop
x-scheme-handler/http=xfce4-web-browser.desktop
x-scheme-handler/https=xfce4-web-browser.desktop
x-scheme-handler/about=brave-browser.desktop
x-scheme-handler/unknown=brave-browser.desktop
inode/directory=thunar.desktop
application/x-gnome-saved-search=thunar.desktop
application/x-csh=userapp-nvim-0XR7G3.desktop
application/x-shellscript=userapp-nvim-0XR7G3.desktop
text/tcl=userapp-nvim-0XR7G3.desktop
text/x-c++hdr=userapp-nvim-0XR7G3.desktop
text/x-c++src=userapp-nvim-0XR7G3.desktop
text/x-chdr=userapp-nvim-0XR7G3.desktop
text/x-csharp=userapp-nvim-0XR7G3.desktop
text/x-csrc=userapp-nvim-0XR7G3.desktop
text/x-dsrc=userapp-nvim-0XR7G3.desktop
text/x-gradle=userapp-nvim-0XR7G3.desktop
text/x-groovy=userapp-nvim-0XR7G3.desktop
text/x-java=userapp-nvim-0XR7G3.desktop
text/x-makefile=userapp-nvim-0XR7G3.desktop
text/x-moc=userapp-nvim-0XR7G3.desktop
text/x-mof=userapp-nvim-0XR7G3.desktop
text/x-objc++src=userapp-nvim-0XR7G3.desktop
text/x-objcsrc=userapp-nvim-0XR7G3.desktop
text/x-ooc=userapp-nvim-0XR7G3.desktop
text/x-opencl-src=userapp-nvim-0XR7G3.desktop
text/x-pascal=userapp-nvim-0XR7G3.desktop
text/x-tex=userapp-nvim-0XR7G3.desktop
text/x-vala=userapp-nvim-0XR7G3.desktop
application/geo+json=brave-browser.desktop
application/jrd+json=brave-browser.desktop
application/json=brave-browser.desktop
application/json-patch+json=brave-browser.desktop
application/ld+json=brave-browser.desktop
application/schema+json=brave-browser.desktop
audio/ogg=brave-browser.desktop
application/x-ipynb+json=brave-browser.desktop
application/x-gerber-job=brave-browser.desktop
application/x-xpinstall=brave-browser.desktop
audio/flac=brave-browser.desktop
audio/webm=brave-browser.desktop
audio/x-flac+ogg=brave-browser.desktop
audio/x-opus+ogg=brave-browser.desktop
audio/x-speex+ogg=brave-browser.desktop
audio/x-vorbis+ogg=brave-browser.desktop
image/avif=brave-browser.desktop
model/gltf+json=brave-browser.desktop
video/ogg=brave-browser.desktop
video/webm=brave-browser.desktop
video/x-ogm+ogg=brave-browser.desktop
video/x-theora+ogg=brave-browser.desktop
application/appx=thunar.desktop
application/appxbundle=thunar.desktop
application/java-archive=thunar.desktop
application/ovf=thunar.desktop
application/vnd.apple.numbers=thunar.desktop
application/vnd.apple.pages=thunar.desktop
application/vnd.apple.keynote=thunar.desktop
application/vnd.android.package-archive=thunar.desktop
application/vnd.apple.pkpass=thunar.desktop
application/vnd.google-earth.kmz=thunar.desktop
application/vnd.ms-officetheme=thunar.desktop
application/vnd.ms-visio.stencil.main+xml=thunar.desktop
application/vnd.ms-visio.template.main+xml=thunar.desktop
application/x-7z-compressed=thunar.desktop
application/x-bzip2=thunar.desktop
application/x-bzip2-compressed-tar=thunar.desktop
application/x-compress=thunar.desktop
application/x-compressed-tar=thunar.desktop
application/x-gz-font-linux-psf=thunar.desktop
application/x-lzip=thunar.desktop
application/x-lzip-compressed-tar=thunar.desktop
application/x-tar=thunar.desktop
application/x-tarz=thunar.desktop
application/x-xar=thunar.desktop
application/x-xz=thunar.desktop
application/x-xz-compressed-tar=thunar.desktop
application/x-zip-compressed-fb2=thunar.desktop
application/x-zstd-compressed-tar=thunar.desktop
application/zip=thunar.desktop
application/epub+zip=thunar.desktop
application/gzip=thunar.desktop
x-scheme-handler/http=xfce4-web-browser.desktop;
x-scheme-handler/https=xfce4-web-browser.desktop;
application/x-csh=userapp-nvim-0XR7G3.desktop;
application/x-shellscript=userapp-nvim-0XR7G3.desktop;
text/tcl=userapp-nvim-0XR7G3.desktop;
text/x-c++hdr=userapp-nvim-0XR7G3.desktop;
text/x-c++src=userapp-nvim-0XR7G3.desktop;
text/x-chdr=userapp-nvim-0XR7G3.desktop;
text/x-csharp=userapp-nvim-0XR7G3.desktop;
text/x-csrc=userapp-nvim-0XR7G3.desktop;
text/x-dsrc=org.gnome.TextEditor.desktop;userapp-nvim-0XR7G3.desktop;
text/x-gradle=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-groovy=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-java=userapp-nvim-0XR7G3.desktop;
text/x-makefile=userapp-nvim-0XR7G3.desktop;
text/x-moc=userapp-nvim-0XR7G3.desktop;
text/x-mof=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-objc++src=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-objcsrc=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-ooc=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-opencl-src=vim.desktop;userapp-nvim-0XR7G3.desktop;
text/x-pascal=userapp-nvim-0XR7G3.desktop;
text/x-tex=userapp-nvim-0XR7G3.desktop;
text/x-vala=vim.desktop;userapp-nvim-0XR7G3.desktop;
application/geo+json=brave-browser.desktop;
application/jrd+json=brave-browser.desktop;
application/json=brave-browser.desktop;
application/json-patch+json=org.gnome.TextEditor.desktop;brave-browser.desktop;
application/ld+json=firefox_firefox.desktop;brave-browser.desktop;
application/schema+json=firefox_firefox.desktop;brave-browser.desktop;
audio/ogg=brave-browser.desktop;
application/x-ipynb+json=firefox_firefox.desktop;brave-browser.desktop;
application/x-gerber-job=firefox_firefox.desktop;brave-browser.desktop;
application/x-xpinstall=brave-browser.desktop;
audio/flac=brave-browser.desktop;
audio/webm=brave-browser.desktop;
audio/x-flac+ogg=firefox_firefox.desktop;brave-browser.desktop;
audio/x-opus+ogg=firefox_firefox.desktop;brave-browser.desktop;
audio/x-speex+ogg=firefox_firefox.desktop;brave-browser.desktop;
audio/x-vorbis+ogg=firefox_firefox.desktop;brave-browser.desktop;
image/avif=brave-browser.desktop;
model/gltf+json=firefox_firefox.desktop;brave-browser.desktop;
video/ogg=brave-browser.desktop;
video/webm=brave-browser.desktop;
video/x-ogm+ogg=firefox_firefox.desktop;brave-browser.desktop;
video/x-theora+ogg=firefox_firefox.desktop;brave-browser.desktop;
application/appx=thunar.desktop;
application/appxbundle=thunar.desktop;
application/java-archive=thunar.desktop;
application/ovf=thunar.desktop;
application/vnd.apple.numbers=thunar.desktop;
application/vnd.apple.pages=thunar.desktop;
application/vnd.apple.keynote=thunar.desktop;
application/vnd.android.package-archive=org.gnome.Nautilus.desktop;thunar.desktop;
application/vnd.apple.pkpass=thunar.desktop;
application/vnd.google-earth.kmz=thunar.desktop;
application/vnd.ms-officetheme=thunar.desktop;
application/vnd.ms-visio.stencil.main+xml=thunar.desktop;
application/vnd.ms-visio.template.main+xml=thunar.desktop;
application/x-7z-compressed=thunar.desktop;
application/x-bzip2=thunar.desktop;
application/x-bzip2-compressed-tar=thunar.desktop;
application/x-compress=thunar.desktop;
application/x-compressed-tar=thunar.desktop;
application/x-gz-font-linux-psf=thunar.desktop;
application/x-lzip=thunar.desktop;
application/x-lzip-compressed-tar=thunar.desktop;
application/x-tar=thunar.desktop;
application/x-tarz=thunar.desktop;
application/x-xar=thunar.desktop;
application/x-xz=thunar.desktop;
application/x-xz-compressed-tar=thunar.desktop;
application/x-zip-compressed-fb2=thunar.desktop;
application/x-zstd-compressed-tar=thunar.desktop;
application/zip=thunar.desktop;
application/epub+zip=org.gnome.Nautilus.desktop;thunar.desktop;
application/gzip=thunar.desktop;' >$HOME/.config/mimeapps.list

  echo '[global_config]
[keybindings]
  split_auto = <Primary>t
  close_term = <Primary>w
  copy = <Primary>c
  paste = <Primary>v
[profiles]
  [[default]]
    font = JetBrainsMono Nerd Font 12
    foreground_color = "#ffffff"
    scrollback_infinite = True
    palette = "#000000:#aa0000:#00aa00:#aa5500:#0000aa:#aa00aa:#00aaaa:#aaaaaa:#555555:#ff5555:#55ff55:#ffff55:#5555ff:#ff55ff:#55ffff:#ffffff"
    use_system_font = False
[layouts]
  [[default]]
    [[[window0]]]
      type = Window
      parent = ""
    [[[child1]]]
      type = Terminal
      parent = window0
      profile = default
[plugins]' >$HOME/.config/terminator/config

  if in_list neovim_install "${installers[@]}" && [[ ${NEOVIM_NO_TOUCHY:-} != true && -f $HOME/.config/nvim/init.lua ]]; then
    sed -i 's/vim\.g\.clipboard = "osc52" --for ssh/vim\.api\.nvim_set_option("clipboard", "unnamed") --for desktop linux/g' "$HOME/.config/nvim/init.lua"
  fi
}

install_apt_utilities() {
  as_root apt-get install -y duf gdu dos2unix rclone zoxide htop net-tools tree lsd tmux fastfetch parallel shellcheck

  FONT_FOLDER=$HOME/.local/share/fonts
  FONT_NAME="JetBrainsMonoNerdFont-Regular.ttf"
  if [[ "$TERMUX" == "true" ]]; then
    export INPUTRC_LOCATION=$PREFIX/etc/inputrc
    apt install -y which ncurses-utils dnsutils apache2 # apache2 => needed for htpasswd for argocd bcrypt
    FONT_FOLDER=$HOME/.termux
    FONT_NAME=font.ttf
  else
    as_root apt-get install -y iotop bind9-dnsutils net-tools sqlite3 apache2-utils # apache2-utils => needed for htpasswd for argocd bcrypt
  fi

  mkdir -p $FONT_FOLDER
  cat $FONT_FOLDER/$FONT_NAME >/dev/null ||
    (tmpdir="$(mktemp -d)" &&
      $_WGET https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.zip -O $tmpdir/JetBrainsMono.zip &&
      unzip $tmpdir/JetBrainsMono.zip -d $tmpdir/fonts &&
      mv -f $tmpdir/fonts/JetBrainsMonoNerdFont-Regular.ttf $FONT_FOLDER/$FONT_NAME &&
      rm -rf $tmpdir)
}

function miscelanious_install() {
  begin_install || return 0
  log_red "Installing miscelanious"
  export INPUTRC_LOCATION=/etc/inputrc
  if [[ $PLATFORM != microos ]]; then
    install_apt_utilities
  fi

  # In ~/.inputrc, not in the system file: that's a config file of the readline package, and once changed, a readline
  # update that changes it too stops at a dpkg prompt. With a ~/.inputrc readline skips the system file, so it's included.
  local inputrc=$HOME/.inputrc inputrc_line='set completion-ignore-case On'
  [[ -f "$inputrc" ]] || echo "\$include $INPUTRC_LOCATION" >"$inputrc"
  grep -qxF "$inputrc_line" "$inputrc" || echo "$inputrc_line" >>"$inputrc"

  write_completion zoxide zoxide init bash

  add_to_profile zoxide "source $COMPLETION_FOLDER/zoxide
alias cd=z"

  add_to_profile gdu 'alias du=gdu'

  add_to_profile icanhazip 'alias icanhazip="curl icanhazip.com"'

  add_to_profile duf 'alias df=duf'

  add_to_profile lsd 'alias ls=lsd
alias ll="lsd -l"'

  add_to_profile base64 'alias based="base64 -d"'

  add_to_profile grep "alias grepf='grep -HIirn --color=always'"

  add_to_profile git 'git config --global core.autocrlf false
git config --global core.eol lf
git config --global core.filemode false
# always use ssh
# git config --global url.ssh://git@github.com/.insteadOf https://github.com/
alias gitwip="git add . && git commit -m wip && git pull --rebase && git push"
alias gitgud='"'"'_gitgud() { args="$@" && git add . && git commit -m "$args" && git pull --rebase && git push ;}; _gitgud'"'
alias gg=gitgud
alias gwip=gitwip
alias gc='git clone'
alias gs='git status'
alias gp='git pull'"

  add_to_profile prompt 'WHITE=$(tput setaf 7)
CYAN=$(tput setaf 3)
MAGENTA=$(tput setaf 5)
BLUE=$(tput setaf 6)
GREEN=$(tput setaf 34)

GET_CTX="\$(kubectl config current-context 2> /dev/null)"
GET_NS="\$(kubectl config view --minify -o jsonpath='"'{..namespace}'"' 2> /dev/null)"

export PS1="\[$WHITE\][\[$CYAN\]\T\[$WHITE\]]\[$WHITE\][\[$MAGENTA\]\u@\h\[$WHITE\]]\[$WHITE\][\[$MAGENTA\]${GET_CTX}/${GET_NS}\[$WHITE\]]\[$BLUE\]\w\[$WHITE\]:\[$GREEN\] "'

  if [[ $PLATFORM != microos ]]; then
    sed -i 's/HISTSIZE.*//g' "$_bashrc"
    sed -i 's/HISTFILESIZE.*//g' "$_bashrc"
  fi

  add_to_profile hist '# Eternal bash history.
# Undocumented feature which sets the size to "unlimited".
# http://stackoverflow.com/questions/9457233/unlimited-bash-history
export HISTFILESIZE=
export HISTSIZE=
export HISTTIMEFORMAT="[%F %T] "
# Change the file location because certain bash sessions truncate .bash_history file upon close.
# http://superuser.com/questions/575479/bash-history-truncated-to-500-lines-on-each-login
export HISTFILE=$HOME/.eternal_history_bash
# Force prompt to write history after every command.
## http://superuser.com/questions/20900/bash-history-loss
alias hist="history -a && history -r"
#PROMPT_COMMAND="history -a; $PROMPT_COMMAND"'

  add_to_profile bashrc "alias bashrc=\"vim $_bashrc\"
alias src=\"source $_bashrc\""

  if [[ $PLATFORM == microos ]]; then
    add_to_profile rpm "USE_SUDO=$USE_SUDO"'
alias ai="$USE_SUDO transactional-update --continue pkg install"
alias aiy="$USE_SUDO transactional-update --continue --non-interactive pkg install"
alias alu="zypper list-updates"
alias aupd="$USE_SUDO zypper refresh"
alias aupg="$USE_SUDO transactional-update --continue dup"
alias ar="$USE_SUDO transactional-update --continue pkg remove"'
  else
    add_to_profile apt "USE_SUDO=$USE_SUDO"'
alias ai="$USE_SUDO apt install"
alias aiy="$USE_SUDO apt install -y"
alias alu="$USE_SUDO apt list --upgradable"
alias aupd="$USE_SUDO apt update"
alias aupg="$USE_SUDO apt upgrade"
alias ar="$USE_SUDO apt remove"'

    echo '#!/usr/bin/bash
cd /mnt/c/Users/$WIN_USER' >"$HOME/.win_home"
    add_to_profile home "alias home='source $HOME/.win_home'"
  fi

  echo 'bind -n M-Left previous-window
bind -n M-Right next-window
bind -n M-T new-window -c "#{pane_current_path}"
bind -n M-Tab next-window
bind -n M-Btab previous-window
bind -n C-Up copy-mode -e \; send-keys -X scroll-up
bind -T copy-mode C-Up send-keys -X scroll-up
bind -T copy-mode C-Down send-keys -X scroll-down
bind -T copy-mode-vi C-Up send-keys -X scroll-up
bind -T copy-mode-vi C-Down send-keys -X scroll-down' >"$HOME/.tmux.conf"
}

function termux_install() {
  log_red "Installing termux specifics"

  pushd $HOME/.termux

  echo "cd $PREFIX" >$HOME/.prefix
  add_to_profile termux 'alias prefix="source $HOME/.prefix"
export PROOT_DNS_CERTS="proot -b $PREFIX/etc/resolv.conf:/etc/resolv.conf -b $PREFIX/etc/tls/cert.pem:/etc/ssl/certs/ca-certificates.crt"'
  mkdir -p $BIN_PATH
  # The linux builds the proot wrappers (proot_wrapper) start. Under their own names: some programs use the name they
  # are started with, mcli even for its config dir (~/.<name>).
  mkdir -p $PROOT_BIN_PATH
  add_to_profile path 'export PATH=$PATH:'"$BIN_PATH"

  cat termux.properties | grep terminal-transcript-rows || echo "terminal-transcript-rows = 100000" >>termux.properties

  apt install -y mandoc perl termux-auth openssh resolv-conf ca-certificates proot x11-repo tur-repo termux-api android-tools
  cat $HOME/.termux_authinfo >/dev/null || passwd

  echo 'background:     #000000
foreground:     #00FF00
cursor:     #00FF00
color0:         #000000
color1:         #990000
color2:         #00A600
color3:         #999900
color4:         #0000B2
color5:         #B200B2
color6:         #00A6B2
color7:         #BFBFBF
color8:         #666666
color9:         #E50000
color10:         #00D900
color11:         #E5E500
color12:         #0000FF
color13:         #E500E5
color14:         #00E5E5
color15:         #E5E5E5' >colors.properties

  ls $HOME/downloads >/dev/null || (termux-setup-storage && ln -s $HOME/storage/downloads $HOME/downloads)

  mkdir -p boot
  echo "#!$PREFIX/bin/sh
termux-wake-lock
sshd" >boot/start.sh
  chmod +x boot/start.sh

  popd
}

function finish() {
  # custom_install from $HOME/.workbench. Called on its own, not as "custom_install || ...": that disables set -e
  # inside it, so its errors went unnoticed
  if declare -F custom_install >/dev/null; then
    custom_install
  elif ((${#_ssh_aliases[@]} == 0)); then
    echo "no customization active"
  fi
  # Replace the whole block so removing a server from ~/.workbench removes its alias too.
  if ((${#_ssh_aliases[@]})) || grep -qxF '#workbench_ssh_aliases' "$_bashrc"; then
    add_to_profile workbench_ssh_aliases "$(printf '%s\n' "${_ssh_aliases[@]}" | LC_ALL=C sort)"
  fi
  # written by kubectl_install: missing if kubectl got deselected and was never installed before
  if [[ -f $HOME/.kubectl_aliases ]]; then
    add_to_profile kubectl "source $HOME/.kubectl_aliases" # somehow completion only works when it's sourced last. kubectl section gets added in miscelanious_install
  fi
  if [[ "$TERMUX" == "true" ]]; then
    # applies the colors, font and termux.properties from termux_install and miscelanious_install, which otherwise only
    # a restart of Termux does
    termux-reload-settings || log_red "termux-reload-settings failed, restart Termux for the new colors, font and settings"
  fi
}

# Drops package/build caches and download leftovers. Meant for the Docker image (enabled there via
# WORKBENCH_CLEANUP=true): it has to run in the same RUN step as the installs, since files deleted in a
# later layer still ship with the image. On a workstation the caches just speed up the next run, so keep them.
function cleanup_caches() {
  if [[ "${WORKBENCH_CLEANUP:-}" != "true" ]]; then
    return 0
  fi
  log_red "Cleaning up caches"

  local caches=(/var/lib/apt/lists /var/cache/apt "$HOME/.cache" "$HOME/.npm" "$HOME/go/pkg/mod" /usr/local/n/versions /tmp)
  du -shc "${caches[@]}" 2>/dev/null || true

  if command -v go >/dev/null; then
    go clean -cache -modcache # module cache files are read-only, a plain rm -rf fails on them
  fi

  $USE_SUDO apt-get clean
  $USE_SUDO rm -rf /var/lib/apt/lists/* "$HOME/.cache" "$HOME/.npm" /usr/local/n/versions /tmp/* /tmp/.[!.]*
}

# Component selection, set in $HOME/.workbench: INSTALL_ONLY=(...) installs just the listed components,
# INSTALL_NOT=(...) all but those. Both empty/unset: everything gets installed.
# A component is named after its install function without "_install" (kubectl_neat_install -> kubectl_neat),
# Each selectable installer must start with "begin_install [dependencies...] || return 0".

# usage: in_list go "${INSTALL_ONLY[@]}"
in_list() {
  local needle=$1 item
  shift
  for item in "$@"; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

# First pass: validate the whole selection and stop each installer before it
# changes anything. Second pass: let it run. A platform:component requirement
# applies only on that platform. Both passes use the same installer queue.
begin_install() {
  if [[ ${checking_dependencies:-} != true ]]; then
    return 0
  fi

  local component=${FUNCNAME[1]%_install} requirement dependency
  for requirement in "$@"; do
    if [[ $requirement == *:* && ${requirement%%:*} != "$PLATFORM" ]]; then
      continue
    fi
    dependency=${requirement#*:}
    if ! in_list "${dependency}_install" "${installers[@]}"; then
      log_red "$component requires $dependency on $PLATFORM" >&2
      missing_dependencies=true
    fi
  done
  return 1
}

check_dependencies() {
  local installer checking_dependencies=true missing_dependencies=false
  for installer in "${installers[@]}"; do
    "$installer"
  done
  if [[ $missing_dependencies == true ]]; then
    log_red "Fix $HOME/.workbench: include the required components in INSTALL_ONLY or remove them from INSTALL_NOT." >&2
    exit 1
  fi
}

# Runs after $HOME/.workbench got sourced and before anything gets installed. Unknown names abort instead of being
# ignored: a typo in INSTALL_NOT would otherwise install exactly what was meant to be skipped.
check_component_selection() {
  if ((${#INSTALL_ONLY[@]} && ${#INSTALL_NOT[@]})); then
    log_red "INSTALL_ONLY and INSTALL_NOT are both set in $HOME/.workbench, use only one of them" >&2
    exit 1
  fi

  local component
  for component in "${INSTALL_ONLY[@]}" "${INSTALL_NOT[@]}"; do
    if [[ $PLATFORM == microos && ( $component == linux_desktop || $component == termux ) ]]; then
      log_red "Component '$component' is unavailable on MicroOS" >&2
      exit 1
    fi
    if ! declare -F "${component}_install" >/dev/null; then
      log_red "unknown component '$component' in INSTALL_ONLY/INSTALL_NOT: setup.sh has no function ${component}_install" >&2
      exit 1
    fi
  done
}

# Queue selected installers in order. Additional arguments are RPM requirements,
# collected up front so MicroOS can stage them all in a single transaction.
install_component() {
  local component=${1%_install}
  if [[ $PLATFORM == microos && $component == linux_desktop ]]; then
    return 0
  fi
  if ((${#INSTALL_ONLY[@]})) && ! in_list "$component" "${INSTALL_ONLY[@]}"; then
    if [[ $PLATFORM != microos ]]; then
      echo "Skipping $component, not in INSTALL_ONLY"
    fi
  elif in_list "$component" "${INSTALL_NOT[@]}"; then
    if [[ $PLATFORM != microos ]]; then
      echo "Skipping $component, in INSTALL_NOT"
    fi
  else
    installers+=("$1")
    shift
    packages+=("$@")
  fi
}

# Keep the ~/.workbench template and the installation order in sync.
for_each_component() {
  local visit=$1
  "$visit" miscelanious_install duf gdu dos2unix rclone zoxide htop net-tools net-tools-deprecated \
    tree lsd tmux fastfetch gnu_parallel ShellCheck iotop bind-utils sqlite3 apache2-utils ncurses-utils
  "$visit" go_install go
  "$visit" node_install libatomic1 nodejs npm
  "$visit" neovim_install neovim ruby 'rubygem(neovim)' fd lua54 lua54-devel lua54-luarocks lua54-luasocket \
    gcc gcc-c++ make tree-sitter ripgrep
  "$visit" linux_desktop_install
  "$visit" bitwarden_install
  "$visit" terraform_install
  "$visit" yq_install yq
  "$visit" kustomize_install kustomize
  "$visit" helm_install helm
  "$visit" kubectl_install kubernetes-client
  # The oc RPM conflicts with kubernetes-client and kubecolor's required provider.
  "$visit" oc_install
  "$visit" krew_install
  "$visit" kubectx_install kubectx kubens
  "$visit" netshoot_install
  "$visit" k9s_install k9s
  "$visit" kubecolor_install kubecolor
  "$visit" docker_install docker docker-buildx
  "$visit" kubectl_neat_install kubectl-neat
  "$visit" istioctl_install istioctl
  "$visit" kyverno_install kyverno
  "$visit" silo_install
  "$visit" ccat_install
  "$visit" talosctl_install talosctl
  "$visit" python_install python3 python3-pip python3-setuptools python3-pipx
  "$visit" speedtest_install
  "$visit" operator_sdk_install operator-sdk
  "$visit" argocd_install argocd-cli
  "$visit" virtctl_install kubevirt-virtctl
  "$visit" antigravity_install
  "$visit" codex_install openai-codex
  "$visit" opencode_install opencode
  "$visit" claude_install
  "$visit" vault_install
}

print_component() {
  printf '  # %s\n' "${1%_install}"
}

workbench_template() {
  cat <<'EOF'
#INSTALL_NOT+=(
INSTALL_ONLY+=(
EOF
  for_each_component print_component
  cat <<'EOF'
)

# export NEOVIM_SOURCE_GIT="https://github.com/your/neovim"
# export NEOVIM_NO_TOUCHY=true  # Keep existing ~/.config/nvim

# WORKBENCH_RPMS=(strace)  # MicroOS only

custom_install() {
  :
  # ssh_alias server1 root@server.1.example.com
  # kubectl_alias "kubectl get deployments" kgd

  # if [[ $PLATFORM == debian ]]; then
  #   as_root apt-get install -y sway foot
  # fi
}
EOF
}

confirm() {
  local answer
  while true; do
    read -r -p "$1 [Y/n] (default: y) " answer || exit 1
    case ${answer,,} in
      ''|y|yes) return 0 ;;
      n|no) return 1 ;;
    esac
  done
}

edit_workbench() {
  local candidate preferred=${VISUAL:-${EDITOR:-}}
  local -a editor
  if [[ -x $preferred && -f $preferred ]]; then
    editor=("$preferred")
  elif [[ -n $preferred ]]; then
    # Allow editor arguments such as "code --wait".
    read -ra editor <<<"$preferred"
  else
    for candidate in editor nano nvim vim vi; do
      if command -v "$candidate" >/dev/null; then
        editor=("$candidate")
        break
      fi
    done
  fi
  if ((${#editor[@]})); then
    "${editor[@]}" "$HOME/.workbench" >&2
  else
    read -r -p "No editor found. Edit $HOME/.workbench in another terminal, then press Enter to continue. "
  fi
}

init_config() (
  umask 077
  set -o noclobber
  if [[ ! -e $HOME/.secure_vars && ! -L $HOME/.secure_vars ]]; then
    : >"$HOME/.secure_vars"
  fi
  if [[ -e $HOME/.workbench || -L $HOME/.workbench ]]; then
    return 0
  fi

  # Unattended runs (including Docker builds) use the default selection.
  if [[ -t 0 ]] && ! confirm "Create $HOME/.workbench to choose components? Skipping uses all defaults."; then
    return 0
  fi
  workbench_template >"$HOME/.workbench"
  if [[ -t 0 ]] && confirm "Edit $HOME/.workbench before continuing?"; then
    edit_workbench
  fi
)

install_tools() {
  local installer checking_dependencies=false
  local -a installers=()
  local -a packages=(curl wget git-core openssh-clients bash-completion jq unzip tar gzip ca-certificates-mozilla gawk findutils)
  check_component_selection
  for_each_component install_component
  check_dependencies

  if [[ $PLATFORM == microos ]]; then
    packages+=("${WORKBENCH_RPMS[@]}")
    if [[ ${1:-} == --print-packages ]]; then
      printf '%s\n' "${packages[@]}"
      return
    fi
    stage_packages "${packages[@]}"
  fi
  prepare
  for installer in "${installers[@]}"; do
    "$installer"
  done
  finish
  if [[ $PLATFORM != microos ]]; then
    cleanup_caches
  fi
  log_red "setup.sh finished successfully! Run 'source $HOME/.bashrc' or open a new bash shell to start using it."
}

if (( $# > 1 )) || [[ $# == 1 && $1 != --print-packages ]]; then
  echo "Usage: $0 [--print-packages]" >&2
  exit 1
fi

detect_platform "$@"
init_config

# Sourced here at top level: inside a function, a "declare" in it would create variables local to that function
# (declare -a INSTALL_ONLY=(...) silently installed everything). And not as "source ... || echo ...": that disables
# set -e for the whole file, so failing commands in it went unnoticed.
if [[ -f $HOME/.workbench ]]; then
  source "$HOME/.workbench"
fi

install_tools "$@"
