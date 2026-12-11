#!/bin/sh
#
# Makes pnpm install only package versions that are at least three days old,
# so a freshly published malicious version never installs. A value that is
# already set stays as it is, and a project's own setting wins over this one.
# bun/bunfig.toml.symlink sets the same age for Bun.

set -eu

AGE_MINUTES=$((3 * 24 * 60))
PNPM_DIR="$HOME/Library/Preferences/pnpm"

# Any mention of the key, in any spelling, counts as set. A second copy of the
# key would make pnpm 11 refuse to read config.yaml, so the check errs toward
# leaving a file alone.
add_line() { # file line
  if [ -f "$1" ] && grep -Eiq 'minimum[-_]?release[-_]?age' "$1"; then
    echo "✓ $1 already sets a minimum release age"
    return
  fi
  mkdir -p "$(dirname "$1")"
  if [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ]; then
    printf '\n' >>"$1"
  fi
  printf '%s\n' "$2" >>"$1"
  echo "✓ Added $2 to $1"
}

# pnpm 11 reads config.yaml and pnpm 10 reads rc. pnpm 9 has no such setting.
add_line "$PNPM_DIR/config.yaml" "minimumReleaseAge: $AGE_MINUTES"
add_line "$PNPM_DIR/rc" "minimum-release-age=$AGE_MINUTES"
