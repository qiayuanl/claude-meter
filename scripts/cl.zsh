# cl [account] [claude arguments...]: Claude Code on the account folder ~/.claude-accounts/<account>.
# Without an account name: the account ClaudeMeter advises, for Fable when --model or the "model" setting names
# Fable, else for Opus. A first argument with a space is a prompt: cl "fix the tests".
# claude [arguments...]: plain Claude Code. Both first check that the session keeps the shared conversations, and start
# wake.py, which continues sessions after a usage limit.
#
# Install: ln -s <repo>/scripts/cl.zsh ~/.oh-my-zsh/custom/claude-accounts.zsh, or source it from ~/.zshrc after
# compinit.

# claude_keeps_conversations <config folder> [claude arguments...]: false when the folder shares conversations and a
# setting could make cleanupPeriodDays less than 36500 (100 years), because every session deletes older conversations.
# A folder shares them when it links to them, and ~/.claude also when an account links to them. Checked: the folder's
# settings.json, .claude/settings*.json from here up to /, and --setting* arguments. Claude Code's Bash tool runs
# commands in a copy of the shell that keeps no variables and no function whose name starts with one underscore, so the
# name has none and the minimum is a local.
claude_keeps_conversations() {
  local config=$1 folder=${PWD:P} file days minimum=36500
  shift
  local -a links=($config/(projects|file-history)(N@))
  [[ $config == $HOME/.claude ]] && links+=($HOME/.claude-accounts/*/(projects|file-history)(N@))
  (( $#links )) || return 0
  if (( ${@[(I)--setting*]} )); then
    print -u2 "claude: refused: --settings or --setting-sources could delete the shared conversations"
    return 1
  fi
  local -a files=($config/settings.json /.claude/settings{,.local}.json(N))
  while [[ $folder != / ]]; do
    files+=($folder/.claude/settings{,.local}.json(N))
    folder=${folder:h}
  done
  for file in $files; do
    if ! days=$(plutil -extract cleanupPeriodDays raw -o - $file 2>/dev/null); then
      # Project settings without the key leave the account's value in force. Claude Code's default is 30.
      [[ $file == $config/settings.json ]] || continue
      days=30
    fi
    if [[ $days != <-> || $(plutil -type cleanupPeriodDays $file 2>/dev/null) == string ]] || (( days < minimum )); then
      print -u2 "claude: refused: cleanupPeriodDays is $days in $file, so shared conversations would be deleted"
      return 1
    fi
  done
}

# Starts wake.py from this Ghostty tab in place of a running one, which can belong to a Ghostty that has quit.
claude_wakes_after_limits() {
  local script=${${(%):-%x}:A:h}/wake.py
  [[ $TERM_PROGRAM == ghostty && -t 1 && -x $script ]] || return 0
  pkill -f "[Pp]ython[^ ]* $script\$"
  # The second one waits, and takes over if the first one dies.
  $script && $script
}

claude() {
  claude_keeps_conversations ${CLAUDE_CONFIG_DIR:-$HOME/.claude} "$@" || return
  claude_wakes_after_limits
  command claude "$@"
}

cl() {
  local root=$HOME/.claude-accounts name
  if [[ -n ${1-} && $1 != -* && ( $1 != *[[:space:]]* || -d $root/$1 ) ]]; then
    name=$1
    shift
  else
    local family=opus model=$(plutil -extract model raw -o - $HOME/.claude/settings.json 2>/dev/null) i
    for (( i = 1; i <= $#; i++ )); do
      case ${@[i]} in
        --model) model=${@[i+1]-} ;;
        --model=*) model=${@[i]#--model=} ;;
      esac
    done
    [[ ${model:l} == *fable* ]] && family=fable
    local advice="$HOME/Library/Application Support/ClaudeMeter/next-account-$family"
    pgrep -qx ClaudeMeter && [[ -r $advice ]] && name=${$(<$advice):t}
    print -u2 "cl: ${name:-ClaudeMeter advises no account} (${(C)family})"
  fi
  if [[ -z $name || $name == (*/*|.*) || ! -d $root/$name ]]; then
    local -a names=($root/*(/N:t))
    print -u2 "cl: ${name:+no account ${(qq)name}. }Name an account first: ${(j:, :)names}"
    return 1
  fi
  claude_keeps_conversations $root/$name "$@" || return
  claude_wakes_after_limits
  # Exactly this spelling: Claude Code keys the login on the string.
  CLAUDE_CONFIG_DIR=$root/$name command claude "$@"
}

_cl() {
  if (( CURRENT == 2 )) && [[ $PREFIX != -* ]]; then
    compadd -- $HOME/.claude-accounts/*(/N:t)
  else
    _default
  fi
}
compdef _cl cl
