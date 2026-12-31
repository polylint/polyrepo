#!/usr/bin/env bash
# Prepares a fresh Claude Code cloud machine (Ubuntu 24.04, root) to build, test and commit in the polylint
# repositories. The "polylint" environment runs it from the directory that holds the checkouts; see "Cloud
# environment" in README.md. Adapted from the xberg-io polyrepo's script of the same name. ~keep
#
# Keep it under five minutes: a slower setup script is not cached, so it would run in every session. ~keep
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

mise_version=2026.12.23
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
checkouts=$PWD

# ShellCheck for polylint's tests, libclang for its rbcop engine.
install_apt_packages() {
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends shellcheck libclang-dev >/dev/null
}

install_npm_packages() {
  npm install -g --silent "@jdxcode/mise@$mise_version" ai-rulez@latest
}

# The repositories pin no Rust: like their CI, build with the newest stable.
update_rust() {
  rustup toolchain install stable --profile minimal --component clippy,rustfmt --no-self-update
}

# A cloud session puts its checkouts next to this one, while the tasks expect them inside. Link them in, so
# `setup:clone` clones only the rest. The .gitignore patterns match directories, not links. ~keep
link_checkouts() {
  local dir exclude
  exclude=$(git -C "$root" rev-parse --path-format=absolute --git-path info/exclude)
  mkdir -p "$(dirname "$exclude")"
  touch "$exclude"
  while read -r dir _; do
    if [ -d "$checkouts/$dir/.git" ] && [ ! -e "$root/$dir" ]; then
      ln -s "$checkouts/$dir" "$root/$dir"
      grep -qxF "/$dir" "$exclude" || echo "/$dir" >>"$exclude"
    fi
  done < <(sed 's/#.*//' "$root/repos.txt")
}

# Debug information and incremental state fill the disk before the tests of polylint are built. The parser sources
# are explained below. ~keep
configure_cargo() {
  mkdir -p ~/.cargo
  if ! grep -qs TSLP_SOURCE_BUNDLE_URL ~/.cargo/config.toml; then
    cat >>~/.cargo/config.toml <<'EOF'
[build]
incremental = false

[profile.dev]
debug = false

[env]
TSLP_SOURCE_BUNDLE_URL = "file://parser-sources.tar.zst"
EOF
  fi
}

# The build script of the tree-sitter-language-pack crate trusts only its built-in certificates, so it cannot
# download its parser sources through the session's proxy. Its URL variable accepts a local file, and a relative
# path resolves in the crate's own directory. That serves each version its own bundle, and polylint builds two.
# The command is installed for later sessions too: rerun it after a dependency update changes the version. ~keep
provide_parser_sources() {
  cat >/usr/local/bin/fetch-parser-sources <<'EOF'
#!/usr/bin/env bash
# Installed by cloud-setup.sh of polylint/polyrepo. Run it in a repository, after changing its Cargo.lock.
set -euo pipefail
cargo fetch --locked
for crate in "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/tree-sitter-language-pack-[0-9]*/; do
  [ -d "$crate" ] || continue
  [ ! -f "$crate/parser-sources.tar.zst" ] || continue
  version=$(basename "$crate")
  version=${version#tree-sitter-language-pack-}
  url="https://github.com/xberg-io/tree-sitter-language-pack/releases/download/v$version/parser-sources-$version.tar.zst"
  curl -fsSL --retry 3 "$url.sha256" -o "$crate/parser-sources.tar.zst.sha256"
  curl -fsSL --retry 3 "$url" -o "$crate/parser-sources.tar.zst.part"
  echo "$(cut -d' ' -f1 "$crate/parser-sources.tar.zst.sha256")  $crate/parser-sources.tar.zst.part" | sha256sum -c --quiet
  mv "$crate/parser-sources.tar.zst.part" "$crate/parser-sources.tar.zst"
done
EOF
  chmod +x /usr/local/bin/fetch-parser-sources
  local repo
  for repo in polylint uncomment; do
    if [ -f "$root/$repo/Cargo.lock" ]; then
      (cd "$root/$repo" && fetch-parser-sources)
    fi
  done
}

# Released polys trust only their built-in certificates too, so `poly lint`, `poly fmt` and the git hooks cannot
# download their components. This command downloads what `poly components sync` failed to, and has poly import it,
# which verifies it. Remove it once every repository pins a poly with polylint/polylint#390. ~keep
write_fetch_poly_components() {
  cat >/usr/local/bin/fetch-poly-components <<'EOF'
#!/usr/bin/env bash
# Installed by cloud-setup.sh of polylint/polyrepo. Run it in a repository, after changing its poly version.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if mise exec -- poly components sync >"$work/sync.log" 2>&1; then
  exit 0
fi
grep -o 'https://github.com/[^` ]*/poly-component-[^` ]*\.tar\.gz' "$work/sync.log" | sort -u >"$work/urls" || {
  cat "$work/sync.log" >&2
  exit 1
}
while read -r url; do
  curl -fsSL --retry 3 "$url" -o "$work/${url##*/}"
  mise exec -- poly components import "$work/${url##*/}"
done <"$work/urls"
mise exec -- poly components sync
EOF
  chmod +x /usr/local/bin/fetch-poly-components
}

# The git hooks run the poly that a repository pins, or else the one on PATH: the root tasks' pin.
provide_poly() {
  local version poly dir
  version=$(sed -n 's|.*"github:polylint/polylint" = "\([^"]*\)".*|\1|p' "$root/mise-tasks/lint.sh")
  poly=$(mise -C "$root" exec "github:polylint/polylint@$version" -- sh -c 'command -v poly')
  ln -sf "$poly" /usr/local/bin/poly
  for dir in "$root" "$root"/*/; do
    [ ! -f "$dir/poly.toml" ] || (cd "$dir" && fetch-poly-components)
  done
}

# The setup of polylint without its last step, which builds poly from source to install the git hooks. That takes
# too long here, and `setup:hooks` has installed them with the released poly. ~keep
setup_polylint() {
  local manifest
  cd "$root/polylint"
  mise install
  for manifest in Cargo.toml components*/Cargo.toml; do
    cargo fetch --locked --manifest-path "$manifest"
  done
}

trust_configs() {
  local config
  for config in "$root/mise.toml" "$root"/*/mise.toml; do
    [ ! -f "$config" ] || mise trust -q "$config"
  done
}

clone_missing() {
  cd "$root"
  mise run setup:clone
}

run_mise_setup() {
  cd "$root"
  SETUP_SUBREPOS_SKIP=polylint mise run setup
}

# Run functions at the same time, each with its output in a log, and count the failed ones in `failures`. Do not
# call it from `if` or with `||`: bash then ignores `set -e` inside the functions, which hides their failures. ~keep
failures=0
together() {
  local step pids=()
  for step in "$@"; do
    "$step" >"/tmp/cloud-setup-$step.log" 2>&1 &
    pids+=("$!")
  done
  for step in "$@"; do
    wait "${pids[0]}" || {
      echo "Failed: $step; see /tmp/cloud-setup-$step.log" >&2
      failures=$((failures + 1))
    }
    pids=("${pids[@]:1}")
  done
}

link_checkouts
configure_cargo
write_fetch_poly_components
together install_apt_packages install_npm_packages update_rust
[ "$failures" -eq 0 ] || exit 1
trust_configs

# From here on a failure does not stop the session: it is logged, and the build that needs the tool reports it.
# Clone first, because the steps after it need every checkout.
together clone_missing
trust_configs
together provide_parser_sources run_mise_setup setup_polylint
together provide_poly
