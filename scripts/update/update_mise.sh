#!/usr/bin/env -S bash --noprofile
#
# Update mise tools
#
# Usage: update_mise.sh [-v|--verbose] [--filter PATTERN | PATTERN...]
#        update_mise.sh -c|--check [-u|--update] [PATTERN...]
#        update_mise.sh -b|--branches
#
#   -c, --check       Change nothing: list the tools built from a git branch
#                     (the cargo:https://... = "branch:..." ones) and say for
#                     each whether the installed build is the branch's latest
#                     commit. mise itself cannot tell: to it "branch:main" is
#                     the version, and that is installed.
#   -u, --update      With --check (which it implies): after the list, update
#                     the tools in it that are behind, as `update_mise.sh
#                     NAME...` would.
#   -b, --branches    Only the branch-built tools: check each against its
#                     branch on GitHub and rebuild the ones that are behind,
#                     then check that every mise tool is installed, shimmed
#                     and executable (reinstalling the ones that are not).
#                     Nothing else is upgraded. This is what `m` runs.
#   --publish NAME    Only the branch-built tool of exactly that name: bring it
#                     up to date and put the build on the NAS. My other
#                     machines run this over ssh on the fast one, so that each
#                     commit is compiled once (see scripts/lib/artifacts.sh).
#   -v, --verbose     Show everything mise prints, live. By default only what
#                     changed and what went wrong is shown; the rest goes to a
#                     log, whose path is printed when something fails.
#   --filter PATTERN  Only upgrade, prune and check the tools whose name contains
#                     PATTERN (case-insensitive substring). Skips the dotfiles
#                     pull and mise self-update.
#                     e.g. `update_mise.sh --filter claude` upgrades both
#                     `claude` and `npm:@anthropic-ai/claude-code`.
#                     A bare PATTERN is the same thing, and there can be
#                     several: `update_mise.sh safeclean magicfs`.

# The whole script sits inside one { ... } so that bash has read all of it before
# it runs any of it. Bash otherwise reads a script a piece at a time as it goes,
# and this one runs for many minutes: edit the file meanwhile and the running
# copy carries on from the same byte offset in the new text, which lands
# mid-line and fails with something like "line 219: prevent: command not found".
{
set -euo pipefail

source "$HOME/dotfiles/scripts/lib/ui.sh"

# mise is in ~/.local/bin (the installer firstrun uses) or ~/.cargo/bin (older
# machines). The shell rc puts both on PATH, but a shell that has not read it
# yet — the one firstrun was started from, cron — has neither.
command -v mise >/dev/null 2>&1 || export PATH="$HOME/.cargo/bin:$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH"

# Force npm to run postinstall scripts and pull platform-native optional deps
# even if ~/.npmrc disables them (e.g. corporate hardening). Without this, mise's
# npm: backend silently produces broken installs of @anthropic-ai/claude-code etc.
export npm_config_ignore_scripts=false
export npm_config_omit=

# On a corp host, keep the tools listed in apps/mise-corp.toml out of every mise
# call below. ./setup links that file into mise's config, which covers mise run
# by hand too — but setup is best-effort in a uq run, and this must not depend
# on it having worked.
source "$HOME/dotfiles/scripts/lib/host.sh"
if is_corp_host; then
  corp_blocked=$(corp_blocked_mise_tools | paste -sd, -)
  if [[ -n "$corp_blocked" ]]; then
    export MISE_DISABLE_TOOLS="$corp_blocked"
    say "$YELLOW" "Corp host" "mise will not install or upgrade: ${corp_blocked//,/, }"
  fi
fi

source "$HOME/dotfiles/scripts/lib/artifacts.sh"

MISE_DATA_DIR="${MISE_DATA_DIR:-$HOME/.local/share/mise}"
MISE_CACHE_DIR="${MISE_CACHE_DIR:-$HOME/.cache/mise}"

# Bytes used by mise's installs + cache, for the before/after report.
mise_disk_usage() {
  du -sb "$MISE_DATA_DIR" "$MISE_CACHE_DIR" 2>/dev/null | awk '{s+=$1} END {printf "%.0f\n", s}'
}

filter=""
verbose=0
check=0
branches=0
update=0
publish=""
names=() # bare words: the same as --filter, any number of them
while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose) verbose=1; shift ;;
    -c|--check) check=1; shift ;;
    -u|--update) update=1; check=1; shift ;;
    -b|--branches) branches=1; shift ;;
    --publish) publish="${2:?--publish needs a tool name}"; shift 2 ;;
    -f|--filter) filter="${2:?--filter needs a pattern}"; shift 2 ;;
    --filter=*)  filter="${1#*=}"; shift ;;
    -h|--help)   sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    -*) err "unknown argument: $1"; exit 2 ;;
    *) names+=("$1"); shift ;;
  esac
done

# --filter X and a bare X are the same thing.
[[ -z "$filter" ]] || names+=("$filter")

# mise prints a line for every tool it looks at, 120-odd on a run that changes
# nothing, and the one line that matters scrolls away among them. So unless -v
# was given its output goes to a log instead, and this script says what changed.
# Under uq the log sits with the other step logs of that run.
MISE_LOG="${UQ_LOG_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/uq}/mise-detail.log"
if [[ $verbose -eq 0 ]]; then
  mkdir -p "${MISE_LOG%/*}" 2>/dev/null && : >"$MISE_LOG" 2>/dev/null || verbose=1
fi

# The part of the log written since byte offset $1, as plain text: no escape
# sequences, progress-bar redraws split into lines, repeats dropped.
log_since() {
  tail -c +"$(($1 + 1))" "$MISE_LOG" 2>/dev/null |
    sed -e 's/\x1b\[[0-9;?]*[A-Za-z]//g' -e 's/\r/\n/g' | awk 'NF && !seen[$0]++'
}

# quietly <command...>: run a command with its output in the log, not on screen
#
# If it fails, the lines of its output that say why are printed, with the path
# of the log for the rest. QUIET_FROM is left at the offset where the command's
# output starts, for callers that want to read more out of it.
QUIET_FROM=0
quietly() {
  if [[ $verbose -eq 1 ]]; then
    "$@"
    return
  fi
  local status=0 line
  QUIET_FROM=$(stat -c %s "$MISE_LOG" 2>/dev/null || echo 0)
  printf '\n$ %s\n' "$*" >>"$MISE_LOG"
  "$@" >>"$MISE_LOG" 2>&1 || status=$?
  if [[ $status -ne 0 ]]; then
    close_step
    err "\`$*\` failed (exit $status)"
    while IFS= read -r line; do
      detail "$line" >&2
    done < <(log_since "$QUIET_FROM" | grep -E 'ERROR|✗|error(:|\[)|[Ff]ailed|not supported|No such file' | tail -n 10)
    detail "${DIM}full output: ${MISE_LOG/#$HOME/\~}$RESET" >&2
  fi
  return $status
}

