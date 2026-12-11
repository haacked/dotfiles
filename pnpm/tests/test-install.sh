#!/usr/bin/env bash
# Behavioral tests for pnpm/install.sh and the Bun setting in bun/bunfig.toml.symlink.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd -P)"
INSTALLER="${REPO_ROOT}/pnpm/install.sh"

# shellcheck source=bin/lib/test-helpers.sh
source "${REPO_ROOT}/bin/lib/test-helpers.sh"

TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

fresh_home() { # name
	local home="${TEST_ROOT}/$1"
	mkdir -p "$home"
	printf '%s\n' "$home"
}

run_install() { # home
	HOME="$1" sh "$INSTALLER" >"$1/install.log" 2>&1
}

mac_pnpm() { # home
	printf '%s\n' "$1/Library/Preferences/pnpm"
}

# A home with no config gets both files.
home=$(fresh_home empty)
pnpm=$(mac_pnpm "$home")
assert "installer succeeds on an empty home" run_install "$home"
check_eq "pnpm 11 config.yaml gets three days in minutes" "$(cat "$pnpm/config.yaml")" "minimumReleaseAge: 4320"
check_eq "pnpm 10 rc gets three days in minutes" "$(cat "$pnpm/rc")" "minimum-release-age=4320"

# A second run changes nothing.
before=$(cat "$pnpm/config.yaml" "$pnpm/rc")
assert "second run succeeds" run_install "$home"
check_eq "second run leaves both files as they were" "$(cat "$pnpm/config.yaml" "$pnpm/rc")" "$before"

# A value the user already set stays, whatever it is.
home=$(fresh_home preset)
pnpm=$(mac_pnpm "$home")
mkdir -p "$pnpm"
printf 'storeDir: /tmp/store\nminimumReleaseAge: 60\n' >"$pnpm/config.yaml"
printf 'minimum-release-age=60\n' >"$pnpm/rc"
assert "installer succeeds with preset values" run_install "$home"
check_eq "preset config.yaml is kept" "$(cat "$pnpm/config.yaml")" "$(printf 'storeDir: /tmp/store\nminimumReleaseAge: 60')"
check_eq "preset rc is kept" "$(cat "$pnpm/rc")" "minimum-release-age=60"

# The camelCase spelling in rc also counts as set.
home=$(fresh_home camel-rc)
pnpm=$(mac_pnpm "$home")
mkdir -p "$pnpm"
printf 'minimumReleaseAge=60\n' >"$pnpm/rc"
run_install "$home"
check_eq "camelCase rc key is kept" "$(cat "$pnpm/rc")" "minimumReleaseAge=60"

# Any other spelling of a set key also counts, because a duplicate key breaks pnpm 11's config.yaml.
for spelling in "'minimumReleaseAge': 60" "minimumReleaseAge : 60" "{minimumReleaseAge: 60}" "# minimumReleaseAge: 60"; do
	home=$(fresh_home "yaml-$RANDOM")
	pnpm=$(mac_pnpm "$home")
	mkdir -p "$pnpm"
	printf '%s\n' "$spelling" >"$pnpm/config.yaml"
	run_install "$home"
	check_eq "config.yaml with [$spelling] is kept" "$(cat "$pnpm/config.yaml")" "$spelling"
done
for spelling in "  minimum-release-age=60" "MINIMUM_RELEASE_AGE=60" "minimum-release-age = 60"; do
	home=$(fresh_home "rc-$RANDOM")
	pnpm=$(mac_pnpm "$home")
	mkdir -p "$pnpm"
	printf '%s\n' "$spelling" >"$pnpm/rc"
	run_install "$home"
	check_eq "rc with [$spelling] is kept" "$(cat "$pnpm/rc")" "$spelling"
done

# Other settings survive, and a file without a trailing newline still gets its own line.
home=$(fresh_home other-settings)
pnpm=$(mac_pnpm "$home")
mkdir -p "$pnpm"
printf 'storeDir: /tmp/store' >"$pnpm/config.yaml"
printf 'save-exact=true' >"$pnpm/rc"
run_install "$home"
check_eq "config.yaml keeps its setting and adds the age" "$(cat "$pnpm/config.yaml")" "$(printf 'storeDir: /tmp/store\nminimumReleaseAge: 4320')"
check_eq "rc keeps its setting and adds the age" "$(cat "$pnpm/rc")" "$(printf 'save-exact=true\nminimum-release-age=4320')"

# Bun reads the age in seconds, and it must match pnpm's three days.
check_eq "bunfig sets three days in seconds" "$(grep -E '^minimumReleaseAge' "${REPO_ROOT}/bun/bunfig.toml.symlink")" "minimumReleaseAge = $((4320 * 60))"

print_results
