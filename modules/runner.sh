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
#   file      key  target  source  onChange  -      -
#   registry  key  key     name    type    value  -
#   script    key  probe   script  -       -      -
#   winget    key  id      source  scope   -      -
#
# Keeping the data out of the script is what makes this file shellcheckable
# and keeps the semantics of each kind written down exactly once:
#   - a file is in place when its content compares equal,
#     and its `onChange` hook runs only in apply, and only when the write
#     actually happened -- a file already in place has nothing to react to.
#   - a registry value is in place when `reg query` reports the same type and
#     the same value,
#   - a script is in place when its `probe` exits 0 (empty probe = unknown),
#   - a winget package is in place when its id appears in `winget export`.
#
# winget is read back through `winget export` rather than `winget list`: `list
# --id X --exact` exits 0 whether or not the package is installed (measured on
# 1.30.310), and its output is localized. `export` writes JSON, needs one call
# for the whole tree, and carries the installed version for free.
#
# A `scope = machine` package writes HKLM and is started through PowerShell's
# `Start-Process -Verb RunAs`, which raises the UAC prompt on the Windows
# desktop. With no scope at all -- the default -- neither `--scope` nor any
# elevation is added, and the package's own installer decides where it lands and
# raises its own UAC prompt if it needs one. `plan` and `check` never elevate.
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
  # like `test -e "$windows_home/..."`. Empty for system trees. Exported so a
  # file's onChange hook, which is a child process, sees it too.
  windows_home=$NIX_WINDOWS_HOME
  export windows_home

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
J_C=()

load_journal() {
  local kind key a b c _
  if [ ! -f "$journal" ]; then
    # No journal yet: nothing is known to be ours, so nothing can be cleaned
    # up. The three-way comparison degrades to "desired vs actual".
    return 0
  fi
  while IFS=$'\x1f' read -r kind key a b c _; do
    case "$kind" in
      "" | "#"*) continue ;;
    esac
    J_KIND+=("$kind")
    J_KEY+=("$key")
    J_A+=("$a")
    J_B+=("$b")
    J_C+=("$c")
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

# ── winget ─────────────────────────────────────────────────────────────────
# One `winget export` per run, not one `winget list` per package: the export is
# JSON (nothing to localize), covers every declared package in one call, and
# carries the installed version for free.
declare -A WINGET_VERSION=()
WINGET_LOADED=0 # 1 once the export was attempted, so it never runs twice
WINGET_OK=0     # 0 when the export failed: every winget resource is then unknown

require_winget() {
  if [ -z "$NIX_WINDOWS_WINGET" ] || [ ! -e "$NIX_WINDOWS_WINGET" ]; then
    die "cannot find winget.exe at ${NIX_WINDOWS_WINGET:-<unset>} (this must run inside WSL, with App Installer installed)"
  fi
}

require_powershell() {
  if [ -z "$NIX_WINDOWS_POWERSHELL" ] || [ ! -e "$NIX_WINDOWS_POWERSHELL" ]; then
    die "cannot find powershell.exe at ${NIX_WINDOWS_POWERSHELL:-<unset>} (needed to elevate a machine wide winget install)"
  fi
  if [ -z "$NIX_WINDOWS_WINGET_WIN" ]; then
    die "winget.exe has no Windows path, so it cannot be started elevated (is it below /mnt/<drive>/?)"
  fi
}

# Quotes a word for PowerShell: single quotes, with any single quote inside
# doubled. Only two things cross that boundary -- the path of winget.exe and its
# argument line -- and both come from evaluation, which keeps ids and source
# names to [A-Za-z0-9._+@-].
ps_quote() {
  printf "'%s'" "${1//\'/\'\'}"
}

# A machine wide install writes HKLM and needs one UAC prompt. Only the Windows
# desktop can answer it, and `Start-Process -Verb RunAs` is the one thing that
# raises it from here. Everything else about the package is handled exactly as
# for an unscoped install: this only decides how the process is started, and it
# is only used because `scope = machine` was declared.
winget_elevated() {
  local args="$*"
  require_powershell
  timeout "$NIX_WINDOWS_WINGET_TIMEOUT" "$NIX_WINDOWS_POWERSHELL" \
    -NoProfile -NonInteractive -Command "
      \$ErrorActionPreference = 'Stop'
      try {
        \$p = Start-Process -FilePath $(ps_quote "$NIX_WINDOWS_WINGET_WIN") -ArgumentList $(ps_quote "$args") -Verb RunAs -PassThru
      } catch {
        [Console]::Error.WriteLine('nix-windows: elevation was not granted: ' + \$_.Exception.Message)
        exit 1
      }
      \$p.WaitForExit()
      exit \$p.ExitCode
    "
}

