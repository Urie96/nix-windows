# nix-windows runner.
#
# Three modes share one read-back implementation:
#
#   plan   print what differs, change nothing (always exits 0)
#   apply  write the differences, then record the applied set in the journal
#   check  exit 1 when the Windows side differs from the Nix side
#
# The resource list is NOT shell code. It is a data file separated by the
# ASCII unit separator (0x1f), which -- unlike a tab -- is not IFS whitespace,
# so empty fields survive
# (NIX_WINDOWS_DATA) generated at evaluation time, one record per line:
#
#   file      key  target  source  -       -      -
#   registry  key  key     name    type    value  -
#   script    key  probe   script  -       -      -
#
# Keeping the data out of the script is what makes this file shellcheckable
# and keeps the semantics of each kind written down exactly once:
#   - a file is in place when its content compares equal,
#   - a registry value is in place when `reg query` reports the same type and
#     the same value,
#   - a script is in place when its `probe` exits 0 (empty probe = unknown).
#
# The journal ("what this tree wrote last time") is a copy of the data file
# with a small header, stored in %LOCALAPPDATA%\nix-windows\journal.tsv. It
# exists for one reason: without it, a resource that disappears from the Nix
# configuration can never be cleaned up, because nothing can tell a stale file
# of ours apart from a file the user created. It is written only after a fully
# successful apply, and it keeps no history (no generations, no rollback).

usage() {
  cat <<'EOF'
usage: nix-windows <plan|apply|check> [--allow-unknown]

  plan    show what would change; writes nothing
  apply   write the changes, then record them in the journal
  check   exit 1 if the Windows side differs from the Nix side

  --allow-unknown   in check mode, do not fail on resources whose state cannot
                    be read back (script resources without a probe)

exit codes: 0 up to date, 1 drift or failed apply, 2 usage or environment error
EOF
}

die() {
  printf 'nix-windows: error: %s\n' "$*" >&2
  exit 2
}

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'nix-windows: warning: %s\n' "$*" >&2
}

fail() {
  warn "$*"
  failed=$((failed + 1))
}

MODE=
ALLOW_UNKNOWN=0
failed=0
STATE=same

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      plan | apply | check)
        if [ -n "$MODE" ]; then
          die "mode given twice: $MODE and $1"
        fi
        MODE=$1
        ;;
      --allow-unknown)
        ALLOW_UNKNOWN=1
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        die "unknown argument: $1 (see --help)"
        ;;
    esac
    shift
  done
  if [ -z "$MODE" ]; then
    usage >&2
    exit 2
  fi
}

init() {
  # Files written to the Windows side from a root shell end up owned by
  # Administrators, which then breaks every later user-scope run.
  if [ "$(id -u)" -eq 0 ]; then
    die "do not run this as root: files written to the Windows side would be owned by Administrators"
  fi

  # Short alias used by resource probes and apply snippets, so a probe reads
  # like `test -e "$windows_home/..."`. Empty for system trees.
  windows_home=$NIX_WINDOWS_HOME

  if [ "$NIX_WINDOWS_TREE_TYPE" = "home" ]; then
    if [ -z "$windows_home" ] || [ ! -d "$windows_home" ]; then
      die "the Windows home directory does not exist: ${windows_home:-<unset>}"
    fi
  fi

  # WSL does not put Windows binaries on PATH for non-interactive shells.
  # A tree that only manages files does not need them, so their absence is
  # reported by the resources that do (see require_reg).
  if [ -d "$NIX_WINDOWS_SYSTEM32" ]; then
    PATH="$PATH:$NIX_WINDOWS_SYSTEM32"
    export PATH
  fi

  journal_dir=$NIX_WINDOWS_JOURNAL_DIR
  journal=$journal_dir/journal.tsv
}

R_KIND=()
R_KEY=()
R_A=()
R_B=()
R_C=()
R_D=()

load_resources() {
  local kind key a b c d _
  while IFS=$'\x1f' read -r kind key a b c d _; do
    if [ -z "$kind" ]; then
      continue
    fi
    R_KIND+=("$kind")
    R_KEY+=("$key")
    R_A+=("$a")
    R_B+=("$b")
    R_C+=("$c")
    R_D+=("$d")
  done <"$NIX_WINDOWS_DATA"
}

J_KIND=()
J_KEY=()
J_A=()
J_B=()

load_journal() {
  local kind key a b _
  if [ ! -f "$journal" ]; then
    # No journal yet: nothing is known to be ours, so nothing can be cleaned
    # up. The three-way comparison degrades to "desired vs actual".
    return 0
  fi
  while IFS=$'\x1f' read -r kind key a b _; do
    case "$kind" in
      "" | "#"*) continue ;;
    esac
    J_KIND+=("$kind")
    J_KEY+=("$key")
    J_A+=("$a")
    J_B+=("$b")
  done <"$journal"
}

