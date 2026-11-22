#!/bin/zsh
# share-config.zsh [--force] [--undo] (<account>... | --all)
#
# Links entries of each account folder in ~/.claude-accounts to the same entries in ~/.claude, in this order:
#   settings.json  model, effort, permissions, status line, enabled plugins, and cleanupPeriodDays
#   plugins        the plugins that settings.json enables
#   sessions       sessions of all accounts find and message each other (ListAgents, SendMessage)
#   projects       conversations and auto-memory: any account resumes any conversation
#   CLAUDE.md      the same user instructions
#   skills         the same skills; skills/synced keeps one folder per organization and user
#
# projects is linked only when the account's settings.json is the shared one and sets cleanupPeriodDays to
# at least 36500 (100 years). Every Claude Code session deletes conversations older than cleanupPeriodDays
# (default 30) from its projects folder, so one account session without that setting deletes the old
# conversations of all accounts. A projects link whose account fails this check is replaced by an empty folder.
#
# Each link names the real location. When ~/.claude/projects links to ~/.claude-shared/projects (README), the
# permission rule Edit(~/.claude-shared/projects/*/memory/**) in ~/.claude/settings.json lets every session
# write memory there: Claude Code asks before a write that leads into another session's config folder,
# whatever the rules say.
#
# Before an entry is linked, the conversations, synced skills and synced plugins that only the account
# folder has are copied into ~/.claude file by file (existing files win); then the entry is moved to
# <account>/.pre-share-backup/<time>/. Nothing is deleted. --undo replaces each link with the newest
# backed-up copy that is not itself a link (an empty folder for sessions and skills without one). projects
# becomes an empty folder and its backed-up copy stays in the backup, because the restored settings.json
# may delete old conversations.
# An account with a running process whose CLAUDE_CONFIG_DIR is that folder is skipped, unless --force.
# Running it again changes nothing.
set -euo pipefail

root=$HOME/.claude-accounts
src=$HOME/.claude
undo=0 force=0
slugs=()
for arg in "$@"; do
  case $arg in
    --undo) undo=1 ;;
    --force) force=1 ;;
    --all) slugs+=($root/*(/N:t)) ;;
    -*) print -u2 "unknown option $arg"; exit 2 ;;
    *) slugs+=($arg) ;;
  esac
done
(( $#slugs )) || { print -u2 "usage: share-config.zsh [--force] [--undo] (<account>... | --all)"; exit 2 }
entries=(settings.json plugins sessions projects CLAUDE.md skills)

# True when a process started with CLAUDE_CONFIG_DIR=$1. Matches only that variable; nothing is kept or printed.
in_use() {
  ps -A -E -ww -o command= 2>/dev/null | tr ' ' '\n' |
    awk -v d="$1" '$0 == "CLAUDE_CONFIG_DIR=" d { found = 1 } END { exit !found }'
}

# True when $1/settings.json is the shared settings file and sets cleanupPeriodDays to at least 36500.
keeps_conversations() {
  local mine=$1/settings.json shared=$src/settings.json v
  [[ -e $mine && ${mine:A} == ${shared:A} ]] || return 1
  v=$(plutil -extract cleanupPeriodDays raw -o - $shared 2>/dev/null) && [[ $v == <-> ]] && (( v >= 36500 ))
}

rc=0

mkdir -p -m 700 $src/sessions
for slug in $slugs; do
  dir=$root/$slug
  if [[ -z $slug || $slug == .* || $slug == */* || ! -d $dir || -L $dir || ${dir:A:h} != ${root:A} ]]; then
    print -u2 "$slug: not an account folder, skipped"; rc=1; continue
  fi
  if (( ! force )) && in_use $dir; then print -u2 "$slug: a process uses this folder, skipped"; rc=1; continue; fi

  if (( undo )); then
    # projects first, so it never stays shared after settings.json is gone.
    for e in projects ${entries:#projects}; do
      [[ -L $dir/$e ]] || continue
      rm $dir/$e   # the link only
      if [[ $e == projects ]]; then mkdir -m 700 $dir/projects; continue; fi
      restored=
      for b in $dir/.pre-share-backup/*(/NOn); do
        if [[ -e $b/$e && ! -L $b/$e ]]; then mv $b/$e $dir/$e; restored=$b; break; fi
      done
      if [[ -z $restored ]]; then
        if [[ $e == (sessions|skills) ]]; then mkdir -m 700 $dir/$e
        else print -u2 "$slug/$e: no backed-up copy, left out"; fi
      fi
    done
    print "$slug: unlinked"
    continue
  fi

  backup=$dir/.pre-share-backup/$(date +%Y%m%d-%H%M%S)
  mkdir -p -m 700 $backup
  linked=()
  for e in $entries; do
    target=$src/$e
    if [[ ! -e $target ]]; then print -u2 "$slug/$e: $target is missing, not linked"; continue; fi
    target=${target:A}
    current=$dir/$e
    if [[ $e == projects ]] && ! keeps_conversations $dir; then
      if [[ -L $current ]]; then rm $current && mkdir -m 700 $current; fi
      print -u2 "$slug/projects: not shared: settings.json is not the shared one with cleanupPeriodDays >= 36500"
      rc=1
      continue
    fi
    [[ -L $current && $(readlink $current) == $target ]] && continue
    if [[ -L $current ]]; then
      rm $current   # an old share link holds no data
    elif [[ -e $current ]]; then
      if [[ $e == projects ]]; then rsync -a --ignore-existing $current/ $target/
      elif [[ -d $current/synced ]]; then rsync -a --ignore-existing $current/synced/ $target/synced/
      fi
      mv $current $backup/$e
    fi
    ln -s $target $current
    linked+=($e)
  done
  rmdir $backup 2>/dev/null || true
  if (( $#linked )); then print "$slug: linked ${(j:, :)linked}"; else print "$slug: unchanged"; fi
done
exit $rc