# Runs winget, elevated when the resource asks for a machine wide install. The
# exit code is the process's own, but bash keeps only its low byte, so callers
# use it for a message and nothing else -- the read-back decides.
winget_run() {
  local scope=$1
  shift
  if [ "$scope" = "machine" ]; then
    winget_elevated "$@"
  else
    timeout "$NIX_WINDOWS_WINGET_TIMEOUT" "$NIX_WINDOWS_WINGET" "$@"
  fi
}

# Drops the cached export, so the next read sees what an install changed.
#
# It is cleared by assigning an empty array, not with `unset 'WINGET_VERSION[@]'`:
# on bash 5.3 that leaves every element in place (measured), so the cached set
# would only ever grow and a package this run already uninstalled would keep
# reading back as installed -- an uninstall would report a failure after doing
# its job, and the journal would never be written.
winget_forget() {
  WINGET_VERSION=()
  WINGET_LOADED=0
  WINGET_OK=0
}

# `winget export` accepts exactly one `--source`. When every declared package
# names the same source, export only that one (about a second); otherwise
# export the machine's whole default set and let each install pick its source.
#
# A package that names no source may come from any of them, so it rules out
# narrowing the export exactly like a second, disagreeing source does. Skipping
# it instead would let one `source = "msstore"` package pin the export to the
# Store and make every unsourced package read back as missing.
winget_export_source() {
  local i source
  local seen=
  for i in "${!R_KIND[@]}"; do
    [ "${R_KIND[$i]}" = "winget" ] || continue
    source=${R_B[$i]}
    if [ -z "$source" ] || { [ -n "$seen" ] && [ "$source" != "$seen" ]; }; then
      return 0
    fi
    seen=$source
  done
  printf '%s' "$seen"
}

winget_load() {
  local id version source
  local args=(
    export
    --output "$NIX_WINDOWS_WINGET_EXPORT_WIN"
    --include-versions
    --accept-source-agreements
    --disable-interactivity
  )
  if [ "$WINGET_LOADED" -eq 1 ]; then
    return 0
  fi
  WINGET_LOADED=1
  require_winget
  source=$(winget_export_source)
  if [ -n "$source" ]; then
    args+=(--source "$source")
  fi
  rm -f "$NIX_WINDOWS_WINGET_EXPORT"
  if ! "$NIX_WINDOWS_WINGET" "${args[@]}" >/dev/null 2>&1; then
    warn "winget export failed; winget resources cannot be read back"
    return 0
  fi
  if [ ! -f "$NIX_WINDOWS_WINGET_EXPORT" ]; then
    warn "winget export wrote no file to $NIX_WINDOWS_WINGET_EXPORT; winget resources cannot be read back"
    return 0
  fi
  WINGET_OK=1
  # Package ids are case insensitive; the export prints them canonically.
  while IFS=$'\t' read -r id version; do
    if [ -n "$id" ]; then
      WINGET_VERSION[${id,,}]=$version
    fi
  done < <(jq -r '.Sources[]?.Packages[]? | "\(.PackageIdentifier)\t\(.Version // "")"' "$NIX_WINDOWS_WINGET_EXPORT" 2>/dev/null)
}

winget_state() {
  local id=$1
  STATE=unknown
  winget_load
  if [ "$WINGET_OK" -eq 0 ]; then
    return 0
  fi
  if [ -n "${WINGET_VERSION[${id,,}]+present}" ]; then
    STATE=same
  else
    STATE=missing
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
    winget)
      winget_state "$a"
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
        # Only a write fires the hook: a file that is already in place has
        # nothing to react to. There is no read-back for the hook, so a failure
        # is reported and the journal is left alone, but the next apply will
        # not run it again -- the file no longer differs.
        if [ -n "$c" ]; then
          log "  running onChange for $key"
          "$c" "$a" || fail "$key: onChange failed ($c)"
        fi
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
    winget)
      apply_winget "$key" "$a" "$b" "$c"
      ;;
  esac
}