# begin_step <colour> <verb> <detail> ... end_step: the step's line, with how
# long it took on the end: "Upgrading codex 0.1 → 0.2 (1m 12s)".
#
# Without -v nothing else is printed while the step runs, so the line is left
# open and the time goes on the end of it. If something does print meanwhile
# (quietly reporting a failure, -v's live output), the time goes on a line of
# its own under it.
#
# On a terminal the open line also counts up while the step runs — "Installing
# clutch 1a2b3c4 (47s)" — so a long cargo build is not a line sitting still: a
# background ticker redraws it once a second, and end_step puts the final time
# in its place.
STEP_START=0
STEP_OPEN=0
STEP_LINE=""
STEP_TICKER=""
begin_step() {
  STEP_START=$(now_us)
  if [[ $verbose -eq 1 ]]; then
    say "$@"
  else
    STEP_LINE=$(printf '%s%12s%s %s' "$1" "$2" "$RESET" "$3")
    printf '%s' "$STEP_LINE"
    STEP_OPEN=1
    if [[ -t 1 ]]; then start_ticker; fi
  fi
}
start_ticker() {
  local start=${EPOCHSECONDS:-$(date +%s)} s spid=""
  (
    trap '[[ -z "$spid" ]] || kill "$spid" 2>/dev/null; exit 0' TERM
    while kill -0 $$ 2>/dev/null; do
      sleep 1 &
      spid=$!
      wait "$spid" 2>/dev/null || break
      spid=""
      s=$((${EPOCHSECONDS:-$(date +%s)} - start))
      if ((s < 60)); then
        printf '\r%s %s(%ds)%s\e[K' "$STEP_LINE" "$DIM" "$s" "$RESET"
      else
        printf '\r%s %s(%dm %ds)%s\e[K' "$STEP_LINE" "$DIM" $((s / 60)) $((s % 60)) "$RESET"
      fi
    done
  ) &
  STEP_TICKER=$!
}
# Stop the ticker and put the step line back as it was, without a time.
stop_ticker() {
  [[ -n "$STEP_TICKER" ]] || return 0
  kill "$STEP_TICKER" 2>/dev/null || true
  wait "$STEP_TICKER" 2>/dev/null || true
  STEP_TICKER=""
  printf '\r%s\e[K' "$STEP_LINE"
}
WORK_DIR=""
ensure_work_dir() {
  [[ -n "$WORK_DIR" ]] || WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/update_mise.XXXXXX")
}
cleanup() {
  stop_ticker
  [[ -z "$WORK_DIR" ]] || rm -rf "$WORK_DIR"
}
trap 'cleanup' EXIT
end_step() {
  local took
  took=$(elapsed "$STEP_START")
  if [[ $STEP_OPEN -eq 1 ]]; then
    stop_ticker
    printf ' %s(%s)%s\n' "$DIM" "$took" "$RESET"
    STEP_OPEN=0
  else
    detail "${DIM}($took)$RESET"
  fi
}
# Close an open step line before anything else is printed.
close_step() {
  [[ $STEP_OPEN -eq 1 ]] || return 0
  stop_ticker
  printf '\n'
  STEP_OPEN=0
}