# Reads `reg query` output and splits the single result row into name, type and
# value. The columns are found by locating the REG_* token, not by counting
# spaces, so a localized Windows build (different header text) still works.
registry_row() {
  awk '
    {
      # reg.exe prints CRLF even when its output is redirected.
      gsub(/\r/, "")
      sep = 0
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^REG_[A-Z_]+$/) { sep = i; break }
      }
      if (sep == 0) next
      name = ""
      for (i = 1; i < sep; i++) name = (name == "" ? $i : name " " $i)
      value = ""
      for (i = sep + 1; i <= NF; i++) value = (value == "" ? $i : value " " $i)
      print name "\t" $sep "\t" value
      exit
    }
  '
}

require_reg() {
  if [ ! -x "$NIX_WINDOWS_SYSTEM32/reg.exe" ]; then
    die "cannot find reg.exe in $NIX_WINDOWS_SYSTEM32 (this must run inside WSL)"
  fi
}

registry_state() {
  local key=$1 name=$2 type=$3 value=$4 out row qname qtype qvalue
  require_reg
  if ! out=$(reg.exe query "$key" /v "$name" 2>/dev/null); then
    STATE=missing
    return 0
  fi
  row=$(printf '%s\n' "$out" | registry_row) || row=
  if [ -z "$row" ]; then
    STATE=missing
    return 0
  fi
  IFS=$'\t' read -r qname qtype qvalue <<<"$row"
  if [ "$qname" != "$name" ] || [ -z "$qtype" ]; then
    STATE=missing
  elif [ "$qtype" != "$type" ]; then
    STATE=wrongtype
  elif [ "$qvalue" != "$value" ]; then
    STATE=stale
  else
    STATE=same
  fi
  return 0
}

state_of() {
  local kind=$1 a=$2 b=$3 c=$4 d=$5
  STATE=same
  case "$kind" in
    file)
      if [ ! -f "$a" ]; then
        STATE=missing
      elif ! cmp -s "$b" "$a"; then
        STATE=stale
      fi
      ;;
    registry)
      registry_state "$a" "$b" "$c" "$d"
      ;;
    script)
      if [ -z "$a" ]; then
        STATE=unknown
      elif eval "$a" >/dev/null 2>&1; then
        STATE=same
      else
        STATE=missing
      fi
      ;;
    *)
      die "unknown resource kind: $kind"
      ;;
  esac
  return 0
}

describe() {
  case "$1" in
    missing) printf 'missing' ;;
    stale) printf 'content differs' ;;
    wrongtype) printf 'type differs' ;;
    unknown) printf 'cannot be read back' ;;
    obsolete) printf 'still present, no longer declared' ;;
    *) printf '%s' "$1" ;;
  esac
}

report() {
  printf '%s %s (%s)\n' "$1" "$2" "$(describe "$3")"
}

apply_item() {
  local kind=$1 key=$2 a=$3 b=$4 c=$5 d=$6
  case "$kind" in
    file)
      if ! mkdir -p "$(dirname "$a")"; then
        fail "cannot create the directory of $key"
        return 0
      fi
      # `install` instead of `cp`: store paths are read-only and drvfs would
      # map that onto an NTFS read-only attribute.
      if install -m 0644 "$b" "$a"; then
        log "  wrote $key"
      else
        fail "failed to write $key ($a)"
      fi
      ;;
    registry)
      require_reg
      if reg.exe add "$a" /v "$b" /t "$c" /d "$d" /f >/dev/null; then
        log "  wrote $key"
      else
        fail "failed to write registry value $key"
      fi
      ;;
    script)
      log "  running $key"
      if ! "$b"; then
        fail "$key failed (see the output above)"
      fi
      ;;
  esac
}

obsolete_present() {
  local kind=$1 a=$2 b=$3
  case "$kind" in
    file)
      [ -e "$a" ]
      ;;
    registry)
      require_reg
      reg.exe query "$a" /v "$b" >/dev/null 2>&1
      ;;
    *)
      # script resources cannot be undone, so they are never reported.
      return 1
      ;;
  esac
}

remove_entry() {
  local kind=$1 key=$2 a=$3 b=$4
  case "$kind" in
    file)
      if rm -f "$a"; then
        log "  removed $key"
      else
        fail "failed to remove $key ($a)"
      fi
      ;;
    registry)
      require_reg
      if reg.exe delete "$a" /v "$b" /f >/dev/null; then
        log "  removed $key"
      else
        fail "failed to remove registry value $key"
      fi
      ;;
  esac
}

in_current() {
  local want=$1 i
  for i in "${!R_KEY[@]}"; do
    if [ "${R_KEY[$i]}" = "$want" ]; then
      return 0
    fi
  done
  return 1
}

OBS=()

load_obsolete() {
  OBS=()
  local j
  for j in "${!J_KEY[@]}"; do
    if ! in_current "${J_KEY[$j]}"; then
      OBS+=("$j")
    fi
  done
}

