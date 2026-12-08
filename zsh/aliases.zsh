# Pytest
unalias pytest-changes 2>/dev/null
pytest-changes() {
  local changes=$(git bchanges)
  if [[ "$1" == "--test-only" ]]; then
    # Only run test files that have actually changed
    echo "$changes" | grep -E 'test.*\.py$' | xargs -r pytest "${@:2}"
  else
    snob $changes | xargs -r pytest "$@"
  fi
}
_pytest-changes() {
  if (( CURRENT == 2 )) && [[ "$words[2]" != --test-only ]]; then
    _arguments '1:option:(--test-only)' '*::pytest args:_pytest'
  else
    _pytest
  fi
}
compdef _pytest-changes pytest-changes

# Disk Space Management
alias disk-check='~/.dotfiles/bin/check-disk-space'
alias disk-free='df -h /System/Volumes/Data | tail -1 | awk "{print \$4}"'
alias disk-usage='df -h / /System/Volumes/Data | grep -v "^Filesystem"'
alias disk-usage-all='df -h'
alias disk-cleanup='~/.dotfiles/bin/disk-cleanup'
alias disk-cleanup-aggressive='~/.dotfiles/bin/disk-cleanup --aggressive'
alias disk-cleanup-docker='~/.dotfiles/bin/disk-cleanup --module docker'
alias disk-cleanup-docker-aggressive='~/.dotfiles/bin/disk-cleanup --module docker --aggressive'
alias disk-cleanup-rust='~/.dotfiles/bin/disk-cleanup --module rust'
alias disk-cleanup-rust-aggressive='~/.dotfiles/bin/disk-cleanup --module rust --aggressive'
alias disk-cleanup-caches='~/.dotfiles/bin/disk-cleanup --module python'
alias disk-monitor-log='tail -f ~/.dotfiles/.notes/disk-monitor.log'

# PR Reviews
alias pr-review='~/.dotfiles/bin/pr-review.sh'
alias submit-review='~/.dotfiles/bin/pr-review.sh submit'

# Claude Code
alias cc='claude'
# ~/.claude-personal is signed in to the personal account, so its login does not replace the default one.
alias claude-personal='CLAUDE_CONFIG_DIR="$HOME/.claude-personal" claude'
alias ccp='claude-personal'
# ~/.claude-max is signed in to the Max plan of the phil.h@posthog.com's Organization login.
alias claude-max='CLAUDE_CONFIG_DIR="$HOME/.claude-max" claude'
alias ccm='claude-max'
# ~/.claude-automation is signed in to the PostHog team seat. The scheduled jobs in bin/ run under it too.
alias claude-team='CLAUDE_CONFIG_DIR="$HOME/.claude-automation" claude'
alias cctm='claude-team'
alias claude-work='CLAUDE_CONFIG_DIR="$HOME/.claude-work" claude'
alias ccw='claude-work'
# aicommit [--push] [<message hint>] — headless /commit --force, optionally pushing after.
aicommit() {
  local push=false
  local hint=()
  for arg in "$@"; do
    if [[ "$arg" == "--push" ]]; then
      push=true
    else
      hint+=("$arg")
    fi
  done
  claude -p "/commit --force ${hint[*]}" --permission-mode acceptEdits --allowedTools "Bash(git:*)" "Read" "Edit" || return 1
  if $push; then
    git push
  fi
}

# aisquash [--push] [<message hint>] — headless /squash, optionally force-pushing after.
# Squash rewrites history, so --push uses `git pushf` (--force-with-lease --force-if-includes).
aisquash() {
  local push=false
  local hint=()
  for arg in "$@"; do
    if [[ "$arg" == "--push" ]]; then
      push=true
    else
      hint+=("$arg")
    fi
  done
  claude -p "/squash ${hint[*]}" --permission-mode acceptEdits --allowedTools "Bash" "Read" "Edit" "Write" || return 1
  if $push; then
    git pushf
  fi
}