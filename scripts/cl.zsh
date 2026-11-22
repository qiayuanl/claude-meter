# cl [account] [claude arguments...]: runs Claude Code on an account folder in ~/.claude-accounts.
# Without an account name, it opens the account ClaudeMeter advises for the session's model family
# (the file next-account-fable or next-account-opus, used only while ClaudeMeter runs). The family comes
# from --model in the arguments, else from "model" in ~/.claude/settings.json, which account folders
# link: Fable when that model names Fable, else Opus.
#
# claude [arguments...]: plain Claude Code, after the same safety check as cl.
#
# Install: ln -s <repo>/scripts/cl.zsh ~/.oh-my-zsh/custom/claude-accounts.zsh
# (oh-my-zsh sources that folder after compinit). Without oh-my-zsh: source it from ~/.zshrc after compinit.
#
# The folder path is passed exactly as "$HOME/.claude-accounts/<account>", because Claude Code keys the
# account's Keychain item on that exact string: another spelling (a trailing slash, a symlink) is a
# separate login.

# Every Claude Code session deletes conversations older than cleanupPeriodDays (default 30) from its
# projects folder. When that folder is shared between accounts, a session with a short value deletes the
# old conversations of all accounts. Shortest value this check accepts: 100 years.
_claude_min_cleanup_days=36500

# _claude_keeps <config folder> [claude arguments...]: true unless a session started here could delete
# shared conversations: the folder's projects is a link and its settings.json, a .claude/settings.json or
# .claude/settings.local.json from the working directory up to /, or a --settings or --setting-sources
# argument could make cleanupPeriodDays less than the minimum.
_claude_keeps() {
  local cfg=$1 d=$PWD f v
  shift
  [[ -L $cfg/projects ]] || return 0
  if (( ${@[(I)--setting*]} )); then
    print -u2 "claude: refused: --settings or --setting-sources could change cleanupPeriodDays for the shared conversations in ${cfg/#$HOME/~}/projects"
    return 1
  fi
  v=$(plutil -extract cleanupPeriodDays raw -o - $cfg/settings.json 2>/dev/null)
  if [[ $v != <-> ]] || (( v < _claude_min_cleanup_days )); then
    print -u2 "claude: refused: ${cfg/#$HOME/~}/settings.json sets cleanupPeriodDays ${v:-to nothing (30 days)}," \
      "so the session would delete shared conversations older than that"
    return 1
  fi
  while :; do
    for f in $d/.claude/settings.json $d/.claude/settings.local.json; do
      [[ -r $f ]] || continue
      v=$(plutil -extract cleanupPeriodDays raw -o - $f 2>/dev/null) || continue
      if [[ $v != <-> ]] || (( v < _claude_min_cleanup_days )); then
        print -u2 "claude: refused: ${f/#$HOME/~} sets cleanupPeriodDays $v, so the session would delete shared conversations"
        return 1
      fi
    done
    [[ $d == / ]] && break
    d=${d:h}
  done
}

claude() {
  _claude_keeps ${CLAUDE_CONFIG_DIR:-$HOME/.claude} "$@" || return 1
  command claude "$@"
}

cl() {
  local root="$HOME/.claude-accounts" dir
  if [[ -n ${1-} && $1 != -* ]]; then
    if [[ $1 == */* || $1 == .* || ! -d $root/$1 ]]; then
      local -a names=($root/*(/N:t))
      print -u2 "cl: no account '$1'. Accounts: ${(j:, :)names}"
      return 1
    fi
    dir=$root/$1
    shift
  else
    local model= family=opus i
    for (( i = 1; i <= $#; i++ )); do
      case ${@[i]} in
        --model) model=${@[i+1]-} ;;
        --model=*) model=${@[i]#--model=} ;;
      esac
    done
    [[ -z $model ]] && model=$(plutil -extract model raw -o - $HOME/.claude/settings.json 2>/dev/null)
    [[ ${model:l} == *fable* ]] && family=fable
    local next="$HOME/Library/Application Support/ClaudeMeter/next-account-$family"
    pgrep -qx ClaudeMeter && [[ -r $next ]] && dir=$(<$next)
    local name=${dir#$root/}
    if [[ -z $name || $name == $dir || $name == */* || $name == .* || ! -d $root/$name ]]; then
      print -u2 "cl: ClaudeMeter advises no account for ${(C)family} now. Use: cl <account>"
      return 1
    fi
    dir=$root/$name
    print -u2 "cl: $name (${(C)family})"
  fi
  [[ -L $dir/sessions ]] ||
    print -u2 "cl: ${dir:t} has its own sessions folder, so sessions of other accounts cannot find this one."
  _claude_keeps $dir "$@" || return 1
  CLAUDE_CONFIG_DIR=$dir command claude "$@"
}

_cl() {
  if (( CURRENT == 2 )) && [[ $PREFIX != -* ]]; then
    local -a names=($HOME/.claude-accounts/*(/N:t))
    compadd -a names
  else
    [[ -d $HOME/.claude-accounts/${words[2]} ]] && { words[2]=(); (( CURRENT-- )) }
    words[1]=claude
    _normal
  fi
}
compdef _cl cl