# winget reports HRESULTs and bash sees only the low byte of one, so the code is
# logged and never trusted: the install counts as done when the read-back sees
# the package afterwards. A code in the benign list means winget itself thinks
# it succeeded (already installed, nothing to do, a reboot finishes it) even
# though the export does not list the package -- that is a warning, not a
# failure, because retrying it every run would never converge.
apply_winget() {
  local key=$1 id=$2 source=$3 scope=$4 code=0
  local args=(
    install
    --id "$id"
    --exact
    --silent
    --no-upgrade
    --accept-package-agreements
    --accept-source-agreements
    --disable-interactivity
  )
  # No scope recorded means no `--scope` at all: winget then treats every
  # installer in the manifest as applicable and the installer itself picks the
  # hive. Passing one anyway is what made a manifest without a `Scope` field
  # uninstallable (0x8A150010, reported as exit 16).
  if [ -n "$scope" ]; then
    args+=(--scope "$scope")
  fi
  if [ -n "$source" ]; then
    args+=(--source "$source")
  fi
  require_winget
  if [ "$scope" = "machine" ]; then
    log "  installing $key (machine wide, one UAC prompt)"
  else
    log "  installing $key"
  fi
  # `--disable-interactivity` turns an installer's own prompt into an error
  # instead of a dialog that would hang until the timeout. The UAC prompt of a
  # machine wide install is not that: it belongs to PowerShell, not to winget.
  winget_run "$scope" "${args[@]}" || code=$?
  winget_forget
  winget_state "$id"
  if [ "$STATE" = "same" ]; then
    log "  installed $key"
    return 0
  fi
  case "$code" in
    0 | 9 | 13 | 43 | 97)
      # 0x0 and 0x8A150109 (a reboot finishes it), 0x8A15010D, 0x8A15002B,
      # 0x8A150061 truncated to their low byte.
      warn "$key: winget reported success (exit $code) but the read-back does not list it"
      ;;
    *)
      fail "$key: winget install failed (exit $code, winget logs in %LOCALAPPDATA%\\Microsoft\\WinGet\\Logs)"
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
    winget)
      # The journal keeps the package id in the same field read-back uses.
      winget_state "$a"
      [ "$STATE" = "same" ]
      ;;
    *)
      # script resources cannot be undone, so they are never reported.
      return 1
      ;;
  esac
}

remove_entry() {
  local kind=$1 key=$2 a=$3 b=$4 c=$5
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
    winget)
      # The scope comes from the journal, so a package this tree installed
      # machine wide is removed with the same elevation it was installed with.
      # No scope, or `user`, passes no `--scope` at all: filtering by it would
      # also skip a package winget cannot attribute to either scope.
      local scope=${c:-} code=0
      local args=(uninstall --id "$a" --exact --silent --accept-source-agreements --disable-interactivity)
      require_winget
      if [ "$scope" = "machine" ]; then
        args+=(--scope machine)
        log "  uninstalling $key (machine wide, one UAC prompt)"
      else
        log "  uninstalling $key"
      fi
      winget_run "$scope" "${args[@]}" || code=$?
      # Removals are decided exactly like installs: the code is logged and the
      # read-back is what counts. An uninstaller that returns non-zero after it
      # has already removed the package must not be retried on every apply.
      winget_forget
      winget_state "$a"
      if [ "$STATE" = "missing" ]; then
        if [ "$code" -eq 0 ]; then
          log "  removed $key"
        else
          log "  removed $key (winget exited $code after doing it)"
        fi
        return 0
      fi
      local why="failed to uninstall $key (exit $code"
      if [ "$STATE" = "unknown" ]; then
        why="$why, and the read-back cannot reach the package either"
      fi
      why="$why)"
      case "$code" in
        245)
          # 0x800401F5 (CO_E_APPNOTFOUND) truncated to its low byte: winget
          # found the entry, but the uninstaller it names could not be started.
          # An Add/Remove Programs key left behind by a program whose files are
          # already gone looks exactly like this. The low byte is a hint, not an
          # identification: other HRESULTs share it.
          why="$why, probably 0x800401F5 \"application not found\": the uninstaller named by the Add/Remove Programs entry is missing, so the entry is a leftover (look for it under HKLM\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall)"
          ;;
      esac
      fail "$why"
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
    remove_entry "${J_KIND[$i]}" "${J_KEY[$i]}" "${J_A[$i]}" "${J_B[$i]}" "${J_C[$i]}"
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
