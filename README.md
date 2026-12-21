# Workbench

Various tools and config optimizations useful for everyday use and cloud development specifically. Supports Debian-based distributions (including WSL), Termux and openSUSE MicroOS.

## Installation

Run `./setup.sh` as the user whose shell you want to configure. The script detects the platform automatically.

## Update

running `./setup.sh` again will check currently installed versions and updates if necessary.

## Customization

Creating `$HOME/.workbench` allows you to add Device specific setup steps and to choose which components get installed. This file gets sourced in the main script, so you can use all functionality from the main script. Like in the main script, a failing command in it or in `custom_install` stops the run.

Example:

```
#!/bin/bash

# Use this if you have your own neovim setup, if not https://github.com/lallinger/neovim will be used,
# which is derived from LazyVim with a ton of custom keybindings
# I highly recommend tracking your neovim customizations in your own git repo, as the setup.sh script will reset $HOME/.config/nvim everytime it is run!
export NEOVIM_SOURCE_GIT="https://github.com/your/neovim"

# Add this if your neovim config should never be changed by the script: it then only gets cloned once, when $HOME/.config/nvim doesn't exist yet. If you aren't using Termux you are not missing out, as there just get some fixes applied for the Android environment
#export NEOVIM_NO_TOUCHY=true

# Choose the components to install, all of them by default. Uncomment entries in at most one of the two lists below,
# setup.sh aborts if both have entries. Component names are the setup.sh install functions without "_install".
#   On Debian, kubectx, kubectl_neat, netshoot and virtctl need krew; kubecolor needs go.
#   On Termux, kustomize, ccat, operator_sdk and neovim need go (built from source there).
#   kubectx, kubecolor and virtctl need kubectl.

#INSTALL_NOT=(
INSTALL_ONLY=(
  # miscelanious
  # go
  # neovim
  # linux_desktop  # unavailable on MicroOS
  # bitwarden
  # terraform  # includes tflint
  # yq
  # kustomize
  # helm
  # kubectl
  # oc
  # krew
  # kubectx
  # netshoot
  # k9s
  # kubecolor
  # docker
  # kubectl_neat
  # istioctl
  # kyverno
  # silo
  # ccat
  # talosctl
  # python
  # speedtest
  # operator_sdk
  # argocd
  # virtctl
  # antigravity
  # codex
  # opencode
  # claude
  # vault
)

function custom_install() {
  # This example uses Debian packages.
  if [[ $PLATFORM != debian ]]; then
    return 0
  fi
  as_root apt-get install -y sway foot
  mkdir -p $HOME/.config/sway
  echo 'default_border pixel 0
for_window [app_id="foot"] floating disable
exec bash -c "foot tmux || pkill sway && pkill sway"
output * scale 1

input * {
    xkb_layout "de"
}' >$HOME/.config/sway/config

  add_to_profile ssh 'alias server="ssh me@example.com"'

  # kubectl alias with tab completion of the full command: "kgd <TAB>" completes like "kubectl get deployments <TAB>".
  # Also replaces built-in aliases like kgp ("kubectl get pods"), when given the same name
  kubectl_alias "kubectl get deployments" kgd
}
```

## openSUSE MicroOS

Run `./setup.sh` as your normal user. If any required RPMs are missing, the script stages them in one `transactional-update --continue` transaction and exits. Reboot into the new snapshot and run `./setup.sh` again to configure your shell and install the remaining tools.

MicroOS manages system updates. The script uses distribution packages where available and installs upstream tools in your home directory without adding vendor repositories. It leaves Docker service management to you.

Example `~/.workbench`:

```bash
INSTALL_ONLY=(kubectl helm k9s)
WORKBENCH_RPMS=(strace)  # additional packages to stage before custom_install
```

Run `./setup.sh --print-packages` on any supported platform to list the selected MicroOS RPMs, including base requirements and `WORKBENCH_RPMS`. This reads `~/.workbench` and exits before staging packages, configuring your shell or calling `custom_install`.

## Termux

```
pkg install -y git
git clone https://github.com/lallinger/workbench
pushd workbench
./setup.sh
```

There is no claude build for Android: on Termux setup.sh installs it with [claude-code-android](https://github.com/ferrumclaudepilgrim/claude-code-android), which runs the official linux-arm64 build through glibc-runner. Its launcher checks for a new claude release once a day; every run of setup.sh also refreshes the launcher itself. opencode has no Android build either: it comes from the signed apt repository of [opencode-bionic](https://github.com/bd-loser/opencode-bionic), which builds every upstream release natively for Termux, and gets updated with the other packages. oc and krew have no Android build and get skipped.

Linux builds that use the network (terraform, tflint, vault, bws, argocd, talosctl, istioctl, virtctl, kyverno, mcli, netshoot, buildctl) run through proot: without it they can't resolve any host name on Android. Through proot they use the DNS servers in `$PREFIX/etc/resolv.conf`, Google's by default, so host names only your local DNS server knows don't resolve for them unless you put it in there.

setup.sh also relies on two companion apps of Termux, install them from the same source as Termux itself: [Termux:API](https://github.com/termux/termux-api) for the clipboard in neovim (without the app termux-clipboard-get/-set hang) and [Termux:Boot](https://github.com/termux/termux-boot), which runs the boot script `~/.termux/boot/start.sh` that setup.sh writes (wake lock and sshd) when the device starts.

## Docker

If you prefer working in a docker environment you can use the pre-built image containing everything:
```docker run -it lallinger/swisscloudknife```
ATTENTION: there is currently no plan to version the image, latest is greatest.

As the image is currently about 5.6GB in size you may want to build it yourself and choose which tools should be integrated:
```docker build -t YOUR_REGISTRY/NAME:TAG .```

It is also useful for debugging in a kubernetes cluster as a SwissCloudKnife.
