# Share the branch-built cargo tools between my machines, so that each commit
# is compiled once.
#
# The builds are on the NAS, one file per commit:
#
#   /mnt/matterhorn/artifacts/bin/<os>-<arch>/<tool>/<commit>.tar.gz
#
# each holding what mise has in the tool's install dir: bin/ and cargo's and
# mise's notes on the build. update_mise.sh takes a build from there if it has
# the commit it wants. If not, it asks the builder (the fast machine) over ssh
# to build and publish it, and only compiles here if that did not work either.
#
# None of this is needed for an update. Without the mount (corp hosts, a laptop
# away from home, the NAS down) every function here fails quickly and
# update_mise.sh compiles the tool itself.
#
# The builder should be the machine with the oldest glibc: a binary runs on the
# glibc it was linked with and newer ones, not older. A build that does not run
# on this machine is turned down by artifacts_fetch.
#
# Source after host.sh. ARTIFACTS_DIR and ARTIFACTS_BUILDER can be set from
# outside; ARTIFACTS_DIR= turns sharing off.

ARTIFACTS_DIR="${ARTIFACTS_DIR-/mnt/matterhorn/artifacts}"
ARTIFACTS_BUILDER="${ARTIFACTS_BUILDER-woodwind}"
# Its wired address, not its name: the name can resolve to its wifi, which has
# been slow enough for ssh to hang.
ARTIFACTS_BUILDER_SSH="${ARTIFACTS_BUILDER_SSH-192.168.3.134}"
ARTIFACTS_KEEP=5 # builds kept per tool

# artifacts_on: is the store there? Asked once per run. The mount is a soft
# automount, and a look inside it is what mounts it; the timeout is for a NAS
# that has gone away.
ARTIFACTS_STATE=""
artifacts_on() {
  if [[ -z "$ARTIFACTS_STATE" ]]; then
    ARTIFACTS_STATE=off
    if [[ -n "$ARTIFACTS_DIR" ]] && ! is_corp_host &&
      timeout -k 1 8 ls "$ARTIFACTS_DIR/bin" >/dev/null 2>&1; then
      ARTIFACTS_STATE=on
    fi
  fi
  [[ $ARTIFACTS_STATE == on ]]
}

ARTIFACTS_HOST_SHORT=""
is_artifacts_builder() {
  [[ -n "$ARTIFACTS_HOST_SHORT" ]] || ARTIFACTS_HOST_SHORT=$(hostname -s 2>/dev/null || true)
  [[ "$ARTIFACTS_HOST_SHORT" == "$ARTIFACTS_BUILDER" ]]
}

# artifacts_tool_dir <tool name>
ARTIFACTS_PLATFORM=""
artifacts_platform() {
  if [[ -z "$ARTIFACTS_PLATFORM" ]]; then
    local os
    os=$(uname -s)
    ARTIFACTS_PLATFORM="${os,,}-$(uname -m)"
  fi
}
artifacts_tool_dir() {
  artifacts_platform
  printf '%s/bin/%s/%s' "$ARTIFACTS_DIR" "$ARTIFACTS_PLATFORM" "$1"
}

# artifacts_has <tool name> <commit>
#
# Lists the directories rather than testing for the file: NFS remembers for up
# to a minute that a file was not there, but opening a directory asks the
# server again, and this is called right after the builder has published.
# The server only answers "changed" because artifacts_publish touches the
# directory; mergerfs does not move its mtime on its own.
artifacts_has() {
  local dir
  artifacts_on || return 1
  dir=$(artifacts_tool_dir "$1")
  timeout -k 1 10 ls "${dir%/*}" >/dev/null 2>&1 || return 1
  timeout -k 1 10 ls "$dir" 2>/dev/null | grep -qxF "$2.tar.gz"
}