# `mise upgrade` warns twice per branch-pinned tool (the cargo:…jeffjose/* repos
# on branch:main) on every run — "something weird happened with versioning" and
# "upgrading non-version tool requests". Both are expected for a branch ref, so
# drop just those lines from stderr; every other warning still gets through.
#
# Without -v none of that is on screen anyway: prebuilt/non-cargo tools are
# upgraded together in one `mise upgrade` so mise downloads, extracts and
# reshims them in parallel (falling back to one-by-one if the batch fails so a
# single broken tool never blocks the rest). `cargo:` tools compile from source
# and already saturate the CPU, so they run one at a time, each with its own
# live ticker. Releases held back by minimum_release_age are listed below.
mise_upgrade() {
  if [[ $verbose -eq 1 ]]; then
    mise upgrade "$@" 2> >(grep -v -e 'something weird happened with versioning' \
                                 -e 'upgrading non-version tool requests' >&2)
    return
  fi

  # Tools are named the short way in both lists below: "codex", not
  # "npm:@openai/codex". Outdated checks are pure HTTP metadata lookups, so a
  # higher job count cuts cold discovery time without touching anything on disk.
  local jobs="${MISE_JOBS:-24}"
  local tool name cur new status=0 held outdated width=0 cwidth=0
  local -a fast_rows=() fast_tools=() cargo_rows=()
  local has_rust=0
  outdated=$(mise outdated --json -j "$jobs" "$@" 2>/dev/null |
    jq -r 'to_entries[] | "\(.key)\t\(.key | sub(".*[:/]"; ""))\t\(.value.current // "-")\t\(.value.latest // "?")"' 2>/dev/null || true)
  while IFS=$'\t' read -r tool name cur new; do
    [[ -n "$tool" ]] || continue
    ((${#name} > width)) && width=${#name}
    ((${#cur} > cwidth)) && cwidth=${#cur}
    if [[ "$tool" == cargo:* ]]; then
      cargo_rows+=("$tool"$'\t'"$name"$'\t'"$cur"$'\t'"$new")
    else
      fast_rows+=("$tool"$'\t'"$name"$'\t'"$cur"$'\t'"$new")
      fast_tools+=("$tool")
      [[ "$tool" != rust ]] || has_rust=1
    fi
  done <<<"$outdated"

  # The held-back releases are only in what mise prints while upgrading; a dry
  # run prints them too, for all the tools, in a fraction of a second (the
  # remote-version cache was just warmed by `mise outdated` above).
  quietly mise upgrade --dry-run -j "$jobs" "$@" || true
  local held_from=$QUIET_FROM

  local row batch_status=0
  if [[ ${#fast_rows[@]} -eq 1 ]]; then
    IFS=$'\t' read -r tool name cur new <<<"${fast_rows[0]}"
    begin_step "$GREEN" "Upgrading" "$(printf '%-*s  %-*s → %s' "$width" "$name" "$cwidth" "$cur" "$new")"
    quietly mise upgrade "$tool" || status=$?
    end_step
  elif [[ ${#fast_rows[@]} -gt 1 ]]; then
    for row in "${fast_rows[@]}"; do
      IFS=$'\t' read -r tool name cur new <<<"$row"
      say "$GREEN" "Upgrading" "$(printf '%-*s  %-*s → %s' "$width" "$name" "$cwidth" "$cur" "$new")"
    done
    begin_step "$GREEN" "Upgrading" "${#fast_tools[@]} tools in parallel"
    quietly mise upgrade "${fast_tools[@]}" || batch_status=$?
    end_step
    if [[ $batch_status -ne 0 ]]; then
      # Retry any tools that did not make it, one by one, so one broken tool
      # never takes the rest of the batch with it.
      local remaining
      remaining=$(mise outdated --json -j "$jobs" "${fast_tools[@]}" 2>/dev/null |
        jq -r 'keys[]' 2>/dev/null || true)
      if [[ -z "$remaining" ]]; then
        status=$batch_status
      else
        for row in "${fast_rows[@]}"; do
          IFS=$'\t' read -r tool name cur new <<<"$row"
          grep -qxF -- "$tool" <<<"$remaining" || continue
          begin_step "$GREEN" "Retrying" "$(printf '%-*s  %-*s → %s' "$width" "$name" "$cwidth" "$cur" "$new")"
          quietly mise upgrade "$tool" || status=$?
          end_step
        done
      fi
    fi
  fi

  # If rust was upgraded above, point rustup at it before any cargo: builds.
  if [[ $has_rust -eq 1 && ${#cargo_rows[@]} -gt 0 ]]; then
    sync_rustup_default
  fi

  for row in "${cargo_rows[@]}"; do
    IFS=$'\t' read -r tool name cur new <<<"$row"
    begin_step "$GREEN" "Upgrading" "$(printf '%-*s  %-*s → %s' "$width" "$name" "$cwidth" "$cur" "$new")"
    quietly mise upgrade "$tool" || status=$?
    end_step
  done
  [[ -n "$outdated" ]] || say "$DIM" "Fresh" "${DIM}nothing to upgrade$RESET"

  held=$(log_since "$held_from" |
    sed -nE 's/.*newer (.+) release ([^ ]+) \(.*ignored by minimum_release_age.*/\1 \2/p' |
    sed -E 's|^[^ ]*[:/]||')
  local vwidth=0
  width=0
  while read -r name new; do
    ((${#name} > width)) && width=${#name}
    ((${#new} > vwidth)) && vwidth=${#new}
  done <<<"$held"
  while read -r name new; do
    [[ -n "$name" ]] || continue
    say "$DIM" "Held back" "$(printf '%s%-*s  %-*s  (under 24h old)%s' "$DIM" "$width" "$name" "$vwidth" "$new" "$RESET")"
  done <<<"$held"
  return $status
}

# List every branch-pinned cargo git tool as "tool<TAB>install_path<TAB>branch".
list_branch_tools() {
  mise ls --current --json 2>/dev/null |
    jq -r 'to_entries[] | .key as $k | .value[]
           | select(($k | startswith("cargo:https://")) and (.version | startswith("branch:")))
           | "\($k)\t\(.install_path)\t\(.version | ltrimstr("branch:"))"' 2>/dev/null || true
}

# Probe branch tips on GitHub in parallel. Can be started ahead of
# `mise self-update` (pure git, touches nothing mise uses) so the network round
# trips overlap and are done by the time `refresh_branch_tools` reads them.
BRANCH_PROBED=0
BRANCH_PROBE_ROWS=()
BRANCH_PROBE_PIDS=()
BRANCH_PROBE_DIR=""
start_branch_probes() {
  ensure_work_dir
  BRANCH_PROBE_DIR="$WORK_DIR/branch-tips"
  rm -rf "$BRANCH_PROBE_DIR"
  mkdir -p "$BRANCH_PROBE_DIR"
  BRANCH_PROBE_ROWS=()
  BRANCH_PROBE_PIDS=()
  local tool path branch url idx=0
  while IFS=$'\t' read -r tool path branch; do
    [[ -n "$tool" ]] || continue
    if [[ $# -gt 0 ]] && ! printf '%s\n' "$@" | grep -qxF -- "$tool"; then
      continue
    fi
    BRANCH_PROBE_ROWS+=("$tool"$'\t'"$path"$'\t'"$branch")
    url=${tool#cargo:}
    (
      git ls-remote "$url" "refs/heads/$branch" 2>/dev/null | cut -f1 >"$BRANCH_PROBE_DIR/$idx"
    ) &
    BRANCH_PROBE_PIDS+=($!)
    ((idx++)) || true
  done < <(list_branch_tools)
  BRANCH_PROBED=1
}
wait_branch_probes() {
  [[ ${#BRANCH_PROBE_PIDS[@]} -gt 0 ]] || return 0
  wait "${BRANCH_PROBE_PIDS[@]}" 2>/dev/null || true
  BRANCH_PROBE_PIDS=()
}

# Rebuild the branch-pinned cargo git tools whose branch has moved.
#
# To mise, "branch:main" is the version, and it is already installed — so
# `mise upgrade` never looks at those repos again and a push to one of them
# reaches no machine. (This is not minimum_release_age: a branch ref has no
# release date, so the quarantine never applies to it.) cargo records the commit
# it built in .crates.toml; compare that to the branch tip and force a reinstall
# when they differ.
#
# A tool that is not installed yet counts as stale too, so this is also what
# installs a newly listed one — which is why it runs ahead of `mise upgrade`.
#
# Each tool mise (re)builds here also loses its copy in ~/.cargo/bin, see
# drop_dev_copy. A tool whose branch has not moved is left alone, dev copy and
# all.
#
# refresh_branch_tools [tool...]: all such tools, or only the ones named.
refresh_branch_tools() {
  local tool path branch url built tip entry name idx=0
  local -a stale=() up_to_date=()
  if [[ $BRANCH_PROBED -eq 1 && $# -eq 0 ]]; then
    wait_branch_probes
  else
    start_branch_probes "$@"
    wait_branch_probes
  fi
  BRANCH_PROBED=0

  for entry in "${BRANCH_PROBE_ROWS[@]}"; do
    IFS=$'\t' read -r tool path branch <<<"$entry"
    url=${tool#cargo:}
    built=$(grep -oE '#[0-9a-f]{40}' "$path/.crates.toml" 2>/dev/null | head -n1 | tr -d '#') || true
    tip=$(cat "$BRANCH_PROBE_DIR/$idx" 2>/dev/null || true)
    ((idx++)) || true
    if [[ -z "$tip" ]]; then
      warn "could not read $branch of $url; leaving it as is"
    elif [[ "$built" != "$tip" ]]; then
      if [[ -n "$built" ]]; then
        stale+=("$tool"$'\t'"$path"$'\t'"$branch"$'\t'"Rebuilding"$'\t'"$tip"$'\t'"${url##*/} ${built:0:7} → ${tip:0:7}")
      else
        stale+=("$tool"$'\t'"$path"$'\t'"$branch"$'\t'"Installing"$'\t'"$tip"$'\t'"${url##*/} ${tip:0:7}")
      fi
    else
      # Up to date: a dev copy older than this build is one left behind by a
      # rebuild on another day, or on this machine before mise had built it.
      drop_stale_dev_copy "$path"
      drop_old_checkouts "$url" "$path"
      name=${url##*/} name=${name%.git}
      up_to_date+=("$name"$'\t'"$tip"$'\t'"$path")
    fi
  done

  # A build from before there was a store, or from while the NAS was away:
  # check all up-to-date tools against the NAS in parallel before publishing.
  if [[ ${#up_to_date[@]} -gt 0 ]] && is_artifacts_builder && artifacts_on; then
    artifacts_platform
    ensure_work_dir
    local pub_dir="$WORK_DIR/artifacts-has"
    rm -rf "$pub_dir"
    mkdir -p "$pub_dir"
    local -a pub_pids=()
    local i=0
    for entry in "${up_to_date[@]}"; do
      IFS=$'\t' read -r name tip path <<<"$entry"
      (
        artifacts_has "$name" "$tip" || printf '1\n' >"$pub_dir/$i"
      ) &
      pub_pids+=($!)
      ((i++)) || true
    done
    wait "${pub_pids[@]}" 2>/dev/null || true
    i=0
    for entry in "${up_to_date[@]}"; do
      IFS=$'\t' read -r name tip path <<<"$entry"
      if [[ -f "$pub_dir/$i" ]]; then
        publish_build "$name" "$tip" "$path"
      fi
      ((i++)) || true
    done
  fi

  BRANCH_TOOLS_STALE=${#stale[@]}
  [[ ${#stale[@]} -gt 0 ]] || return 0
  # Make sure the before-size snapshot has finished before any install/rebuild.
  finish_disk_usage
  local verb what ok
  for entry in "${stale[@]}"; do
    IFS=$'\t' read -r tool path branch verb tip what <<<"$entry"
    ok=false
    name=${tool##*/} name=${name%.git}
    if fetch_build "$tool" "$path" "$name" "$tip" "$what"; then
      drop_dev_copy "$path"
      continue
    fi
    begin_step "$GREEN" "$verb" "$what"
    if [[ $verb == Rebuilding ]]; then
      staged_rebuild "$tool" "$path" "$branch" && ok=true
    else
      quietly mise install --force "$tool" && ok=true
    fi
    if $ok; then
      end_step
      drop_dev_copy "$path"
      drop_old_checkouts "${tool#cargo:}" "$path"
      if artifacts_on; then publish_build "$name" "$tip" "$path"; fi
    else
      end_step
      warn "building $tool failed; continuing"
    fi
  done
}

# fetch_build <tool> <mise install path> <name> <commit> <what, for the step line>
#
# Install a build another machine made. If there is none of this commit yet,
# the builder is asked to make it, when it can be reached. Fails if the tool
# has to be compiled here after all; nothing has been changed then.
fetch_build() {
  local tool=$1 path=$2 name=$3 commit=$4 what=$5 staging status=0
  artifacts_on || return 1
  if ! artifacts_has "$name" "$commit"; then
    artifacts_can_ask || return 1
    begin_step "$CYAN" "Building" "$name ${commit:0:7} on $ARTIFACTS_BUILDER"
    quietly artifacts_ask "$name" || true
    end_step
    artifacts_has "$name" "$commit" || return 1
  fi
  begin_step "$GREEN" "Fetching" "$what"
  mkdir -p "${path%/*}" && staging=$(mktemp -d "${path%/*}/.staging.XXXXXX") || status=1
  if [[ $status -eq 0 ]]; then
    quietly artifacts_fetch "$name" "$commit" "$staging" ||
      { status=1; warn "not using the shared build of $name; compiling it here"; }
    [[ $status -ne 0 ]] || swap_in "$staging" "$path" || status=1
    rm -rf "$staging"
  fi
  # What `mise install` leaves beside the install, and reshim wants to see.
  if [[ $status -eq 0 && ! -e "${path%/*}/.mise.backend.toml" ]]; then
    printf 'short = "%s"\nfull = "%s"\nexplicit_backend = true\n' "$tool" "$tool" >"${path%/*}/.mise.backend.toml"
    quietly mise reshim || true
  fi
  end_step
  return $status
}

# publish_build <name> <commit> <mise install path>
publish_build() {
  begin_step "$GREEN" "Sharing" "$1 ${2:0:7}"
  if quietly artifacts_publish "$@"; then
    end_step
  else
    end_step
    warn "could not share the build of $1; continuing"
  fi
}

# swap_in <staging dir> <mise install path>: put a finished build in place, one
# rename per file.
swap_in() {
  local staging=$1 path=$2 bin f
  mkdir -p "$path/bin" || return 1
  for bin in "$staging"/bin/*; do
    mv -f "$bin" "$path/bin/${bin##*/}" || return 1
  done
  for f in .mise-cargo-install.toml .crates2.json .crates.toml; do
    [[ ! -f "$staging/$f" ]] || mv -f "$staging/$f" "$path/$f" || return 1
  done
}

# staged_rebuild <tool> <mise install path>
#
# Rebuild an installed branch tool without taking it away while it compiles.
# `mise install --force` empties the install dir first and then builds into
# it, so for the minutes a cargo build takes the shim points at nothing and
# the tool is gone. Instead build into a staging root next to the install dir
# (same filesystem), with the options mise recorded for it, and only once that
# has succeeded rename each new binary over the old one — an atomic swap, so
# the tool is never missing, and running copies keep their old inode. The
# cargo metadata goes across too, so the next check sees the new commit.
staged_rebuild() {
  local tool=$1 path=$2 branch=${3:-} url staging f status=0
  local -a args
  url=${tool#cargo:}
  if [[ -z "$branch" ]]; then
    branch=$(mise ls --current --json 2>/dev/null |
      jq -r --arg k "$tool" '.[$k][0].version | ltrimstr("branch:")')
  fi
  args=(install --git "$url" --branch "$branch" --force)
  if [[ -f "$path/.mise-cargo-install.toml" ]]; then
    grep -qE '^locked *= *true' "$path/.mise-cargo-install.toml" && args+=(--locked)
    grep -qE '^default_features *= *false' "$path/.mise-cargo-install.toml" && args+=(--no-default-features)
    f=$(sed -nE 's/^features *= *\[(.*)\]/\1/p' "$path/.mise-cargo-install.toml" | tr -d '" ')
    [[ -n "$f" ]] && args+=(--features "$f")
  else
    args+=(--locked)
  fi
  staging=$(mktemp -d "${path%/*}/.staging.XXXXXX") || return 1
  # cargo from inside mise's environment, as the mise install would use.
  quietly env -C "$HOME" mise exec -- cargo "${args[@]}" --root "$staging" || status=$?
  if [[ $status -eq 0 ]] && compgen -G "$staging/bin/*" >/dev/null; then
    swap_in "$staging" "$path" || status=1
  else
    [[ $status -ne 0 ]] || status=1
  fi
  rm -rf "$staging"
  return $status
}

# ~/.cargo/bin sits ahead of the mise shims on PATH, so that a `cargo install
# --path .` of a tool under development wins over the copy mise built from its
# branch. The cost is that the dev copy would go on winning after the work is
# pushed and mise has built something newer. So when mise builds a tool, the
# copy of the same crate in ~/.cargo/bin goes; the next `cargo install --path .`
# puts it back.
#
# drop_dev_copy <mise install path>
drop_dev_copy() {
  local cargo_home="${CARGO_HOME:-$HOME/.cargo}" crate
  # --publish is another machine asking; what is being worked on here stays.
  [[ -z "$publish" ]] || return 0
  while read -r crate; do
    grep -q "^\"$crate " "$cargo_home/.crates.toml" 2>/dev/null || continue
    if cargo uninstall --quiet --root "$cargo_home" "$crate"; then
      say "$YELLOW" "Removed" "dev copy of $crate, in favor of mise"
    else
      warn "could not remove the dev copy of $crate from $cargo_home/bin"
    fi
  done < <(sed -nE 's/^"([^ "]+) .*/\1/p' "$1/.crates.toml" 2>/dev/null)
}

# The dev copy goes too when mise's build is up to date and the dev copy is
# older than it: work since pushed and built by mise, not work in progress.
# Only rebuilds dropped it before, so a machine where mise's build was
# already current kept running an old `cargo install` from ~/.cargo/bin (seen
# with clutch on skyfall). A dev copy newer than mise's build is kept.
#
# drop_stale_dev_copy <mise install path>
drop_stale_dev_copy() {
  local cargo_bin="${CARGO_HOME:-$HOME/.cargo}/bin" bin
  while read -r bin; do
    [[ -n "$bin" && -x "$cargo_bin/$bin" && -x "$1/bin/$bin" ]] || continue
    if [[ "$cargo_bin/$bin" -ot "$1/bin/$bin" ]]; then
      drop_dev_copy "$1"
      return
    fi
  done < <(sed -n 's/.*= \[\(.*\)\]/\1/p' "$1/.crates.toml" 2>/dev/null | tr -d '" ' | tr ',' '\n')
}

# cargo keeps a checkout of every commit it has ever built from a git repo, in
# ~/.cargo/git/checkouts/<repo>-<hash>/<short commit>, with the submodules and
# whatever a build script left in it: 61 of jot came to 31 GB. Only the one
# mise's build is of is kept. Nothing is lost with the others: cargo makes a
# checkout again, from its copy of the repo in ~/.cargo/git/db, if it needs it.
#
# The <repo>-<hash> directory is known by having the built commit in it, so
# another repo of the same name is left alone. While a cargo runs nothing is
# removed, as it could be building in one of these; the next run does it.
#
# drop_old_checkouts <repo url> <mise install path>
drop_old_checkouts() {
  local name=${1##*/} built dir old kept removed=0
  local -a stale_dirs=()
  name=${name%.git}
  built=$(grep -oE '#[0-9a-f]{40}' "$2/.crates.toml" 2>/dev/null | head -n1 | tr -d '#') || true
  [[ -n "$name" && -n "$built" ]] || return 0
  for kept in "${CARGO_HOME:-$HOME/.cargo}/git/checkouts/$name"-*/"${built:0:7}"*; do
    [[ -d "$kept" && "$built" == "${kept##*/}"* ]] || continue
    dir=${kept%/*}
    for old in "$dir"/*; do
      # Only what is named as a commit is.
      [[ -d "$old" && "$old" != "$kept" && "${old##*/}" =~ ^[0-9a-f]{7,40}$ ]] || continue
      stale_dirs+=("$old")
    done
  done
  [[ ${#stale_dirs[@]} -gt 0 ]] || return 0
  ! pgrep -x cargo >/dev/null 2>&1 || return 0
  for old in "${stale_dirs[@]}"; do
    if rm -rf -- "${old:?}"; then
      ((removed++)) || true
    else
      warn "could not remove $old"
    fi
  done
  [[ $removed -eq 0 ]] || say "$YELLOW" "Removed" "$removed old checkout$([[ $removed -eq 1 ]] || echo s) of $name"
}

# Point rustup's default toolchain at the rust mise resolved.
#
# mise's rust is a numbered rustup toolchain, picked by the RUSTUP_TOOLCHAIN the
# mise shim sets. But ~/.cargo/bin is ahead of the shims on PATH, so a plain
# `cargo` is the rustup proxy and builds with rustup's own default instead —
# "stable", which nothing here updates. That one sits at whatever `rustup
# update` last left on each machine, so the same checkout builds on one box and
# dies with "rustc 1.85.1 is not supported by the following packages" on the
# next. Making mise's toolchain the default leaves one rust, and `mise upgrade`
# already keeps it current.
sync_rustup_default() {
  local want
  command -v rustup >/dev/null 2>&1 || return 0
  want=$(mise current rust 2>/dev/null) || return 0
  [[ -n "$want" ]] || return 0
  [[ "$(rustup default 2>/dev/null)" == "$want-"* ]] && return 0
  if rustup default "$want" >/dev/null 2>&1; then
    say "$GREEN" "Switched" "rustup default to $want, the rust mise manages"
  else
    warn "could not make $want the rustup default; plain \`cargo\` may use an older rust"
  fi
}

# Is every mise tool actually there to run?
#
# mise's own word for it is not enough. Each of these has happened, with mise
# listing the tool installed and current, so that `mise upgrade` had nothing to
# do and no number of re-runs fixed it:
#
#   - an empty bin/: cargo installs of gifski, cargo-update and tzupdate sat
#     empty for weeks (or an old copy in ~/.cargo/bin answered in their place)
#   - a placeholder: npm:pnpm ships a shebang-less stub that its postinstall
#     swaps for the native binary; aube blocks postinstall, so the stub stayed
#     and pnpm died in node's ESM loader
#   - dangling links: npm: tools link into the aube store under ~/.cache, which
#     anything clearing ~/.cache takes away
#   - a lost interpreter: pipx tools start with #!<venv>/bin/python, a link to a
#     python that `mise prune` can remove
#   - no shim: what `m` exists to fix
#
# So each command in each tool's bin paths is looked at: it must resolve, be a
# binary or a #! script whose interpreter exists, and have a shim. Nothing is
# run -- 150-odd commands, some of which would do something when started with
# no arguments, or with --version.
#
# A tool with a problem is reinstalled (forced: to mise it is installed
# already), then the shims are rebuilt and the tool looked at again.
#
# check_mise_tools [tool...]: all tools, or only the ones named.
check_mise_tools() {
  local line tool why
  local -a broken=() again=()

  scan_mise_tools "$@"
  if [[ ${#SCAN_PROBLEMS[@]} -eq 0 ]]; then
    local cmds="$SCAN_COMMANDS commands" tools="$SCAN_TOOLS tools"
    [[ $SCAN_COMMANDS -ne 1 ]] || cmds="1 command"
    [[ $SCAN_TOOLS -ne 1 ]] || tools="1 tool"
    say "$DIM" "Healthy" "${DIM}$cmds from $tools: all installed, shimmed and executable$RESET"
    return 0
  fi

  while IFS= read -r line; do
    IFS=$'\t' read -r tool why <<<"$line"
    say "$YELLOW" "Broken" "${tool##*[:/]} ${DIM}($why)$RESET"
    # A missing shim is fixed by the reshim below; anything else is the tool.
    [[ "$why" == *": no shim" ]] || broken+=("$tool")
  done < <(grouped_problems)
  mapfile -t broken < <(printf '%s\n' "${broken[@]}" | awk 'NF && !seen[$0]++')
  mapfile -t again < <(printf '%s\n' "${SCAN_PROBLEMS[@]}" | cut -f1 | awk '!seen[$0]++')

  for tool in "${broken[@]}"; do
    say "$YELLOW" "Repairing" "${tool##*[:/]}: reinstalling"
    quietly mise install --yes --force "$tool" || true
  done
  say "$YELLOW" "Repairing" "rebuilding the shims"
  quietly mise reshim || true
  hash -r

  scan_mise_tools "${again[@]}"
  if [[ ${#SCAN_PROBLEMS[@]} -eq 0 ]]; then
    say "$GREEN" "Repaired" "${again[*]##*[:/]}"
    return 0
  fi

  # Still broken after the reshim: reinstall it, whatever the reason. A
  # missing shim is not always the reshim's to fix -- seen on skyfall, where
  # cargo:names had its binary but no backend marker (.mise.backend[.toml])
  # in its install dir, so `mise reshim`, even --force, never made it a
  # shim. A forced install writes the marker. (Installs from older mise
  # versions lack it; once every machine has been through here this is
  # rarely reached, but it costs nothing when it is not.)
  mapfile -t again < <(printf '%s\n' "${SCAN_PROBLEMS[@]}" | cut -f1 | awk '!seen[$0]++')
  for tool in "${again[@]}"; do
    say "$YELLOW" "Repairing" "${tool##*[:/]}: still broken, reinstalling"
    quietly mise install --yes --force "$tool" || true
  done
  quietly mise reshim || true
  hash -r
  scan_mise_tools "${again[@]}"
  if [[ ${#SCAN_PROBLEMS[@]} -eq 0 ]]; then
    say "$GREEN" "Repaired" "${again[*]##*[:/]}"
    return 0
  fi
  while IFS= read -r line; do
    IFS=$'\t' read -r tool why <<<"$line"
    err "${tool##*[:/]} is still broken ($why)"
  done < <(grouped_problems)
  detail "${DIM}full output: ${MISE_LOG/#$HOME/\~}$RESET" >&2
  return 1
}

# SCAN_PROBLEMS with the commands of one tool that are wrong in the same way on
# one line: "pnpm<TAB>pn, pnpm, pnpx: no shim", not three.
grouped_problems() {
  [[ ${#SCAN_PROBLEMS[@]} -gt 0 ]] || return 0
  printf '%s\n' "${SCAN_PROBLEMS[@]}" | awk -F'\t' '
    {
      name = ""; why = $2
      if (match($2, /^[^ ]+: /)) { name = substr($2, 1, RLENGTH - 2); why = substr($2, RLENGTH + 1) }
      key = $1 "\t" why
      if (!(key in names)) { order[++n] = key; names[key] = name }
      else if (name != "") names[key] = names[key] ", " name
    }
    END {
      for (i = 1; i <= n; i++) {
        split(order[i], k, "\t")
        print k[1] "\t" (names[order[i]] != "" ? names[order[i]] ": " : "") k[2]
      }
    }'
}

# scan_mise_tools [tool...]: look at all tools, or only the ones named. Leaves
# "tool<TAB>what is wrong" lines in SCAN_PROBLEMS, and how many commands and
# tools it looked at in SCAN_COMMANDS and SCAN_TOOLS.
SCAN_PROBLEMS=()
SCAN_COMMANDS=0
SCAN_TOOLS=0
scan_mise_tools() {
  local installs="$MISE_DATA_DIR/installs" shims="$MISE_DATA_DIR/shims"
  SCAN_PROBLEMS=()
  SCAN_COMMANDS=0
  SCAN_TOOLS=0

  local ls_json bin_paths
  ls_json=$(mise ls --current --json 2>/dev/null || true)
  [[ -n "$ls_json" ]] || return 0
  if [[ $# -gt 0 ]]; then
    bin_paths=$(mise bin-paths "$@" 2>/dev/null || true)
  else
    bin_paths=$(mise bin-paths 2>/dev/null || true)
  fi

  # Use the system Python (never mise's python shim, which may be what is
  # broken) to check every executable and shim in one process instead of
  # spawning mise + head/od/tr hundreds of times.
  if [[ -x /usr/bin/python3 ]]; then
    local line kind c t
    while IFS= read -r line; do
      if [[ "$line" == COUNTS$'\t'* ]]; then
        IFS=$'\t' read -r kind c t <<<"$line"
        SCAN_COMMANDS=$c
        SCAN_TOOLS=$t
      elif [[ -n "$line" ]]; then
        SCAN_PROBLEMS+=("$line")
      fi
    done < <(/usr/bin/python3 -c '
import json, os, shutil, sys

installs, shims, home, raw_bin_paths = sys.argv[1:5]
wanted = set(sys.argv[5:])
data = json.loads(sys.stdin.read() or "{}")

installs_prefix = installs.rstrip("/") + "/"
bin_dirs = [d for d in raw_bin_paths.splitlines() if d.startswith(installs_prefix)]

MAGIC_BINS = (b"\x7fELF", b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe")

def short_home(p):
    return "~" + p[len(home):] if home and p.startswith(home) else p

def exec_problem(path):
    if not os.path.exists(path):
        try:
            target = os.readlink(path)
        except OSError:
            target = ""
        return f"dangling link to {target}"
    try:
        if os.path.getsize(path) == 0:
            return "empty file"
        with open(path, "rb") as fp:
            head = fp.readline(4096)
    except OSError:
        return "neither a binary nor a #! script"
    if head[:4] in MAGIC_BINS:
        return ""
    if not head.startswith(b"#!"):
        return "neither a binary nor a #! script"
    line = head[2:].rstrip(b"\r\n").decode("latin-1")
    words = line.split()
    cmd = words[0] if words else ""
    if cmd.endswith("/env"):
        i = 1
        while i < len(words) and (words[i].startswith("-") or "=" in words[i]):
            i += 1
        cmd = words[i] if i < len(words) else ""
        if not cmd or shutil.which(cmd) is None:
            return f"its interpreter, {cmd}, is not on PATH"
    elif not (cmd and os.path.isfile(cmd) and os.access(cmd, os.X_OK)):
        return f"its interpreter, {short_home(cmd)}, is gone"
    return ""

commands = 0
tools = 0
problems = []

for tool, entries in data.items():
    if wanted and tool not in wanted:
        continue
    for entry in entries:
        installed = entry.get("installed") is True
        path = (entry.get("install_path") or "").rstrip("/")
        if not installed:
            problems.append(f"{tool}\tnot installed")
            continue
        parent = os.path.dirname(path)
        parent_prefix = parent + "/"
        matched_dirs = [d for d in bin_dirs if d == parent or d.startswith(parent_prefix)]
        if not matched_dirs:
            continue
        tools += 1
        found = False
        for d in matched_dirs:
            try:
                names = sorted(os.listdir(d))
            except OSError:
                continue
            for name in names:
                if name.startswith("."):
                    continue
                f = os.path.join(d, name)
                if not (os.path.islink(f) or (os.path.isfile(f) and os.access(f, os.X_OK))):
                    continue
                found = True
                commands += 1
                why = exec_problem(f)
                if not os.path.exists(os.path.join(shims, name)):
                    why = why or "no shim"
                if why:
                    problems.append(f"{tool}\t{name}: {why}")
        if not found:
            problems.append(f"{tool}\tno commands in {short_home(path)}")

print(f"COUNTS\t{commands}\t{tools}")
for p in problems:
    print(p)
' "$installs" "$shims" "$HOME" "$bin_paths" "$@" <<<"$ls_json")
    return 0
  fi

  local tool installed path parent dir file name why mine found
  local -a all_bin_dirs=()
  while IFS= read -r dir; do
    [[ "$dir" == "$installs"/* ]] || continue
    all_bin_dirs+=("$dir")
  done <<<"$bin_paths"

  while IFS=$'\t' read -r tool installed path; do
    if [[ $# -gt 0 ]] && ! printf '%s\n' "$@" | grep -qxF -- "$tool"; then
      continue
    fi
    if [[ "$installed" != true ]]; then
      SCAN_PROBLEMS+=("$tool"$'\t'"not installed")
      continue
    fi
    parent=${path%/*}
    mine=0 found=0
    for dir in "${all_bin_dirs[@]}"; do
      [[ "$dir" == "$parent" || "$dir" == "$parent"/* ]] || continue
      mine=1
      for file in "$dir"/*; do
        [[ -L "$file" || (-f "$file" && -x "$file") ]] || continue
        found=1
        ((SCAN_COMMANDS++)) || true
        name=${file##*/}
        why=$(exec_problem "$file")
        [[ -e "$shims/$name" ]] || why=${why:-"no shim"}
        [[ -z "$why" ]] || SCAN_PROBLEMS+=("$tool"$'\t'"$name: $why")
      done
    done
    ((mine)) || continue
    ((SCAN_TOOLS++)) || true
    ((found)) || SCAN_PROBLEMS+=("$tool"$'\t'"no commands in ${path/#$HOME/\~}")
  done < <(jq -r 'to_entries[] | .key as $k | .value[] | "\($k)\t\(.installed)\t\(.install_path)"' <<<"$ls_json" 2>/dev/null || true)
}

# exec_problem <file>: why <file> could not be run, or nothing if it could.
exec_problem() {
  local file=$1 magic line cmd i
  local -a words
  if [[ ! -e "$file" ]]; then
    echo "dangling link to $(readlink "$file")"
    return
  fi
  [[ -s "$file" ]] || { echo "empty file"; return; }
  magic=$(head -c 4 "$file" | od -An -tx1 | tr -d ' \n')
  case $magic in
    7f454c46 | cffaedfe | cefaedfe | cafebabe) return ;; # ELF, Mach-O
    2321*) ;;                                           # #!
    *) echo "neither a binary nor a #! script"; return ;;
  esac
  IFS= read -r line <"$file" || true
  read -ra words <<<"${line#\#!}"
  cmd=${words[0]:-}
  if [[ "$cmd" == */env ]]; then
    # #!/usr/bin/env [-S] [VAR=value...] command: the command is on PATH.
    for ((i = 1; i < ${#words[@]}; i++)); do
      [[ "${words[i]}" == -* || "${words[i]}" == *=* ]] || break
    done
    cmd=${words[i]:-}
    command -v "$cmd" >/dev/null 2>&1 || echo "its interpreter, $cmd, is not on PATH"
  elif [[ ! -x "$cmd" ]]; then
    echo "its interpreter, ${cmd/#$HOME/\~}, is gone"
  fi
}

size_before=""
SIZE_BEFORE_PID=""
SIZE_BEFORE_FILE=""
start_disk_usage() {
  ensure_work_dir
  SIZE_BEFORE_FILE="$WORK_DIR/size_before"
  mise_disk_usage >"$SIZE_BEFORE_FILE" &
  SIZE_BEFORE_PID=$!
}
finish_disk_usage() {
  [[ -n "$SIZE_BEFORE_PID" ]] || return 0
  wait "$SIZE_BEFORE_PID" 2>/dev/null || true
  size_before=$(cat "$SIZE_BEFORE_FILE" 2>/dev/null || echo 0)
  SIZE_BEFORE_PID=""
}

report_disk_usage() {
  finish_disk_usage
  [[ -n "$size_before" ]] || size_before=$(mise_disk_usage)
  local size_after
  size_after=$(mise_disk_usage)
  say "$GREEN" "Disk" "mise $(numfmt --to=iec "$size_before") → $(numfmt --to=iec "$size_after") \
$DIM(saved $(numfmt --to=iec -- $((size_before - size_after))))$RESET"
}

# One tool that will not build must not take the rest of the run with it: the
# upgrade is allowed to fail, everything after it still runs, and the failure is
# reported (and the exit status set) at the end.
upgrade_ok=true

# --check: where each branch-built tool stands, without touching anything.
#
# Same comparison as refresh_branch_tools: the commit cargo recorded in
# .crates.toml against the tip of the branch. It also says when the copy that
# actually runs is not mise's — a `cargo install --path .` build in ~/.cargo/bin
# is ahead of the shims on PATH, and that one is whatever was in the working
# tree when it was built.
branch_status() {
  local tool path branch url name built tip bin note behind=0 idx=0
  local -a rows=() matched_rows=() pids=()
  ensure_work_dir
  local tip_dir="$WORK_DIR/check-tips"
  rm -rf "$tip_dir"
  mkdir -p "$tip_dir"

  while IFS=$'\t' read -r tool path branch; do
    [[ -n "$tool" ]] || continue
    url=${tool#cargo:}
    name=${url##*/}
    if [[ ${#names[@]} -gt 0 ]]; then
      grep -qiF -f <(printf '%s\n' "${names[@]}") <<<"$name" || continue
    fi
    matched_rows+=("$tool"$'\t'"$path"$'\t'"$branch")
    (
      git ls-remote "$url" "refs/heads/$branch" 2>/dev/null | cut -f1 >"$tip_dir/$idx"
    ) &
    pids+=($!)
    ((idx++)) || true
  done < <(list_branch_tools)

  [[ ${#pids[@]} -eq 0 ]] || wait "${pids[@]}" 2>/dev/null || true

  local entry
  idx=0
  for entry in "${matched_rows[@]}"; do
    IFS=$'\t' read -r tool path branch <<<"$entry"
    url=${tool#cargo:}
    name=${url##*/}
    built=$(grep -oE '#[0-9a-f]{40}' "$path/.crates.toml" 2>/dev/null | head -n1 | tr -d '#') || true
    tip=$(cat "$tip_dir/$idx" 2>/dev/null || true)
    ((idx++)) || true
    note=""
    while read -r bin; do
      [[ -n "$bin" && -x "${CARGO_HOME:-$HOME/.cargo}/bin/$bin" ]] && note="  ${YELLOW}but ~/.cargo/bin/$bin (a dev build) is what runs$RESET"
    done < <(sed -n 's/.*= \[\(.*\)\]/\1/p' "$path/.crates.toml" 2>/dev/null | tr -d '" ' | tr ',' '\n')
    if [[ -z "$tip" ]]; then
      rows+=("$YELLOW"$'\x1f'"Unknown"$'\x1f'"$name"$'\x1f'"${built:0:7}"$'\x1f'"could not read $branch of $url")
    elif [[ -z "$built" ]]; then
      rows+=("$RED"$'\x1f'"Not built"$'\x1f'"$name"$'\x1f'"-"$'\x1f'"$branch is at ${tip:0:7}")
      BEHIND_TOOLS+=("$tool")
      ((behind++)) || true
    elif [[ "$built" == "$tip" ]]; then
      rows+=("$GREEN"$'\x1f'"Latest"$'\x1f'"$name"$'\x1f'"${built:0:7}"$'\x1f'"${DIM}the tip of $branch$RESET$note")
    else
      rows+=("$YELLOW"$'\x1f'"Behind"$'\x1f'"$name"$'\x1f'"${built:0:7}"$'\x1f'"$branch is at ${tip:0:7}$note")
      BEHIND_TOOLS+=("$tool")
      ((behind++)) || true
    fi
  done

  if [[ ${#rows[@]} -eq 0 ]]; then
    say "$DIM" "Checked" "${DIM}no branch-built tools${names[*]:+ matching ${names[*]}}$RESET"
    return 0
  fi
  local width=0 row colour verb state
  for row in "${rows[@]}"; do
    IFS=$'\x1f' read -r colour verb name built state <<<"$row"
    ((${#name} > width)) && width=${#name}
  done
  for row in "${rows[@]}"; do
    IFS=$'\x1f' read -r colour verb name built state <<<"$row"
    say "$colour" "$verb" "$(printf '%-*s  %-7s  %s' "$width" "$name" "$built" "$state")"
  done
  [[ $behind -eq 0 || $update -eq 1 ]] ||
    detail "${DIM}bring them up to date with: mc --update   (or just some: up NAME...)$RESET"
}

# The tools to update, when it is not all of them: the ones the patterns match,
# or with --check --update the ones branch_status found behind.
tools=()
BEHIND_TOOLS=()

if [[ $check -eq 1 ]]; then
  branch_status
  [[ $update -eq 1 && ${#BEHIND_TOOLS[@]} -gt 0 ]] || exit 0
  tools=("${BEHIND_TOOLS[@]}")
fi

if [[ -n "$publish" ]]; then
  artifacts_on || { err "$ARTIFACTS_DIR is not there"; exit 1; }
  mapfile -t tools < <(mise ls --current --json 2>/dev/null | jq -r 'keys[]' |
    awk -v name="$publish" '/^cargo:https:/ { n = $0; sub(/.*\//, "", n); sub(/\.git$/, "", n); if (n == name) print }')
  [[ ${#tools[@]} -gt 0 ]] || { err "no branch-built tool is called $publish"; exit 1; }
  sync_rustup_default
  refresh_branch_tools "${tools[@]}"
  exit 0
fi

if [[ $branches -eq 1 ]]; then
  say "$CYAN" "Checking" "branch-built tools against GitHub"
  BRANCH_TOOLS_STALE=0
  sync_rustup_default
  refresh_branch_tools
  [[ $BRANCH_TOOLS_STALE -gt 0 ]] || say "$DIM" "Fresh" "${DIM}all at their branch's latest commit$RESET"
  quietly mise reshim || true
  check_mise_tools || exit 1
  exit 0
fi

if [[ $check -eq 0 && ${#names[@]} -gt 0 ]]; then
  all_tools=$(mise ls --current | awk '{print $1}' | sort -u)
  unmatched=()
  for name in "${names[@]}"; do
    grep -qiF -- "$name" <<<"$all_tools" || unmatched+=("$name")
  done
  # All the names are checked before any work starts: a typo in the third one
  # should not be found out after the first two have been rebuilt.
  if [[ ${#unmatched[@]} -gt 0 ]]; then
    err "no mise tools match: ${unmatched[*]}"
    exit 1
  fi
  mapfile -t tools < <(grep -iF -f <(printf '%s\n' "${names[@]}") <<<"$all_tools")
fi

if [[ ${#tools[@]} -gt 0 ]]; then
  start_disk_usage
  say "$CYAN" "Upgrading" "${tools[*]}"
  sync_rustup_default
  refresh_branch_tools "${tools[@]}"
  finish_disk_usage
  mise_upgrade "${tools[@]}" || upgrade_ok=false
  sync_rustup_default
  quietly mise prune --yes "${tools[@]}" || warn "mise prune failed; continuing"

  if printf '%s\n' "${tools[@]}" | grep -q '^npm:'; then
    "$HOME/dotfiles/scripts/install/fix-mise-npm-installs.sh"
  fi
  check_mise_tools "${tools[@]}" || upgrade_ok=false

  report_disk_usage
  if ! $upgrade_ok; then
    err "mise upgrade failed for at least one tool, see above"
    exit 1
  fi
  exit 0
fi

# Snapshot disk usage in the background while dotfiles pull runs.
start_disk_usage

# Update dotfiles first (best-effort — don't abort the mise update if this
# fails, e.g. offline, merge conflict, or detached HEAD). Run in a subshell so
# a failed `cd`/`git pull` can't strand us in the wrong directory.
# uq has just done this itself (it sets UQ_LOG_DIR); only a run on its own pulls.
if [[ -z "${UQ_LOG_DIR:-}" ]]; then
  say "$CYAN" "Updating" "dotfiles"
  if ! pull_dotfiles; then
    warn "dotfiles update failed; continuing with mise update"
  fi
fi
finish_disk_usage

# Start probing GitHub for branch-pinned tools in the background while mise
# updates itself: pure git ls-remote calls that do not touch mise at all.
start_branch_probes

mise_was=$(mise --version 2>/dev/null | awk 'NR==1 {print $1}')
begin_step "$CYAN" "Updating" "mise itself"
quietly mise self-update --yes || true
end_step
mise_now=$(mise --version 2>/dev/null | awk 'NR==1 {print $1}')
[[ "$mise_was" == "$mise_now" ]] || say "$GREEN" "Updated" "mise $mise_was → $mise_now"

# Before anything is compiled, not only after the upgrade: the branch rebuilds
# and a cargo: tool new in the config both build with rustup's default, and a
# box whose default is an old "stable" fails them all ("rustc 1.85.0 is not
# supported") even though mise's rust is current.
sync_rustup_default

say "$CYAN" "Checking" "branch-pinned tools for new commits"
refresh_branch_tools

say "$CYAN" "Checking" "mise tools for new versions"
# A tool that was added to the config since the last run (or that moved to
# another backend, which to mise is a new tool) is not an upgrade, so `mise
# upgrade` leaves it uninstalled.
install_missing() {
  local -a missing=()
  mapfile -t missing < <(mise ls --current --missing 2>/dev/null | awk '{print $1}')
  [ ${#missing[@]} -gt 0 ] || return 0
  local status=0
  begin_step "$GREEN" "Installing" "$(printf '%s ' "${missing[@]##*[:/]}")${DIM}(new in the config)$RESET"
  quietly mise install --yes || status=$?
  end_step
  return $status
}
install_missing || upgrade_ok=false

mise_upgrade || upgrade_ok=false
sync_rustup_default
# mise upgrade --bump  # Commented out to prevent auto-updating config.toml versions

# `mise upgrade` installs new versions alongside the old ones and never removes
# them, so installs/ grows without bound. Prune every version no tracked config
# still resolves to (mise reinstalls on demand if a project needs one again).
begin_step "$CYAN" "Pruning" "unused tool versions"
prune_ok=true
quietly mise prune --yes || prune_ok=false
end_step
$prune_ok || warn "mise prune failed; continuing"

# Self-heal npm: tools whose aube store under ~/.cache was cleared.
"$HOME/dotfiles/scripts/install/fix-mise-npm-installs.sh"

# Last, so that it sees what the upgrade, the prune and the npm repair left.
check_mise_tools || upgrade_ok=false

report_disk_usage

if ! $upgrade_ok; then
  err "mise upgrade failed for at least one tool, see above"
  exit 1
fi

exit 0
}
