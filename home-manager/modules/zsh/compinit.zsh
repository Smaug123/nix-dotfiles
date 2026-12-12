# Initialise completion from a dump that is reused until the completion
# environment changes.
#
# The environment is identified by the key below: each `fpath` entry with
# symlinks resolved, plus its modification time. Nix profile directories
# resolve to store paths, which change whenever their contents do; the
# modification time catches files added to or removed from a mutable
# directory. The key is the dump's first line, so dump and key are
# replaced together by a single rename and cannot disagree.
#
# A file edited in place in a mutable directory doesn't change the key;
# delete the dump to pick such a change up.
autoload -U compinit
() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat
  zmodload -F zsh/files b:zf_mkdir b:zf_mv b:zf_rm

  local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/zsh"
  local dump="$cache_dir/zcompdump"

  local dir
  local -a parts mtime
  for dir in $fpath; do
    mtime=()
    zstat -A mtime +mtime -- "$dir" 2>/dev/null
    parts+=("${dir:A}" "${mtime[1]-}")
  done
  local key="#compinit-key ${ZSH_VERSION} ${(j: :)${(@q+)parts}}"

  local first_line=""
  [[ -r "$dump" ]] && IFS= read -r first_line < "$dump"
  if [[ "$first_line" == "$key" ]]; then
    compinit -C -d "$dump"
    return
  fi

  # compinit -C still scans fpath and writes a dump when the dump file
  # doesn't exist. Unique names keep concurrent shells from interfering.
  zf_mkdir -p -- "$cache_dir"
  local fresh="$dump.fresh.$$"
  local keyed="$dump.keyed.$$"
  zf_rm -f -- "$fresh" "$keyed"
  compinit -C -d "$fresh"
  if [[ -r "$fresh" ]]; then
    { print -r -- "$key"; print -r -- "$(<"$fresh")" } > "$keyed" &&
      zf_mv -f -- "$keyed" "$dump"
    zf_rm -f -- "$fresh" "$keyed"
  fi
  typeset -g _comp_dumpfile="$dump"
}