obsolete_present_indices() {
  OBS_PRESENT=()
  local j
  for j in "${OBS[@]}"; do
    if obsolete_present "${J_KIND[$j]}" "${J_A[$j]}" "${J_B[$j]}"; then
      OBS_PRESENT+=("$j")
    fi
  done
}

write_journal() {
  local tmp
  if ! mkdir -p "$journal_dir"; then
    warn "cannot create $journal_dir; the journal was not updated"
    return 0
  fi
  tmp=$journal.tmp
  if ! {
    printf '# nix-windows journal\n'
    printf '# tree %s (%s)\n' "$NIX_WINDOWS_TREE" "$NIX_WINDOWS_TREE_TYPE"
    printf '# rev %s\n' "$NIX_WINDOWS_REV"
    printf '# written-at %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cat "$NIX_WINDOWS_DATA"
  } >"$tmp"; then
    warn "cannot write $tmp; the journal was not updated"
    return 0
  fi
  mv -f "$tmp" "$journal"
}

mode_plan() {
  local i changes=0 unknown=0
  log "tree $NIX_WINDOWS_TREE ($NIX_WINDOWS_TREE_TYPE, rev $NIX_WINDOWS_REV)"
  for i in "${!R_KIND[@]}"; do
    state_of "${R_KIND[$i]}" "${R_A[$i]}" "${R_B[$i]}" "${R_C[$i]}" "${R_D[$i]}"
    case "$STATE" in
      same) ;;
      unknown)
        unknown=$((unknown + 1))
        report '?' "${R_KEY[$i]}" "$STATE"
        ;;
      missing)
        changes=$((changes + 1))
        report '+' "${R_KEY[$i]}" "$STATE"
        ;;
      *)
        changes=$((changes + 1))
        report '~' "${R_KEY[$i]}" "$STATE"
        ;;
    esac
  done
  load_obsolete
  obsolete_present_indices
  for i in "${OBS_PRESENT[@]}"; do
    report '-' "${J_KEY[$i]}" obsolete
  done
  log ""
  log "plan: ${#R_KIND[@]} resource(s), $changes to write, ${#OBS_PRESENT[@]} obsolete, $unknown unknown"
}

mode_check() {
  local i drift=0 unknown=0
  for i in "${!R_KIND[@]}"; do
    state_of "${R_KIND[$i]}" "${R_A[$i]}" "${R_B[$i]}" "${R_C[$i]}" "${R_D[$i]}"
    case "$STATE" in
      same) ;;
      unknown)
        if [ "$ALLOW_UNKNOWN" -eq 1 ]; then
          log "? ${R_KEY[$i]} ($(describe "$STATE"), allowed)"
        else
          unknown=$((unknown + 1))
          report '?' "${R_KEY[$i]}" "$STATE"
        fi
        ;;
      missing)
        drift=$((drift + 1))
        report '+' "${R_KEY[$i]}" "$STATE"
        ;;
      *)
        drift=$((drift + 1))
        report '~' "${R_KEY[$i]}" "$STATE"
        ;;
    esac
  done
  load_obsolete
  obsolete_present_indices
  for i in "${OBS_PRESENT[@]}"; do
    drift=$((drift + 1))
    report '-' "${J_KEY[$i]}" obsolete
  done
  if [ "$drift" -gt 0 ] || [ "$unknown" -gt 0 ]; then
    log ""
    log "check: ${#R_KIND[@]} resource(s), $drift drifted, ${#OBS_PRESENT[@]} obsolete, $unknown unknown"
    exit 1
  fi
  log "check: ${#R_KIND[@]} resource(s), up to date"
}

mode_apply() {
  local i applied=0 removed=0
  for i in "${!R_KIND[@]}"; do
    state_of "${R_KIND[$i]}" "${R_A[$i]}" "${R_B[$i]}" "${R_C[$i]}" "${R_D[$i]}"
    if [ "$STATE" != "same" ]; then
      apply_item \
        "${R_KIND[$i]}" "${R_KEY[$i]}" \
        "${R_A[$i]}" "${R_B[$i]}" "${R_C[$i]}" "${R_D[$i]}"
      applied=$((applied + 1))
    fi
  done
  load_obsolete
  obsolete_present_indices
  for i in "${OBS_PRESENT[@]}"; do
    remove_entry "${J_KIND[$i]}" "${J_KEY[$i]}" "${J_A[$i]}" "${J_B[$i]}"
    removed=$((removed + 1))
  done
  if [ "$failed" -gt 0 ]; then
    warn "$failed change(s) failed; the journal was left untouched"
  else
    write_journal
  fi
  log ""
  log "apply: $applied written, $removed removed, $failed failed"
  if [ "$failed" -gt 0 ]; then
    exit 1
  fi
}

main() {
  parse_args "$@"
  init
  load_resources
  load_journal
  case "$MODE" in
    plan) mode_plan ;;
    apply) mode_apply ;;
    check) mode_check ;;
  esac
}

main "$@"
