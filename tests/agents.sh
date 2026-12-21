#!/bin/bash
set -eu

setup=$(cd "$(dirname "$0")/.." && pwd)/setup.sh
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT

run_setup() {
  env -i HOME="$home" PATH="$PATH" "$BASH" "$setup" "$@" </dev/null >/dev/null
}

# Use the generated heredoc and exercise all four installers offline.
run_setup --print-packages
grep -q '^# AGENTS_MD=' "$home/.workbench"
cat >>"$home/.workbench" <<'EOF'
PLATFORM=microos
TERMUX=false
INSTALL_ONLY=(antigravity codex opencode claude)
stage_packages() { :; }
prepare() { mkdir -p "$COMPLETION_FOLDER"; }
agy() { :; }
jq() { cat "$2"; }
codex() { :; }
opencode() { :; }
curl() { echo 1.2.3; }
claude() { echo 1.2.3; }
EOF

files=("$home/.gemini/GEMINI.md" "$home/.codex/AGENTS.md"
       "$home/.config/opencode/AGENTS.md" "$home/.claude/CLAUDE.md")
mkdir "$home/.codex"
echo original >"${files[1]}"
run_setup
[[ $(<"${files[1]}") == original && ! -e ${files[3]} ]]

cat >"$home/instructions" <<'EOF'
# Working agreements

- Check `git status` and $HOME.
- Keep $(echo literal) and \n intact.
EOF
sed -i '/^# AGENTS_MD=/,/^# )$/s/^# //' "$home/.workbench"
sed -i "/^AGENTS_MD=/r $home/instructions" "$home/.workbench"
run_setup --print-packages
[[ $(<"${files[1]}") == original && ! -e ${files[3]} ]]

run_setup
run_setup
for file in "${files[@]}"; do
  cmp "$home/instructions" "$file"
  [[ ! -e $file.~2~ ]]
done
[[ $(<"${files[1]}.~1~") == original ]]

cat >>"$home/.workbench" <<'EOF'
INSTALL_ONLY=(claude)
AGENTS_MD="Updated instructions"
EOF
run_setup
[[ $(<"${files[3]}") == "Updated instructions" ]]
cmp "$home/instructions" "${files[1]}"

cat >>"$home/.workbench" <<'EOF'
INSTALL_ONLY=(codex opencode claude)
CODEX_HOME="$HOME/custom codex"
XDG_CONFIG_HOME="$HOME/config"
CLAUDE_CONFIG_DIR="$HOME/custom claude"
EOF
run_setup
for file in "custom codex/AGENTS.md" config/opencode/AGENTS.md "custom claude/CLAUDE.md"; do
  [[ $(<"$home/$file") == "Updated instructions" ]]
done
echo "Agent instruction checks passed"
