#!/usr/bin/env bash
#MISE description="Install poly git hooks in the polyrepo root and every sub-repository that declares them"
#MISE tools={python = "3.15.2", "github:polylint/polylint" = "0.35.0"}
#MISE depends=["governance:hooks:install"]
set -euo pipefail
source "$MISE_CONFIG_ROOT/mise-tasks/.lib/polyrepo.sh"

root_poly=$(command -v poly)
status=0
while read -r dir _ <&3; do
  repo="$POLYREPO_ROOT/$dir"
  if [ ! -f "$repo/poly.toml" ] || ! grep -q '^\[hooks' "$repo/poly.toml"; then
    continue
  fi
  if grep -q '^\[\[hooks\.sources\]\]' "$repo/poly.toml" &&
    ! python3 "$MISE_CONFIG_ROOT/mise-tasks/.lib/hook_preferences.py" "$repo"; then
    printf '%-28s hooks install FAILED (hook preferences)\n' "$dir" >&2
    status=1
  # Each repository's hooks are installed by the poly it pins, not the root's: lockfile names and
  # hook-source handling differ between poly versions. `mise -C` drops this task's own tools from
  # PATH, so a repository that pins no poly gets the root's by its full path. ~keep
  elif poly=$(mise -C "$repo" x -- sh -c 'command -v poly' || echo "$root_poly") &&
    mise -C "$repo" x -- "$poly" hooks install >/dev/null; then
    printf '%-28s hooks installed\n' "$dir"
  else
    printf '%-28s hooks install FAILED\n' "$dir" >&2
    status=1
  fi
done 3<<<"$REGISTRY"
exit "$status"
