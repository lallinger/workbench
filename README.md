# Workbench

Various tools and config optimizations useful for everyday use and cloud development specifically. Supports Debian-based distributions (including WSL), Termux and openSUSE MicroOS.

## Installation

Run `./setup.sh` as the user whose shell you want to configure. The script detects the platform automatically.

## Update

running `./setup.sh` again will check currently installed versions and updates if necessary.

## Customization

If `~/.workbench` is missing, `setup.sh` asks whether to create it and open it in your editor (`VISUAL`, then `EDITOR`, then an available terminal editor). Save and close the editor to use your selection on the same run. Declining creation uses the defaults. Without an interactive terminal, setup creates the default file without prompting.

Setup also creates an empty `~/.secure_vars` if missing. Both new files have owner-only permissions (mode `600`). Existing files keep their contents. You can also run `./setup.sh --print-packages` to set up the files without installing anything.

Edit `~/.workbench` to choose components and add device-specific steps. Leave all names commented to install everything available, uncomment names to install only those components, or change `INSTALL_ONLY` to `INSTALL_NOT` to skip them. The script sources this file, so you can use its functions. A failing command in the file or in `custom_install` stops the run.

Select required components even if their commands are already on `PATH`. For example, `kubectl_neat` needs `INSTALL_ONLY=(kubectl krew kubectl_neat)` on Debian and `INSTALL_ONLY=(kubectl kubectl_neat)` on MicroOS and Termux. If you exclude a dependency with `INSTALL_NOT`, exclude the components that require it too.

Setup reports missing dependencies and exits before preparing packages or changing your shell profile. `--print-packages` checks MicroOS dependencies on any host. Put commands that need installed packages in `custom_install` because `~/.workbench` is sourced before package preparation.

`INSTALL_ONLY=(node)` installs Node.js and npm independently of Neovim. Neovim installs the Tree-sitter CLI directly. If your plugins or language servers use npm, include `node` in your selection too. Existing `~/.workbench` files can use the new name immediately.

The Bitwarden component sources `~/.secure_vars` during setup and from `~/.bashrc`. Put private exports such as `BWS_ACCESS_TOKEN` there. Terraform only looks up the Bitwarden password when `bws` and the token are available.

Use `ssh_alias NAME [USER@]HOST` inside `custom_install` to create SSH shortcuts. Rerun setup and open a new shell to apply additions, changes, or removals. If a name appears twice, the last definition wins.

For Git and kubectl shortcuts, put the alias first and omit the executable: `git_alias gd diff` or `kubectl_alias kgp "get pod"`. Quote multi-word commands, including flags (`git_alias gds "diff --staged"`). Use `""` for the executable alone. These shortcuts support Bash tab completion and can override built-ins. Update existing `kubectl_alias` calls in `~/.workbench` to the new order before rerunning setup.

By default, the Neovim installer replaces `~/.config/nvim` with a clone of `https://github.com/lallinger/neovim.git`. Set `NEOVIM_SOURCE_GIT` to use your own repository or `NEOVIM_NO_TOUCHY=true` to preserve an existing configuration. Keep these settings at the top level of `~/.workbench` because Neovim installs before `custom_install` runs.

To share instructions across AI tools, uncomment the `AGENTS_MD` block below `custom_install`, add your Markdown, and rerun setup. Keep the quotes around `'MARKDOWN'` so Bash leaves backticks and `$` expressions intact. An empty or omitted `AGENTS_MD` leaves existing files untouched.

Setup replaces the global instructions for each selected tool and saves a numbered backup (e.g. `AGENTS.md.~1~`) when the content changes. The default paths are:

- Antigravity: `~/.gemini/GEMINI.md`
- Codex: `~/.codex/AGENTS.md` (respects `CODEX_HOME`)
- OpenCode: `~/.config/opencode/AGENTS.md` (respects `XDG_CONFIG_HOME`)
- Claude Code: `~/.claude/CLAUDE.md` (respects `CLAUDE_CONFIG_DIR`)

Component dependencies:

- `kubectx`, `kubectl_neat`, `netshoot`, `virtctl`, `kubecolor` and `krew` need `kubectl`. Termux skips `krew`.
- On Debian, `kubectx`, `kubectl_neat`, `netshoot` and `virtctl` also need `krew`; `kubecolor` needs `go`.
- On Termux, `kustomize`, `ccat`, `operator_sdk` and `neovim` need `go`.

Example `~/.workbench`:

```bash
#INSTALL_NOT+=(
INSTALL_ONLY+=(
  # miscelanious
  # go
  # node  # Node.js and npm
  # neovim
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

# export NEOVIM_SOURCE_GIT="https://github.com/your/neovim"
# export NEOVIM_NO_TOUCHY=true  # Keep existing ~/.config/nvim

# WORKBENCH_RPMS=(strace)  # MicroOS only

custom_install() {
  ssh_alias server1 root@server.1.example.com
  git_alias gd diff
  kubectl_alias kgd "get deployments"

  if [[ $PLATFORM == debian ]]; then
    as_root apt-get install -y strace
  fi
}

AGENTS_MD=$(cat <<'MARKDOWN'
# Working agreements
- Run the relevant tests before finishing a change.
- Ask before adding a dependency.
MARKDOWN
)
```

## openSUSE MicroOS

Run `./setup.sh` as your normal user. If any required RPMs are missing, the script stages them in one `transactional-update --continue` transaction and exits. Reboot into the new snapshot and run `./setup.sh` again to configure your shell and install the remaining tools.

MicroOS manages system updates. The script uses distribution packages where available and installs upstream tools in your home directory without adding vendor repositories. It leaves Docker service management to you.

For additional RPMs, set `WORKBENCH_RPMS` at the top level of `~/.workbench`, for example `WORKBENCH_RPMS=(strace)`. MicroOS stages these packages before `custom_install` runs.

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