# artifacts_fetch <tool name> <commit> <empty dir>: unpack that build into the
# directory. Fails, for the caller to compile it instead, if the file is
# damaged, is of another commit, or has a binary this machine cannot run.
artifacts_fetch() {
  local name=$1 commit=$2 into=$3 bin libs
  artifacts_has "$name" "$commit" || return 1
  # gzip's checksum is what notices a damaged or cut-off file.
  timeout -k 1 120 cat "$(artifacts_tool_dir "$name")/$commit.tar.gz" | tar -xzf - -C "$into" ||
    { echo "ERROR: the shared build of $name is damaged"; return 1; }
  grep -qF "#$commit" "$into/.crates.toml" || return 1
  compgen -G "$into/bin/*" >/dev/null || return 1
  for bin in "$into"/bin/*; do
    # ldd says "not found" both for a library that is missing and for a glibc
    # that is too old. It exits non-zero for a static binary, which is fine.
    libs=$(ldd "$bin" 2>&1) || true
    if [[ "$libs" == *"not found"* ]]; then
      echo "ERROR: the shared build of $name does not run here: $(grep -m1 'not found' <<<"$libs")"
      return 1
    fi
  done
}

# artifacts_publish <tool name> <commit> <mise install path>
#
# Written under another name and renamed, so no one reads half a file.
artifacts_publish() {
  local name=$1 commit=$2 path=$3 dir tmp f old status=0
  local -a files=(bin)
  artifacts_on || return 1
  grep -qF "#$commit" "$path/.crates.toml" 2>/dev/null || return 1
  for f in .crates.toml .crates2.json .mise-cargo-install.toml; do
    [[ ! -f "$path/$f" ]] || files+=("$f")
  done
  dir=$(artifacts_tool_dir "$name")
  timeout -k 1 10 mkdir -p "$dir" || return 1
  tmp="$dir/.$commit.$(hostname -s).$$"
  timeout -k 1 180 tar -czf "$tmp" -C "$path" "${files[@]}" &&
    timeout -k 1 10 mv -f "$tmp" "$dir/$commit.tar.gz" || status=1
  if [[ $status -ne 0 ]]; then
    timeout -k 1 10 rm -f "$tmp"
    return 1
  fi
  while IFS= read -r old; do
    timeout -k 1 10 rm -f -- "$dir/$old"
  done < <(timeout -k 1 10 ls -t "$dir" | grep -E '^[0-9a-f]{40}\.tar\.gz$' | tail -n +$((ARTIFACTS_KEEP + 1)))
  # The NAS serves this from mergerfs, where adding or removing a file leaves
  # the directory's mtime/ctime as they were. That is what other NFS clients
  # check to see that their cached listing is stale, so without this they go
  # on listing the old builds for as long as they like: skyfall asked woodwind
  # for jot 0c6ab8a, woodwind had it published already, and skyfall still did
  # not see it and compiled it itself (2026-12-16).
  timeout -k 1 10 touch "$dir" "${dir%/*}" || true
  return 0
}

# artifacts_can_ask: is there a builder other than this machine that answers?
# Asked once per run.
ARTIFACTS_BUILDER_STATE=""
ARTIFACTS_SSH=(ssh -n -o BatchMode=yes -o ConnectTimeout=3
  -o ServerAliveInterval=10 -o ServerAliveCountMax=3)
artifacts_can_ask() {
  if [[ -z "$ARTIFACTS_BUILDER_STATE" ]]; then
    ARTIFACTS_BUILDER_STATE=off
    # ConnectTimeout does not cover a connection that stalls once it is made.
    if [[ -n "$ARTIFACTS_BUILDER_SSH" ]] && ! is_artifacts_builder && artifacts_on &&
      timeout -k 1 8 "${ARTIFACTS_SSH[@]}" "$ARTIFACTS_BUILDER_SSH" true >/dev/null 2>&1; then
      ARTIFACTS_BUILDER_STATE=on
    fi
  fi
  [[ $ARTIFACTS_BUILDER_STATE == on ]]
}

# artifacts_ask <tool name>: have the builder build the tip of the tool's
# branch and publish it. Takes as long as the build does.
artifacts_ask() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  "${ARTIFACTS_SSH[@]}" "$ARTIFACTS_BUILDER_SSH" "dotfiles/scripts/update/update_mise.sh --publish $1"
}
