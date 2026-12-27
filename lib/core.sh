#!/usr/bin/env bash
#
# core.sh — waspflow shared engine. Sourced by the CLI and every provider
# adapter. Owns: paths, lane-state store, logging, small utilities, and the
# provider-adapter dispatch contract. NO provider-specific logic lives here.
#
# Portability contract (so this moves to another machine/user as a config swap,
# never a rewrite):
#   - No hardcoded repo paths. The tool runs from ANY cwd.
#   - State lives under $WASPFLOW_HOME (default ~/.local/state/waspflow).
#   - Anything machine-specific (the Codex backend health URL, session dirs)
#     is a variable with an env override, defined here, used by adapters.

set -euo pipefail

# ---- locate ourselves -------------------------------------------------------
# WASPFLOW_LIB is the dir holding this file; WASPFLOW_ROOT is the repo root.
WASPFLOW_LIB="${WASPFLOW_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
WASPFLOW_ROOT="${WASPFLOW_ROOT:-$(cd "$WASPFLOW_LIB/.." && pwd)}"

# Every effort token any supported provider has ever accepted. This is the
# SYNTACTIC gate only — "is this a plausible effort word at all" — so a new
# provider level does not have to be added in four places to stop being a parse
# error. What a given provider/model actually accepts is the per-provider
# whitelist below (capabilities-derived) plus the provider's own hard-fail.
#
# `ultra` is Codex-only, verified live 2026-09-05 against gpt-5.6-terra:
# `-c model_reasoning_effort=ultra` completed a turn, while a bogus value on the
# same command returned HTTP 400 — so the level is honored, not silently ignored.
# `codex debug models` lists it for gpt-6-astra, gpt-5.6-sol and gpt-5.6-terra.
# Claude's CLI help advertises only low/medium/high/xhigh/max, so it is NOT
# universal — the per-provider whitelist stays the real gate.
WASPFLOW_EFFORT_TOKENS="none|minimal|low|medium|high|xhigh|max|ultra"

# Generated effort unions from a capabilities catalog (optional; adapters hard-fail themselves).
if [[ -f "$WASPFLOW_LIB/generated/effort-whitelists.sh" ]]; then
  # shellcheck source=/dev/null
  source "$WASPFLOW_LIB/generated/effort-whitelists.sh"
fi

# ---- state home -------------------------------------------------------------
# All lane state (one dir per lane) lives here. Survives across the orchestrating
# session's own compaction/restart — that's the whole point.
WASPFLOW_HOME="${WASPFLOW_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/waspflow}"
WASPFLOW_LANES_DIR="$WASPFLOW_HOME/lanes"
WASPFLOW_LOCKS_DIR="$WASPFLOW_HOME/locks"

# ---- machine-specific knobs (env-overridable) -------------------------------
# If Codex is configured to route its model calls through a local proxy, set this
# to that proxy's health URL; the codex adapter preflights it before spawning a
# Codex lane, since a turn never completes if the proxy is down. Leave EMPTY
# (the default) when Codex reaches its model directly — then no preflight runs.
# Example: export WASPFLOW_CODEX_BACKEND_HEALTH_URL=http://127.0.0.1:8787/health
WASPFLOW_CODEX_BACKEND_HEALTH_URL="${WASPFLOW_CODEX_BACKEND_HEALTH_URL:-}"

# tmux session that holds all waspflow windows. Keeping them in one named
# session makes list/attach/reap predictable and avoids polluting the user's
# default session.
WASPFLOW_TMUX_SESSION="${WASPFLOW_TMUX_SESSION:-waspflow}"

# Select a private tmux server without changing the user's ambient tmux setup.
# Set WASPFLOW_TMUX_SOCKET to the name passed to `tmux -L` (for example,
# `wf-test-$$`). Every waspflow tmux operation then uses that server.
WASPFLOW_TMUX_SOCKET="${WASPFLOW_TMUX_SOCKET:-}"
if [[ -n "$WASPFLOW_TMUX_SOCKET" ]]; then
  tmux() { command tmux -L "$WASPFLOW_TMUX_SOCKET" "$@"; }
fi

# Limit retained history for future waspflow windows without changing the tmux
# server or any other session. Unset, empty, and 0 all remove this session's
# override so tmux's inherited setting applies (effectively "unlimited" — tmux
# has no unlimited value, and a literal 0 would mean NO scrollback).
#
# A fresh owned lane window gets a 100000-line cap unless an operator explicitly
# asks to inherit (empty or 0) or supplies another cap. This cannot shrink an
# existing pane or any unrelated session.
if [[ ${WASPFLOW_TMUX_HISTORY_LIMIT+x} ]]; then
  WASPFLOW_TMUX_HISTORY_LIMIT_EXPLICIT=true
else
  WASPFLOW_TMUX_HISTORY_LIMIT_EXPLICIT=false
fi
WASPFLOW_TMUX_HISTORY_LIMIT="${WASPFLOW_TMUX_HISTORY_LIMIT-}"

# A lane is an unattended child process even though its provider owns an
# interactive tmux pane.  Inheriting the tmux server's PAGER/GIT_PAGER lets a
# provider-invoked `git` stop the lane in less, waiting for an operator to press
# q.  Give lane children a noninteractive default at their launch boundary.
#
# An operator who deliberately wants another pager *inside every new lane* may
# set WASPFLOW_LANE_PAGER.  It intentionally wins over inherited PAGER and
# GIT_PAGER; the latter are commonly set in an operator shell and are never a
# safe default for an unattended lane.
WASPFLOW_LANE_PAGER="${WASPFLOW_LANE_PAGER:-cat}"

# Transcript capture is readable by default. Set WASPFLOW_TRANSCRIPT_RAW=1 to
# retain verbatim terminal bytes for diagnosing a terminal-specific rendering
# problem; no other value opts out of stripping.
transcript_capture_command() {
  local transcript="$1" quoted_transcript quoted_filter
  quoted_transcript="$(printf '%q' "$transcript")"
  if [[ "${WASPFLOW_TRANSCRIPT_RAW:-}" == "1" ]]; then
    printf 'cat >> %s\n' "$quoted_transcript"
    return 0
  fi
  quoted_filter="$(printf '%q' "$WASPFLOW_ROOT/scripts/strip-ansi.pl")"
  printf 'perl %s >> %s\n' "$quoted_filter" "$quoted_transcript"
}

# ---- logging ----------------------------------------------------------------
_wf_is_tty() { [[ -t 2 ]]; }
_wf_color() { _wf_is_tty && printf '\033[%sm' "$1" || true; }
_wf_reset() { _wf_is_tty && printf '\033[0m' || true; }

log()  { printf '%swaspflow:%s %s\n' "$(_wf_color 36)" "$(_wf_reset)" "$*" >&2; }
warn() { printf '%swaspflow:%s %s\n' "$(_wf_color 33)" "$(_wf_reset)" "$*" >&2; }
err()  { printf '%swaspflow:%s %s\n' "$(_wf_color 31)" "$(_wf_reset)" "$*" >&2; }
die()  { err "$*"; exit 1; }

# shellcheck disable=SC1090
source "$WASPFLOW_LIB/billing.sh"

# ---- dependency checks ------------------------------------------------------
require_cmd() {
  local missing=()
  local c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  [[ ${#missing[@]} -eq 0 ]] || die "missing required command(s): ${missing[*]}"
}

# ---- ids --------------------------------------------------------------------
new_uuid() {
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  elif command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr 'A-Z' 'a-z'
  else
    die "no UUID source (need /proc/sys/kernel/random/uuid or uuidgen)"
  fi
}

# Refuse to hand a worker the filesystem root as its cwd. Real incident: grok
# workers spawned with `--cwd /` crashed and dumped multi-GB cores. Root is never
# a legitimate workspace; require an explicit opt-in to allow it. The caller must
# pass an ALREADY-RESOLVED absolute path (post `cd && pwd`). Args: resolved_cwd
guard_cwd() {
  local cwd="$1"
  if [[ "$cwd" == "/" && "${WASPFLOW_ALLOW_ROOT_CWD:-0}" != "1" ]]; then
    die "refusing to run a worker with cwd '/' (known crash class: multi-GB core dumps). Set WASPFLOW_ALLOW_ROOT_CWD=1 to override."
  fi
}

# Resolve a non-negative-integer env knob to its value or fall back to a default.
# A garbage value (e.g. WASPFLOW_STALL_SECONDS=abc) otherwise reaches an
# arithmetic context and, under `set -u`, aborts the whole command with an
# opaque "abc: unbound variable" (excellence audit Rank 12). Fail loud and clear
# instead. Args: env_var_name default_value
numeric_knob() {
  local name="$1" default="$2" val
  val="$(eval "printf '%s' \"\${$name:-}\"")"
  [[ -n "$val" ]] || { printf '%s\n' "$default"; return 0; }
  [[ "$val" =~ ^[0-9]+$ ]] || die "$name must be a non-negative integer (got: '$val')"
  printf '%s\n' "$val"
}

# Ask whether a provider's default catalog can speak for this invocation. Any
# raw provider argument can alter the effective billing/model scope; Codex also
# has named profile/OSS forms that make that mismatch explicit.
# Args: provider raw_provider_args...
model_validation_scope() {
  local provider="$1" arg; shift
  [[ $# -gt 0 && "$provider" != codex ]] && { printf 'mismatched\n'; return 0; }
  [[ "$provider" == codex ]] || { printf 'default\n'; return 0; }
  for arg in "$@"; do
    case "$arg" in
      --oss|--profile|--profile=*|-p|-p*|-c|-c*|--config|--config=*)
        printf 'mismatched\n'; return 0
        ;;
    esac
  done
  # Any raw provider arg is an unbounded downstream override, even if this
  # version does not recognize its spelling yet.
  [[ $# -gt 0 ]] && { printf 'mismatched\n'; return 0; }
  printf 'default\n'
}

# Validate a requested model using the provider's evidence-carrying protocol.
# The globals are deliberately the parsed observation, so spawn can persist the
# exact decision after it has created a durable lane record; exec stays stateless.
# Args: provider model verb query_scope(default|mismatched)
validate_model() {
  local provider="$1" model="$2" verb="${3:-spawn}" scope="${4:-default}"
  local raw header source valid observed_at listed=0
  MODEL_VALIDATION_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  MODEL_VALIDATION_SCOPE="$scope"
  MODEL_VALIDATION_SOURCE="none"
  MODEL_VALIDATION_STATE="not_applicable"
  [[ -n "$model" ]] || { MODEL_VALIDATION_SCOPE="not_applicable"; return 0; }

  raw="$("${provider}_valid_models" 2>/dev/null || true)"
  header="$(head -n 1 <<<"$raw")"
  case "$header" in source=live_query|source=local_cache|source=non_enumerable|source=none) source="${header#source=}" ;; *) source="none" ;; esac
  valid="$(tail -n +2 <<<"$raw")"
  MODEL_VALIDATION_SOURCE="$source"
  case "$source" in
    non_enumerable|none)
      MODEL_VALIDATION_SCOPE="not_applicable"
      MODEL_VALIDATION_STATE="unknown"
      return 0
      ;;
  esac
  grep -qxF "$model" <<<"$valid" && listed=1
  if [[ "$listed" -eq 1 ]]; then
    MODEL_VALIDATION_STATE="available"
    return 0
  fi
  MODEL_VALIDATION_STATE="unknown"
  if [[ "$source" == live_query && "$scope" == default ]]; then
    MODEL_VALIDATION_STATE="unavailable"
    err "$verb: model '$model' is unavailable for $provider (source=live_query, observed_at=$MODEL_VALIDATION_AT)."
    err "  valid models: $(tr '\n' ' ' <<<"$valid" | tr -s ' ' | sed 's/ /, /g; s/, $//')"
    die "  fix --model (or omit it to use the provider default)"
  fi
  if [[ "$source" == local_cache ]]; then
    warn "$verb: model '$model' is missing from $provider local_cache; cached negatives are unknown, proceeding."
  elif [[ "$source" == live_query ]]; then
    warn "$verb: model '$model' is missing from the default $provider catalog, but invocation scope is mismatched; proceeding."
  fi
}

# Runtime-attestation corroboration, shared by every provider that compares an
# observed served model id against the id waspflow requested. A requested id
# corroborates if: it is empty (nothing pinned); it equals the served id
# exactly; it equals the served id with an 8-digit date-snapshot suffix
# stripped (a dated pin like "claude-opus-4-5-20251101" IS the model it dates,
# not a different one); or it is a provider-owned FAMILY ALIAS — an id with no
# trailing version digit, e.g. "opus"/"sonnet"/"haiku"/"fable" or the
# "claude-opus"-style prefixed form — and the served id's dash-delimited
# family segment matches that alias. A requested id that itself carries a
# version component (e.g. "claude-opus-5") must NOT match a served id that
# only extends that version with another numeric component (e.g.
# "claude-opus-5-5" or "grok-4.5" vs "grok-4"): that is drift, not an alias.
# Args: served requested -> prints true|false
model_id_corroborates_request() {
  local served="$1" requested="$2" served_base
  [[ -z "$requested" ]] && { echo true; return; }
  [[ "$served" == "$requested" ]] && { echo true; return; }
  served_base="$served"
  [[ "$served_base" =~ ^(.+)-[0-9]{8}$ ]] && served_base="${BASH_REMATCH[1]}"
  [[ "$served_base" == "$requested" ]] && { echo true; return; }
  if [[ ! "$requested" =~ [0-9]$ ]]; then
    case "-$served_base-" in
      *"-$requested-"*) echo true; return ;;
    esac
    case "-$served_base-" in
      *"-claude-$requested-"*) echo true; return ;;
    esac
  fi
  echo false
}

# Resolve the public MCP policy through the provider adapter. The adapter returns
# a compact command description, keeping provider flags, environment knobs, and
# discovery out of cmd_spawn/exec. Globals are deliberately grouped here because
# bash has no structured return values:
#   MCP_RESOLVED, MCP_WARNING, MCP_ARGV_JSON, MCP_ENV_JSON
# Args: provider requested(auto|none|inherit) effective_cwd
resolve_mcp_policy() {
  local provider="$1" requested="$2" effective_cwd="${3:-$PWD}" raw
  case "$requested" in auto|none|inherit) ;; *) err "--mcp must be auto, none, or inherit (got: $requested)"; return 1 ;; esac
  raw="$("${provider}_mcp_policy" "$requested" "$effective_cwd")" || return 1
  jq -e '.resolved | strings' >/dev/null <<<"$raw" \
    && jq -e '.warning | strings' >/dev/null <<<"$raw" \
    && jq -e '(.argv | arrays) and (.env | objects)' >/dev/null <<<"$raw" || {
      err "$provider: invalid MCP policy response"
      return 1
    }
  MCP_RESOLVED="$(jq -r '.resolved' <<<"$raw")"
  MCP_WARNING="$(jq -r '.warning' <<<"$raw")"
  MCP_ARGV_JSON="$(jq -c '.argv' <<<"$raw")"
  MCP_ENV_JSON="$(jq -c '.env' <<<"$raw")"
}

# Raw provider flags are intentionally powerful. Under an isolation policy,
# let the provider reject flag families that can introduce MCP configuration
# after discovery. `inherit` remains the explicit escape hatch.
validate_mcp_extra() {
  local provider="$1" requested="$2"; shift 2
  if declare -F "${provider}_mcp_validate_extra" >/dev/null; then
    "${provider}_mcp_validate_extra" "$requested" "$@" \
      || die "$provider: pass-through flags conflict with --mcp $requested (use --mcp inherit only when the task needs custom MCP configuration)"
  fi
}

# Decode the persisted, provider-resolved command description for an adapter.
# Older lanes have no policy fields and intentionally preserve their old behavior.
mcp_policy_load_lane() {
  local lane="$1" argv_json env_json
  argv_json="$(lane_get "$lane" mcp_argv)"
  env_json="$(lane_get "$lane" mcp_env)"
  mcp_policy_load_json "$argv_json" "$env_json" "lane '$lane'"
}

# Decode a resolved policy for a direct provider command (exec) or lane command.
# Args: argv_json env_json error_subject
mcp_policy_load_json() {
  local argv_json="$1" env_json="$2" subject="$3"
  [[ -n "$argv_json" ]] || argv_json='[]'
  [[ -n "$env_json" ]] || env_json='{}'
  jq -e 'type == "array" and all(.[]; type == "string" and (test("[\\r\\n]") | not))' \
    >/dev/null <<<"$argv_json" || die "$subject has invalid MCP argv state"
  jq -e 'type == "object" and all(to_entries[];
      (.key | test("^[A-Za-z_][A-Za-z0-9_]*$")) and
      (.value | type == "string" and (test("[\\r\\n]") | not)))' \
    >/dev/null <<<"$env_json" || die "$subject has invalid MCP env state"
  MCP_ARGV=()
  MCP_ENV=()
  mapfile -t MCP_ARGV < <(jq -r '.[]' <<<"$argv_json")
  mapfile -t MCP_ENV < <(jq -r 'to_entries[] | "\(.key)=\(.value)"' <<<"$env_json")
}

# Lane names become tmux window names and dir names; keep them tame.
validate_lane_name() {
  local lane="$1"
  [[ -n "$lane" ]] || die "lane name is required"
  # Length cap: a lane name becomes a directory component. Over ~255 bytes the
  # later mkdir fails with a raw "File name too long" from the OS; catch it here
  # with a clear waspflow error instead. (Red-team finding, 2026-07-10.)
  [[ "${#lane}" -le 100 ]] \
    || die "lane name too long (${#lane} chars; max 100) — keep lane names short and unique"
  [[ "$lane" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
    || die "invalid lane name '$lane' (use letters, digits, . _ -)"
}

# ---- lane state store -------------------------------------------------------
# One dir per lane: $WASPFLOW_LANES_DIR/<lane>/state.json (+ transcript.log).
# state.json is the single source of truth an orchestrator reads after its own
# compaction to recover what it spawned.
lane_dir()        { echo "$WASPFLOW_LANES_DIR/$1"; }
lane_state_file() { echo "$(lane_dir "$1")/state.json"; }
lane_transcript() { echo "$(lane_dir "$1")/transcript.log"; }

lane_exists() { [[ -f "$(lane_state_file "$1")" ]]; }

# Read one field from a lane's state.json. Empty string if absent.
lane_get() {
  local lane="$1" field="$2" sf
  sf="$(lane_state_file "$lane")"
  [[ -f "$sf" ]] || { echo ""; return 0; }
  jq -r --arg f "$field" '.[$f] // ""' "$sf" 2>/dev/null || echo ""
}

# Write/merge fields into a lane's state.json. Args: lane k1 v1 k2 v2 ...
# Always stamps updated_at (epoch). Creates the dir + file if absent.
#
# CONCURRENCY: the read-modify-write (read state.json, merge fields via jq, write
# back) is serialized per-lane with flock, so two concurrent lane_set calls to the
# SAME lane can't lose each other's fields (last-writer-wins-with-lost-updates was a
# real fleet seam). The lock is per-lane, so different lanes never contend. Falls
# back to the un-locked path if flock is unavailable (rare) — the atomic mv still
# prevents a torn/corrupt file, only concurrent-same-lane updates could be lost.
lane_set() {
  local lane="$1"; shift
  local dir; dir="$(lane_dir "$lane")"
  mkdir -p "$dir"
  if command -v flock >/dev/null 2>&1; then
    local lockf="$dir/.state.lock"
    ( flock 9; _lane_set_locked "$dir" "$@" ) 9>"$lockf"
  else
    _lane_set_locked "$dir" "$@"
  fi
}

# Publish a new lane only after its complete initial state is parseable.  Build
# in a private directory outside the lane index, then rename the directory into
# place.  A reader of $WASPFLOW_LANES_DIR therefore sees either no lane or a
# lane whose state.json is already a useful record; it never sees mkdir's
# state.json-free interval.
#
# A reaped lane name is deliberately reusable.  Its old state is already valid,
# so replace only state.json atomically after staging the new life; readers see
# a valid old record or a valid new record, never a gap.
# Args: lane k1 v1 k2 v2 ...
lane_create() {
  local lane="$1"; shift
  local dir staging staged state_file
  dir="$(lane_dir "$lane")"
  staging="$WASPFLOW_HOME/.spawn-staging"
  mkdir -p "$WASPFLOW_LANES_DIR" "$staging" || return 1
  staged="$(mktemp -d "$staging/${lane}.XXXXXX")" || return 1
  state_file="$staged/state.json"

  if ! _lane_set_locked "$staged" "$@"; then
    rm -rf "$staged"
    return 1
  fi
  if ! jq -e '
    type == "object"
    and (.provider | type == "string" and length > 0)
    and (.status | type == "string" and length > 0)
    and (.cwd | type == "string" and length > 0)
    and (.transcript | type == "string" and length > 0)
  ' "$state_file" >/dev/null 2>&1; then
    rm -rf "$staged"
    return 1
  fi

  if [[ -e "$dir" ]]; then
    # cmd_spawn admitted this path only after proving it is a reaped, parseable
    # record.  The source and destination are under one WASPFLOW_HOME, so mv
    # replaces the file atomically on the same filesystem.
    if ! mv -f "$state_file" "$dir/state.json"; then
      rm -rf "$staged"
      return 1
    fi
    rmdir "$staged" 2>/dev/null || rm -rf "$staged"
    return 0
  fi

  # -T prevents a concurrent/unexpected directory from turning this into a
  # nested move.  The spawn lane lock prevents normal same-name races.
  if ! mv -T "$staged" "$dir"; then
    rm -rf "$staged"
    return 1
  fi
}

# Conditionally merge fields only when the arm/session snapshot read by a
# provider is still current.  Runtime observers use this instead of lane_set:
# an observer for the old session must never overwrite state after an arm
# transition.  The comparison and write deliberately share the state lock.
# Args: lane expected_arm_generation expected_session_id key value ...
lane_update_if() {
  local lane="$1" expected_generation="$2" expected_session="$3"; shift 3
  local dir; dir="$(lane_dir "$lane")"
  mkdir -p "$dir"
  if command -v flock >/dev/null 2>&1; then
    local lockf="$dir/.state.lock"
    ( flock 9; _lane_update_if_locked "$dir" "$expected_generation" "$expected_session" "$@" ) 9>"$lockf"
  else
    _lane_update_if_locked "$dir" "$expected_generation" "$expected_session" "$@"
  fi
}

_lane_update_if_locked() {
  local dir="$1" expected_generation="$2" expected_session="$3"; shift 3
  local sf="$dir/state.json"
  [[ -f "$sf" ]] || return 1
  jq -e --arg generation "$expected_generation" --arg session "$expected_session" \
    '(.arm_generation // "") == $generation and (.session_id // "") == $session' "$sf" >/dev/null 2>&1 \
    || return 1
  _lane_set_locked "$dir" "$@"
}

# Serialize lifecycle transitions that must re-check provider/tmux state and
# then act on it atomically with respect to other waspflow commands. State-file
# writes have their own short lock; this longer operation lock covers
# revise/park/reap so a revise cannot start between park's idle proof and kill.
lane_operation_run() {
  local lane="$1"; shift
  command -v flock >/dev/null 2>&1 || {
    err "lane '$lane': flock is required for safe lifecycle transitions"
    return 1
  }
  local lockf
  mkdir -p "$WASPFLOW_LOCKS_DIR"
  lockf="$WASPFLOW_LOCKS_DIR/$lane.lock"
  # The outer subshell holds the lock; the operation runs with fd 9 closed, so
  # nothing it starts (a verify oracle's daemons, a new tmux server, a provider's
  # background shells) can inherit the lock and keep it after this CLI exits.
  ( lane_lock_acquire "$lane" 9 "${1:-operation}" || exit 1
    trap 'rm -f "$lockf.owner"' EXIT
    ( "$@" ) 9>&-
  ) 9>"$lockf"
}

# Diagnostics are advisory; flock remains the authority. A stale owner file
# never authorizes breaking a lock. Readers/status need not acquire this lock.
lane_lock_acquire() {
  local lane="$1" fd="$2" operation="$3" seconds owner
  seconds="$(numeric_knob WASPFLOW_LOCK_WAIT_SECONDS 5)"
  owner="$WASPFLOW_LOCKS_DIR/$lane.lock.owner"
  if ! flock -w "$seconds" -x "$fd"; then
    err "lane '$lane': operation lock busy after ${seconds}s; last owner: $(cat "$owner" 2>/dev/null || echo unknown)"
    return 1
  fi
  printf 'pid=%s operation=%s started_epoch=%s\n' "$BASHPID" "$operation" "$(date +%s)" >"$owner"
}

# The critical section: read → merge → atomic write. MUST run under the lane lock
# (or single-threaded). Args: dir k1 v1 k2 v2 ...
_lane_set_locked() {
  local dir="$1"; shift
  local sf="$dir/state.json" tmp
  [[ -f "$sf" ]] || echo '{}' >"$sf"
  # Build a jq assignment object from the k/v pairs.
  local jq_args=() jq_set='.'
  local i=0
  while [[ $# -gt 0 ]]; do
    local k="$1" v="${2:-}"; shift 2 || shift $#
    jq_args+=(--arg "k$i" "$k" --arg "v$i" "$v")
    jq_set="$jq_set | .[\$k$i] = \$v$i"
    i=$((i+1))
  done
  jq_set="$jq_set | .updated_at = (now | floor | tostring)"
  tmp="$(mktemp "$dir/.state.XXXXXX")"   # same dir → mv is atomic (same filesystem)
  if jq "${jq_args[@]}" "$jq_set" "$sf" >"$tmp" 2>/dev/null; then
    mv "$tmp" "$sf"
  else
    rm -f "$tmp"   # never leave a partial temp or clobber good state on jq failure
    return 1
  fi
}

list_lanes() {
  [[ -d "$WASPFLOW_LANES_DIR" ]] || return 0
  find "$WASPFLOW_LANES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort
}

# Warn when a non-isolated spawn would share a checkout with an owned live lane.
# The durable lane directory is the index; inspect only each record's lifecycle
# and cwd, and ask the existing tmux helper only for prefix-matched candidates.
process_start_ticks() {
  local pid="$1"
  [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/stat" ]] || return 1
  awk '{print $22}' "/proc/$pid/stat" 2>/dev/null
}

# A headless revise has no pane, so it remains an active checkout writer while
# its recorded PID still has the process-start identity captured at launch.
# Older records lack that identity and are deliberately unknown, not live.
lane_headless_writer_active() {
  local lane="$1" pid expected actual
  pid="$(lane_get "$lane" headless_revise_pid)"
  expected="$(lane_get "$lane" headless_revise_pid_start_ticks)"
  [[ "$pid" =~ ^[0-9]+$ && "$expected" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  actual="$(process_start_ticks "$pid" || true)"
  [[ "$actual" == "$expected" ]]
}

warn_shared_checkout_lanes() {
  local cwd="$1" current_root current_real lane sf other_cwd other_root other_real status
  current_root="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || return 0
  current_real="$(realpath "$current_root" 2>/dev/null)" || return 0
  [[ -n "$current_real" && -d "$WASPFLOW_LANES_DIR" ]] || return 0
  while IFS=$'\t' read -r sf other_cwd; do
    [[ -n "$sf" && -n "$other_cwd" ]] || continue
    lane="$(basename "$(dirname "$sf")")"
    status="$(jq -r '.status // empty' "$sf" 2>/dev/null)"
    if [[ "$status" == parked || "$status" == reaped ]]; then
      lane_headless_writer_active "$lane" || continue
    elif tmux_window_exists "$lane" || lane_headless_writer_active "$lane"; then
      :
    else
      continue
    fi
    other_root="$(git -C "$other_cwd" rev-parse --show-toplevel 2>/dev/null)" || continue
    other_real="$(realpath "$other_root" 2>/dev/null)" || continue
    [[ "$other_real" == "$current_real" ]] || continue
    warn "spawn: warning: lane '$lane' is also live in checkout $current_real without isolation; concurrent writers can change each other's branch and index. Use --isolate for write tasks."
  # Small batches: jq stops at the first malformed file in an invocation, so
  # one corrupt record must hide only its own batch, not the whole scan.
  done < <(
    find "$WASPFLOW_LANES_DIR" -mindepth 2 -maxdepth 2 -name state.json -type f -print0 2>/dev/null \
      | xargs -0 -r -n 64 jq -r --arg root "$current_root" --arg real "$current_real" '
          select(type == "object"
            and (.status | type == "string" and length > 0)
            and (.cwd | type == "string")
            and (.cwd == $root or (.cwd | startswith($root + "/"))
              or .cwd == $real or (.cwd | startswith($real + "/"))))
          | [input_filename, .cwd] | @tsv
        ' 2>/dev/null
  )
  return 0
}

# The lane directory is the durable, global lane index.  Paths in a record are
# intentionally compared as paths rather than by a transient shell cwd, so a
# caller can scope a fleet query to a project after restarting its harness.
lane_matches_project() {
  local lane="$1" project="$2" candidate
  for candidate in "$(lane_get "$lane" repo_root)" "$(lane_get "$lane" cwd)" "$(lane_get "$lane" origin_cwd)"; do
    [[ -n "$candidate" ]] || continue
    case "$candidate" in "$project"|"$project"/*) return 0 ;; esac
  done
  return 1
}

# ---- tmux helpers -----------------------------------------------------------
# All windows live in a dedicated session so we never disturb the user's tmux.
tmux_ensure_session() {
  if ! tmux has-session -t "=$WASPFLOW_TMUX_SESSION" 2>/dev/null; then
    # Create detached with a placeholder window we immediately leave alone. This
    # may start a tmux server that outlives the CLI: never let it inherit a held
    # lane lock (fd 9, or the claim fd of a spawn that is running this).
    local held_lock_fd="${spawn_lock_fd:-}"
    if [[ "$held_lock_fd" =~ ^[0-9]+$ ]]; then
      tmux new-session -d -s "$WASPFLOW_TMUX_SESSION" -n _waspflow_home 9>&- {held_lock_fd}>&- 2>/dev/null || true
    else
      tmux new-session -d -s "$WASPFLOW_TMUX_SESSION" -n _waspflow_home 9>&- 2>/dev/null || true
    fi
  fi
  if [[ -z "$WASPFLOW_TMUX_HISTORY_LIMIT" || "$WASPFLOW_TMUX_HISTORY_LIMIT" == 0 ]]; then
    tmux set-window-option -u -t "$WASPFLOW_TMUX_SESSION:" history-limit 2>/dev/null || true
    return 0
  fi
  tmux set-option -t "$WASPFLOW_TMUX_SESSION" history-limit "$WASPFLOW_TMUX_HISTORY_LIMIT" 2>/dev/null || true
}

# Apply the scrollback policy to the exact owned window just created. Unlike a
# server/global option, this cannot alter an unrelated session. An unset knob
# means the conservative default; an explicit empty value or 0 inherits.
tmux_apply_owned_window_history_limit() {
  local window="$1" limit="$WASPFLOW_TMUX_HISTORY_LIMIT"
  if [[ -z "$limit" && "$WASPFLOW_TMUX_HISTORY_LIMIT_EXPLICIT" != true ]]; then
    limit=100000
  fi
  [[ -n "$limit" && "$limit" != 0 ]] || return 0
  tmux set-window-option -t "$window" history-limit "$limit" 2>/dev/null || return 1
}

# All homes that intentionally share one tmux server/session must serialize
# session creation and window-index allocation together. The lock name derives
# only from the configured session, so separate WASPFLOW_HOME values cannot
# race into the same numeric window slot.
tmux_session_allocation_lock() {
  local runtime_dir="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}" key
  mkdir -p "$runtime_dir" 2>/dev/null || return 1
  key="$(printf '%s' "$WASPFLOW_TMUX_SESSION" | cksum | awk '{print $1}')"
  printf '%s/waspflow-tmux-%s-%s.lock\n' "$runtime_dir" "${UID:-$(id -u)}" "$key"
}

# Resolve Claude's profile for a new lane. An explicit caller value wins;
# otherwise use the environment that a new window in this lane session inherits.
# A `-CLAUDE_CONFIG_DIR` entry is an explicit removal and means Claude default.
tmux_resolve_claude_config_dir() {
  local entry
  if [[ ${CLAUDE_CONFIG_DIR+x} ]]; then
    printf '%s\n' "$CLAUDE_CONFIG_DIR"
    return 0
  fi
  entry="$(tmux show-environment -t "$WASPFLOW_TMUX_SESSION" CLAUDE_CONFIG_DIR 2>/dev/null || true)"
  case "$entry" in
    -CLAUDE_CONFIG_DIR) printf 'default\n'; return 0 ;;
    CLAUDE_CONFIG_DIR=*) printf '%s\n' "${entry#*=}"; return 0 ;;
  esac
  entry="$(tmux show-environment -g CLAUDE_CONFIG_DIR 2>/dev/null || true)"
  case "$entry" in
    -CLAUDE_CONFIG_DIR) printf 'default\n' ;;
    CLAUDE_CONFIG_DIR=*) printf '%s\n' "${entry#*=}" ;;
    *) printf 'default\n' ;;
  esac
}

tmux_window_target() {
  local recorded matches window name home uuid expected_home expected_uuid
  recorded="$(lane_get "$1" tmux_window)"
  if [[ -n "$recorded" ]]; then
    tmux_owned_lane_window_target "$1" && return 0
  else
    matches="$(tmux list-windows -t "$WASPFLOW_TMUX_SESSION" -F '#{window_id}|#{window_name}|#{@waspflow_home}|#{@waspflow_lane_uuid}' 2>/dev/null | awk -F '|' -v n="$1" '$2 == n')"
    if [[ -n "$matches" && "$(wc -l <<<"$matches")" -eq 1 ]]; then
      IFS='|' read -r window name home uuid <<<"$matches"
      expected_home="$(cd "$WASPFLOW_HOME" && pwd -P)"
      expected_uuid="$(lane_get "$1" lane_uuid)"
      if [[ -n "$home" && -n "$uuid" && "$home" == "$expected_home" && "$uuid" == "$expected_uuid" ]]; then
        printf '%s\n' "$window"
        return 0
      fi
      err "tmux: lane '$1' belongs to foreign home or has missing durable ownership tags; refusing adoption"
    fi
  fi
  # Callers that do not check status must never fall back to the current pane.
  printf '!waspflow-unresolved!\n'
  return 1
}

# Record the exact tmux objects created for a successful spawn. Window ids are
# server-unique; the pane PID adds a cheap identity check before lifecycle code
# kills anything. They contain no prompts, session tokens, or provider secrets.
tmux_window_ownership_json() {
  local target="$1" session window pane_pid home uuid
  IFS='|' read -r session window pane_pid home uuid < <(
    tmux display-message -p -t "$target" '#{session_name}|#{window_id}|#{pane_pid}|#{@waspflow_home}|#{@waspflow_lane_uuid}' 2>/dev/null
  ) || return 1
  [[ "$session" == "$WASPFLOW_TMUX_SESSION" && -n "$window" && "$pane_pid" =~ ^[0-9]+$ \
    && "$home" == "$(cd "$WASPFLOW_HOME" && pwd -P)" && -n "$uuid" ]] || return 1
  jq -cn --arg session "$session" --arg window "$window" --arg pane_pid "$pane_pid" --arg home "$home" --arg uuid "$uuid" \
    '{tmux_session:$session,tmux_window:$window,tmux_pane_pid:$pane_pid,waspflow_home:$home,waspflow_lane_uuid:$uuid}'
}

tmux_capture_lane_ownership() {
  local lane="$1" target="${2:-$(tmux_window_target "$1")}" session window pane_pid
  local ownership
  ownership="$(tmux_window_ownership_json "$target")" || return 1
  session="$(jq -r '.tmux_session' <<<"$ownership")"
  window="$(jq -r '.tmux_window' <<<"$ownership")"
  pane_pid="$(jq -r '.tmux_pane_pid' <<<"$ownership")"
  lane_set "$lane" tmux_session "$session" tmux_window "$window" tmux_pane_pid "$pane_pid"
}

# Explicitly adopt one legacy, untagged window. Name matching is intentionally
# allowed only on this migration path; ordinary cleanup uses durable tags.
tmux_adopt_legacy_lane_window() {
  local lane="$1" matches target home uuid
  matches="$(tmux list-windows -t "$WASPFLOW_TMUX_SESSION" -F '#{window_id}|#{window_name}|#{@waspflow_home}|#{@waspflow_lane_uuid}' 2>/dev/null | awk -F '|' -v n="$lane" '$2 == n')"
  [[ -n "$matches" && "$(wc -l <<<"$matches")" -eq 1 ]] || return 1
  IFS='|' read -r target _ home uuid <<<"$matches"
  # A foreign or partially tagged window is not legacy state we may claim.
  [[ -z "$home" && -z "$uuid" && "$target" == @* ]] || return 1
  uuid="$(lane_get "$lane" lane_uuid)"
  if [[ ! "$uuid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
    uuid="$(new_uuid)" || return 1
    lane_set "$lane" lane_uuid "$uuid" || return 1
  fi
  home="$(cd "$WASPFLOW_HOME" && pwd -P)"
  tmux set-option -w -t "$target" @waspflow_home "$home" || return 1
  tmux set-option -w -t "$target" @waspflow_lane_uuid "$uuid" || return 1
  tmux_capture_lane_ownership "$lane" "$target"
}

# A recorded or same-named pane that no longer proves ownership is uncertainty,
# not absence. Reap uses this veto before it can delete a worktree.
tmux_lane_window_cleanup_uncertain() {
  local lane="$1" recorded session got_session
  tmux_named_lane_window_exists "$lane" && return 0
  recorded="$(lane_get "$lane" tmux_window)"
  session="$(lane_get "$lane" tmux_session)"
  [[ "$recorded" == @* && -n "$session" ]] || return 1
  got_session="$(tmux display-message -p -t "$recorded" '#{session_name}' 2>/dev/null || true)"
  [[ "$got_session" == "$session" ]]
}

# ---- descendant-process ownership (cgroup scopes) -------------------------
# tmux identifies a pane, not every descendant of the command it started. A
# process can setsid/double-fork, outlive that pane, and still be owned by the
# lane. A transient user scope is the ownership boundary for those descendants:
# a child retains its cgroup even after reparenting.
#
# A lane can run more than one command over its life (initial pane, headless
# revise, report recovery). Each successful command gets a distinct receipt.
# Receipts are append-only because an older scope can still hold a daemon when a
# later headless resume starts. The InvocationID makes a reused unit name safe:
# cleanup may signal a unit only when it is still the invocation we created.
tmux_cgroup_scope_unavailable_reason() {
  command -v systemd-run >/dev/null 2>&1 || { printf 'systemd-run-missing\n'; return 0; }
  command -v systemctl >/dev/null 2>&1 || { printf 'systemctl-missing\n'; return 0; }
  [[ -n "${XDG_RUNTIME_DIR:-}" ]] || { printf 'xdg-runtime-dir-missing\n'; return 0; }
  systemctl --user show-environment >/dev/null 2>&1 && return 1
  [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || { printf 'dbus-session-bus-address-missing\n'; return 0; }
  printf 'user-scope-bus-unavailable\n'
  return 0
}

tmux_cgroup_scope_available() {
  ! tmux_cgroup_scope_unavailable_reason >/dev/null
}

_lane_cgroup_receipt_append_locked() {
  local dir="$1" unit="$2" invocation="$3" execution="$4" sf="$dir/state.json" tmp
  [[ -f "$sf" ]] || echo '{}' >"$sf"
  tmp="$(mktemp "$dir/.state.XXXXXX")"
  if jq --arg unit "$unit" --arg invocation "$invocation" --arg execution "$execution" '
      .cgroup_scope_receipts = (
        (.cgroup_scope_receipts // [])
        | if type == "array" then . else [] end
        | if any(.[]; .unit == $unit and .invocation_id == $invocation) then .
          else . + [{unit:$unit, invocation_id:$invocation,execution:$execution}]
          end
      )
      | .cgroup_supervision = "systemd-scope"
      | .updated_at = (now | floor | tostring)
    ' "$sf" >"$tmp" 2>/dev/null; then
    mv "$tmp" "$sf"
  else
    rm -f "$tmp"
    return 1
  fi
}

# Record an actual scope only after code running INSIDE that scope has read its
# InvocationID. This makes the receipt proof of ownership rather than a planned
# unit name. The per-lane lock preserves earlier receipts while a headless turn
# is being started.
tmux_append_lane_scope_receipt() {
  local lane="$1" unit="$2" invocation="$3" execution="${4:-unknown}" dir
  [[ "$unit" =~ ^waspflow-[A-Za-z0-9._-]+\.scope$ && "$invocation" =~ ^[A-Fa-f0-9-]+$ ]] || return 1
  dir="$(lane_dir "$lane")"
  mkdir -p "$dir"
  if command -v flock >/dev/null 2>&1; then
    # Scope startup cannot wait forever behind an unrelated state update: a
    # bounded receipt-lock miss is a terminal, fail-closed startup failure.
    ( flock -w 2 9 && _lane_cgroup_receipt_append_locked "$dir" "$unit" "$invocation" "$execution" ) 9>"$dir/.state.lock"
  else
    _lane_cgroup_receipt_append_locked "$dir" "$unit" "$invocation" "$execution"
  fi
}

_lane_cgroup_fallback_append_locked() {
  local dir="$1" execution="$2" reason="$3" sf="$dir/state.json" tmp
  [[ -f "$sf" ]] || echo '{}' >"$sf"
  tmp="$(mktemp "$dir/.state.XXXXXX")"
  if jq --arg execution "$execution" --arg reason "$reason" '
      .cgroup_fallbacks = (
        (.cgroup_fallbacks // [])
        | if type == "array" then . else [] end
        | . + [{execution:$execution, reason:$reason, at:(now | floor | tostring)}]
      )
      | .cgroup_supervision = "degraded-tmux-only"
      | .updated_at = (now | floor | tostring)
    ' "$sf" >"$tmp" 2>/dev/null; then
    mv "$tmp" "$sf"
  else
    rm -f "$tmp"
    return 1
  fi
}

# A fallback is an explicit, durable fact: the command ran with the historical
# tmux-only ownership model because a scope was unavailable or failed to launch.
tmux_record_lane_cgroup_fallback() {
  local lane="$1" execution="$2" reason="$3" dir
  dir="$(lane_dir "$lane")"
  mkdir -p "$dir"
  if command -v flock >/dev/null 2>&1; then
    ( flock 9; _lane_cgroup_fallback_append_locked "$dir" "$execution" "$reason" ) 9>"$dir/.state.lock"
  else
    _lane_cgroup_fallback_append_locked "$dir" "$execution" "$reason"
  fi
}

# `setsid` detaches login-shell hydration from tmux when user scopes are
# unavailable. A pending journal closes the gap before the child can write its
# post-setsid receipt. PID start ticks make PID reuse fail closed.
_lane_pending_detached_launch_append_locked() {
  local dir="$1" lane_uuid="$2" launch_id="$3" execution="$4" pid="$5" ticks="$6" sf="$dir/state.json" tmp
  [[ "$lane_uuid" =~ ^[0-9A-Fa-f-]+$ && "$launch_id" =~ ^[0-9A-Fa-f-]+$ && "$pid" =~ ^[0-9]+$ && "$ticks" =~ ^[0-9]+$ ]] || return 1
  tmp="$(mktemp "$dir/.state.XXXXXX")" || return 1
  if jq -e --arg lane_uuid "$lane_uuid" --arg launch_id "$launch_id" --arg execution "$execution" --arg pid "$pid" --arg ticks "$ticks" '
      select(.lane_uuid == $lane_uuid)
      | .pending_detached_launches = ((.pending_detached_launches // []) | if type == "array" then . else [] end
        | if any(.[]; .launch_id == $launch_id) then .
          else . + [{lane_uuid:$lane_uuid,launch_id:$launch_id,execution:$execution,pid:$pid,start_ticks:$ticks,parent_started_at:(now | floor | tostring)}] end)
      | .updated_at = (now | floor | tostring)
    ' "$sf" >"$tmp" 2>/dev/null; then
    mv "$tmp" "$sf"
  else
    rm -f "$tmp"; return 1
  fi
}

tmux_record_pending_detached_launch() {
  local lane="$1" lane_uuid="$2" launch_id="$3" execution="$4" pid="$5" ticks="$6" dir
  dir="$(lane_dir "$lane")"; mkdir -p "$dir" || return 1
  if command -v flock >/dev/null 2>&1; then
    ( flock 9; _lane_pending_detached_launch_append_locked "$dir" "$lane_uuid" "$launch_id" "$execution" "$pid" "$ticks" ) 9>"$dir/.state.lock"
  else
    _lane_pending_detached_launch_append_locked "$dir" "$lane_uuid" "$launch_id" "$execution" "$pid" "$ticks"
  fi
}

_lane_detached_session_receipt_append_locked() {
  local dir="$1" execution="$2" pid="$3" pgid="$4" sid="$5" ticks="$6" lane_uuid="${7:-}" launch_id="${8:-}" sf="$dir/state.json" tmp
  [[ "$pid" =~ ^[0-9]+$ && "$pgid" =~ ^[0-9]+$ && "$sid" =~ ^[0-9]+$ && "$ticks" =~ ^[0-9]+$ ]] || return 1
  [[ -z "$lane_uuid$launch_id" || "$lane_uuid" =~ ^[0-9A-Fa-f-]+$ && "$launch_id" =~ ^[0-9A-Fa-f-]+$ ]] || return 1
  tmp="$(mktemp "$dir/.state.XXXXXX")" || return 1
  if jq -e --arg execution "$execution" --arg pid "$pid" --arg pgid "$pgid" --arg sid "$sid" --arg ticks "$ticks" --arg lane_uuid "$lane_uuid" --arg launch_id "$launch_id" '
      if $launch_id != "" then
        select(.lane_uuid == $lane_uuid)
        | select(((.pending_detached_launches // []) | if type == "array" then . else [] end
            | any(.[]; .launch_id == $launch_id and .pid == $pid and .start_ticks == $ticks)))
      else . end
      | .detached_session_receipts = ((.detached_session_receipts // []) | if type == "array" then . else [] end
        | if any(.[]; .pid == $pid and .start_ticks == $ticks) then .
          else . + ([{execution:$execution,pid:$pid,pgid:$pgid,sid:$sid,start_ticks:$ticks}]
            | if $launch_id == "" then . else map(. + {lane_uuid:$lane_uuid,launch_id:$launch_id}) end) end)
      | if $launch_id == "" then . else
          .pending_detached_launches = ((.pending_detached_launches // []) | if type == "array" then . else [] end
            | map(select(.launch_id != $launch_id)))
        end
      | .updated_at = (now | floor | tostring)
    ' "$sf" >"$tmp" 2>/dev/null; then
    mv "$tmp" "$sf"
  else
    rm -f "$tmp"; return 1
  fi
}

tmux_record_lane_detached_session() {
  local lane="$1" execution="$2" pid="$3" pgid="$4" sid="$5" ticks="$6" lane_uuid="${7:-}" launch_id="${8:-}" dir
  # A receipt can authorize a process-group signal only when it was written by
  # the post-setsid session leader itself. Do not persist a parent-side sample.
  [[ "$pid" == "$pgid" && "$pid" == "$sid" ]] || return 1
  dir="$(lane_dir "$lane")"; mkdir -p "$dir" || return 1
  if command -v flock >/dev/null 2>&1; then
    ( flock 9; _lane_detached_session_receipt_append_locked "$dir" "$execution" "$pid" "$pgid" "$sid" "$ticks" "$lane_uuid" "$launch_id" ) 9>"$dir/.state.lock"
  else
    _lane_detached_session_receipt_append_locked "$dir" "$execution" "$pid" "$pgid" "$sid" "$ticks" "$lane_uuid" "$launch_id"
  fi
}

tmux_lane_detached_session_receipts() {
  local lane="$1" sf; sf="$(lane_state_file "$lane")"; [[ -f "$sf" ]] || return 0
  jq -c '(.detached_session_receipts // []) | if type == "array" then .[] else empty end' "$sf" 2>/dev/null || true
}

tmux_lane_pending_detached_launches() {
  local lane="$1" sf; sf="$(lane_state_file "$lane")"; [[ -f "$sf" ]] || return 0
  jq -c '(.pending_detached_launches // []) | if type == "array" then .[] else empty end' "$sf" 2>/dev/null || true
}

tmux_detached_session_receipt_live() {
  local receipt="$1" pid pgid sid ticks actual got_pgid got_sid
  pid="$(jq -r '.pid // empty' <<<"$receipt")"; pgid="$(jq -r '.pgid // empty' <<<"$receipt")"
  sid="$(jq -r '.sid // empty' <<<"$receipt")"; ticks="$(jq -r '.start_ticks // empty' <<<"$receipt")"
  [[ "$pid" =~ ^[0-9]+$ && "$pgid" =~ ^[0-9]+$ && "$sid" =~ ^[0-9]+$ && "$ticks" =~ ^[0-9]+$ ]] || return 1
  [[ "$pid" == "$pgid" && "$pid" == "$sid" ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  actual="$(process_start_ticks "$pid" || true)"; [[ "$actual" == "$ticks" ]] || return 1
  read -r got_pgid got_sid < <(ps -o pgid= -o sid= -p "$pid" 2>/dev/null)
  [[ "$got_pgid" == "$pgid" && "$got_sid" == "$sid" ]]
}

# A detached receipt proves its leader identity at launch.  Once that leader
# exits, a surviving group member is still potentially owned, but no longer has
# the same strong proof.  Keep that distinction explicit: callers must retain
# an uncertain group rather than treating a dead leader as an empty group.
# Prints one of: live, uncertain, gone, invalid.
tmux_detached_session_receipt_group_members() {
  local receipt="$1" pid pgid sid ticks rows member got_pgid got_sid
  pid="$(jq -r '.pid // empty' <<<"$receipt")"; pgid="$(jq -r '.pgid // empty' <<<"$receipt")"
  sid="$(jq -r '.sid // empty' <<<"$receipt")"; ticks="$(jq -r '.start_ticks // empty' <<<"$receipt")"
  [[ "$pid" =~ ^[0-9]+$ && "$pgid" =~ ^[0-9]+$ && "$sid" =~ ^[0-9]+$ && "$ticks" =~ ^[0-9]+$ ]] || return 2
  [[ "$pid" == "$pgid" && "$pid" == "$sid" ]] || return 2
  rows="$(ps -eo pid=,pgid=,sid=,stat= 2>/dev/null)" || return 1
  while read -r member got_pgid got_sid state; do
    [[ "$member" =~ ^[0-9]+$ && "$got_pgid" == "$pgid" && "$got_sid" == "$sid" ]] || continue
    # A zombie is dead: it holds no resources and cannot fork or take signals.
    # Its parent may reap it late (or never, under a non-reaping PID 1), so it
    # must not keep the group "live".
    [[ "$state" == Z* ]] && continue
    ticks="$(process_start_ticks "$member")" || {
      # A member can exit after a successful group census. That is a safe
      # disappearance, not an observation failure; a still-present unreadable
      # proc entry remains uncertain and blocks retirement.
      [[ ! -e "/proc/$member" ]] && continue
      return 1
    }
    [[ "$ticks" =~ ^[0-9]+$ ]] || return 1
    printf '%s\t%s\n' "$member" "$ticks"
  done <<<"$rows"
}

tmux_detached_session_receipt_member_matches() {
  local receipt="$1" member="$2" expected_ticks="$3" pgid sid actual got_pgid got_sid
  pgid="$(jq -r '.pgid // empty' <<<"$receipt")"; sid="$(jq -r '.sid // empty' <<<"$receipt")"
  [[ "$member" =~ ^[0-9]+$ && "$expected_ticks" =~ ^[0-9]+$ && "$pgid" =~ ^[0-9]+$ && "$sid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$member" 2>/dev/null || return 1
  actual="$(process_start_ticks "$member" || true)"
  [[ "$actual" == "$expected_ticks" ]] || return 1
  read -r got_pgid got_sid < <(ps -o pgid= -o sid= -p "$member" 2>/dev/null)
  [[ "$got_pgid" == "$pgid" && "$got_sid" == "$sid" ]]
}

# A numeric PGID/SID is only a locator. It becomes authority to inspect a new
# member set when an identity already authorized by the receipt brackets the
# census. That prevents a recycled leader PID from donating its new session to
# an old receipt.
tmux_detached_session_receipt_continuity_anchors() {
  local receipt="$1" trusted_members="$2" pid ticks
  pid="$(jq -r '.pid // empty' <<<"$receipt")"
  ticks="$(jq -r '.start_ticks // empty' <<<"$receipt")"
  if tmux_detached_session_receipt_member_matches "$receipt" "$pid" "$ticks"; then
    printf '%s\t%s\n' "$pid" "$ticks"
  fi
  while IFS=$'\t' read -r pid ticks; do
    [[ -n "$pid" ]] || continue
    tmux_detached_session_receipt_member_matches "$receipt" "$pid" "$ticks" \
      && printf '%s\t%s\n' "$pid" "$ticks"
  done <<<"$trusted_members"
}

# Print a member snapshot only if a receipt-proven identity was alive both
# immediately before and immediately after its census.  `trusted_members` is
# a union of earlier validated snapshots; members newly found here become
# trusted only after this function returns successfully.
tmux_detached_session_receipt_continuous_group_members() {
  local receipt="$1" trusted_members="$2" members before after shared
  before="$(tmux_detached_session_receipt_continuity_anchors "$receipt" "$trusted_members")"
  if [[ -z "$before" ]]; then
    # An identity-less observation can only prove absence.  Do not let a
    # nonempty numeric group become authority after every trusted anchor died.
    members="$(tmux_detached_session_receipt_group_members "$receipt")" || return 1
    [[ -z "$members" ]] && return 0
    return 2
  fi
  members="$(tmux_detached_session_receipt_group_members "$receipt")" || return 1
  # An empty census cannot authorize a signal, so its direct observation is
  # enough to establish gone even if its final member exits immediately after.
  [[ -z "$members" ]] && return 0
  after="$(tmux_detached_session_receipt_continuity_anchors "$receipt" "$trusted_members")"
  shared="$(awk 'NR == FNR { seen[$0] = 1; next } seen[$0] { print; exit }' \
    <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
  [[ -n "$shared" ]] || return 2
  printf '%s\n' "$members"
}

tmux_detached_session_receipt_member_union() {
  local earlier="$1" later="$2"
  awk -F $'\t' 'NF == 2 && !seen[$0]++ { print }' <<<"$earlier"$'\n'"$later"
}

tmux_detached_session_receipt_group_state() {
  local receipt="$1" members
  members="$(tmux_detached_session_receipt_continuous_group_members "$receipt" '')" || { printf 'uncertain\n'; return 2; }
  [[ -n "$members" ]] || { printf 'gone\n'; return 1; }
  printf 'live\n'; return 0
}

tmux_detached_session_receipt_signal_members() {
  local receipt="$1" signal="$2" members="$3" member ticks
  while IFS=$'\t' read -r member ticks; do
    [[ -n "$member" ]] || continue
    tmux_detached_session_receipt_member_matches "$receipt" "$member" "$ticks" || continue
    kill "-$signal" "$member" 2>/dev/null || true
  done <<<"$members"
}

tmux_kill_detached_session_receipt_if_owned() {
  local lane="$1" receipt="$2" members trusted_members _
  # The first snapshot is valid only while the receipt leader brackets it.
  # Later snapshots may extend this set, but only while an earlier identity
  # brackets their census.  Never acquire authority from PGID/SID alone.
  members="$(tmux_detached_session_receipt_continuous_group_members "$receipt" '')" || {
    warn "detached execution remains unretired: receipt identity continuity is uncertain; inspect lane '$lane' before cleanup"
    return 1
  }
  [[ -n "$members" ]] || return 0
  trusted_members="$members"
  tmux_detached_session_receipt_signal_members "$receipt" TERM "$members"
  for _ in 1 2 3 4 5; do
    sleep 0.1
    members="$(tmux_detached_session_receipt_continuous_group_members "$receipt" "$trusted_members")" || {
      warn "detached execution remains unretired: receipt identity continuity is uncertain; inspect lane '$lane' before cleanup"
      return 1
    }
    [[ -n "$members" ]] || return 0
    trusted_members="$(tmux_detached_session_receipt_member_union "$trusted_members" "$members")"
    tmux_detached_session_receipt_signal_members "$receipt" TERM "$members"
  done
  members="$(tmux_detached_session_receipt_continuous_group_members "$receipt" "$trusted_members")" || {
    warn "detached execution remains unretired after TERM: receipt identity continuity is uncertain; inspect lane '$lane' before cleanup"
    return 1
  }
  [[ -n "$members" ]] || return 0
  tmux_detached_session_receipt_signal_members "$receipt" KILL "$members"
  for _ in 1 2 3 4 5; do
    sleep 0.1
    # KILL removes every continuity anchor. An identity-less census may prove
    # only that the numeric group is empty; a nonempty result is uncertain and
    # must not trigger another signal.
    members="$(tmux_detached_session_receipt_group_members "$receipt")" || {
      warn "detached execution remains unretired after KILL: process enumeration failed; inspect lane '$lane' before cleanup"
      return 1
    }
    [[ -z "$members" ]] && return 0
  done
  warn "detached execution remains unretired after TERM/KILL; inspect lane '$lane' before cleanup"
  return 1
}

tmux_kill_pending_detached_launch_if_owned() {
  local lane="$1" pending="$2" lane_uuid launch_id pid ticks actual
  lane_uuid="$(jq -r '.lane_uuid // empty' <<<"$pending")"
  launch_id="$(jq -r '.launch_id // empty' <<<"$pending")"
  pid="$(jq -r '.pid // empty' <<<"$pending")"
  ticks="$(jq -r '.start_ticks // empty' <<<"$pending")"
  if [[ "$lane_uuid" != "$(lane_get "$lane" lane_uuid)" || ! "$launch_id" =~ ^[0-9A-Fa-f-]+$ || ! "$pid" =~ ^[0-9]+$ || ! "$ticks" =~ ^[0-9]+$ ]]; then
    warn "detached launch remains unretired: pending journal identity is invalid; inspect lane '$lane' before cleanup"
    return 1
  fi
  if kill -0 "$pid" 2>/dev/null; then
    actual="$(process_start_ticks "$pid" || true)"
    if [[ "$actual" == "$ticks" ]]; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  fi
  # A pending launch has not proven that its direct child became the recorded
  # session leader. Never infer that its descendants are gone from one PID.
  warn "detached launch remains unretired: pending launch '$launch_id' is uncertain; inspect lane '$lane' before cleanup"
  return 1
}

tmux_kill_owned_lane_detached_sessions() {
  local lane="$1" receipt pending rc=0
  while IFS= read -r pending; do
    [[ -z "$pending" ]] || tmux_kill_pending_detached_launch_if_owned "$lane" "$pending" || rc=1
  done < <(tmux_lane_pending_detached_launches "$lane")
  while IFS= read -r receipt; do
    [[ -z "$receipt" ]] || tmux_kill_detached_session_receipt_if_owned "$lane" "$receipt" || rc=1
  done < <(tmux_lane_detached_session_receipts "$lane")
  return "$rc"
}

# Escalation launches the new arm before retiring the old one.  Preserve the
# freshly-provisioned execution while retiring every older detached group.
tmux_kill_owned_lane_detached_sessions_except_execution() {
  local lane="$1" keep_execution="$2" receipt pending execution rc=0
  while IFS= read -r pending; do
    [[ -n "$pending" ]] || continue
    execution="$(jq -r '.execution // empty' <<<"$pending")"
    [[ "$execution" == "$keep_execution" ]] && continue
    tmux_kill_pending_detached_launch_if_owned "$lane" "$pending" || rc=1
  done < <(tmux_lane_pending_detached_launches "$lane")
  while IFS= read -r receipt; do
    [[ -n "$receipt" ]] || continue
    execution="$(jq -r '.execution // empty' <<<"$receipt")"
    [[ "$execution" == "$keep_execution" ]] && continue
    tmux_kill_detached_session_receipt_if_owned "$lane" "$receipt" || rc=1
  done < <(tmux_lane_detached_session_receipts "$lane")
  return "$rc"
}

tmux_lane_scope_start_marker() {
  local lane="$1" unit="$2"
  printf '%s/.scope-started-%s\n' "$(lane_dir "$lane")" "$unit"
}

# Runs inside the newly-created scope. The marker distinguishes "the scope
# started but receipt persistence failed" from "systemd-run could not create a
# scope"; only the latter may execute the original command outside a scope.
tmux_enter_lane_scope() {
  local lane="$1" unit="$2" execution="$3" marker invocation
  shift 3
  # revise/reap hold the lane operation lock on fd 9. A detached child must
  # never inherit it or it can keep the lane permanently locked after its CLI
  # parent returns.
  { exec 9>&-; } 2>/dev/null || true
  marker="$(tmux_lane_scope_start_marker "$lane" "$unit")"
  : >"$marker"
  invocation="$(systemctl --user show "$unit" -p InvocationID --value 2>/dev/null)" || return 125
  [[ -n "$invocation" ]] || return 125
  tmux_append_lane_scope_receipt "$lane" "$unit" "$invocation" "$execution" || return 125
  exec "$@"
}

tmux_write_scope_capture_record() {
  local run_dir="$1" name="$2" value="$3" tmp
  tmp="$(mktemp "$run_dir/.${name}.XXXXXX")" || return 1
  if printf '%s\n' "$value" >"$tmp" && mv "$tmp" "$run_dir/$name"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

tmux_scope_capture_startup_failed() {
  local run_dir="$1" reason="$2"
  # Both records are terminal outcomes. The status is written too so a parent
  # that races startup discovery never treats a scope-entry failure as a long
  # running provider command.
  tmux_write_scope_capture_record "$run_dir" startup "failed:$reason" || true
  tmux_write_scope_capture_record "$run_dir" status "startup-failed:125" || true
}

tmux_scope_capture_supervisor_token() {
  # `$$` deliberately names the scope supervisor shell even when this helper
  # is evaluated in a command substitution; BASHPID would name that short-lived
  # substitution instead.
  local pid="$$" start_ticks=""
  [[ -r "/proc/$pid/stat" ]] && start_ticks="$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || true)"
  printf '%s:%s\n' "$pid" "$start_ticks"
}

tmux_scope_capture_supervisor_live() {
  local pid="$1" expected_ticks="$2" actual_ticks=""
  kill -0 "$pid" 2>/dev/null || return 1
  [[ -z "$expected_ticks" ]] && return 0
  actual_ticks="$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || true)"
  [[ "$actual_ticks" == "$expected_ticks" ]]
}

tmux_replay_scope_capture_output() {
  local run_dir="$1"
  # Startup can fail before the provider has opened either capture file. Output
  # replay is observational only; it must never replace the terminal lifecycle
  # result or bypass the caller's cleanup under `set -e`.
  [[ -f "$run_dir/stdout" ]] && cat "$run_dir/stdout" || true
  [[ -f "$run_dir/stderr" ]] && cat "$run_dir/stderr" || true
  return 0
}

tmux_enter_lane_scope_and_capture() {
  local lane="$1" unit="$2" execution="$3" run_dir="$4" marker invocation rc supervisor
  shift 4
  { exec 9>&-; } 2>/dev/null || true
  marker="$(tmux_lane_scope_start_marker "$lane" "$unit")"
  if ! : >"$marker"; then
    tmux_scope_capture_startup_failed "$run_dir" "marker-write-failed"
    return 125
  fi
  invocation="$(systemctl --user show "$unit" -p InvocationID --value 2>/dev/null)" || {
    tmux_scope_capture_startup_failed "$run_dir" "invocation-unavailable"; return 125;
  }
  [[ -n "$invocation" ]] || {
    tmux_scope_capture_startup_failed "$run_dir" "invocation-empty"; return 125;
  }
  tmux_append_lane_scope_receipt "$lane" "$unit" "$invocation" "$execution" || {
    tmux_scope_capture_startup_failed "$run_dir" "receipt-persistence-failed"; return 125;
  }
  supervisor="$(tmux_scope_capture_supervisor_token)"
  tmux_write_scope_capture_record "$run_dir" startup "ready:$supervisor" || {
    tmux_scope_capture_startup_failed "$run_dir" "startup-record-write-failed"; return 125;
  }
  # A headless CLI may daemonize. Do not make its caller wait for the detached
  # child (the scope rightly stays alive for reap); wait only for the CLI's own
  # result and replay its output to the caller after the completion receipt.
  set +e
  "$@" >"$run_dir/stdout" 2>"$run_dir/stderr"
  rc=$?
  tmux_write_scope_capture_record "$run_dir" status "completed:$rc" || return 125
  return "$rc"
}

# Run one lane-owned argv command. The scope wrapper writes its receipt before
# exec. If systemd accepted the scope but receipt recording failed, do NOT run a
# second unsupervised copy: return the failure instead. If scope creation itself
# fails after preflight, run the original command and record the degraded truth.
#
  # Do not suppress core-dump diagnostics here. A lane test can deliberately
  # SIGABRT, but `ulimit -c 0` does not suppress a piped core-pattern handler;
  # it only limits the core body. `prctl(PR_SET_DUMPABLE, 0)` would suppress the
  # handler, but this wrapper owns the whole lane scope and cannot know which
  # descendant expects to abort. Applying it here would hide diagnostics for
  # unrelated crashes. A narrower test-harness boundary must make that choice.
# Args: lane cwd execution -- command [args...]
tmux_run_owned_lane_command() {
  local lane="$1" cwd="$2" execution="$3" unit marker rc=0 run_dir="" startup="" state="" supervisor_pid="" supervisor_ticks="" parent_ref="${WASPFLOW_PARENT_REF:-}"
  local -a child_environment=()
  shift 3
  [[ "${1:-}" == "--" ]] || return 2
  shift
  [[ $# -gt 0 ]] || return 2
  if [[ "$execution" == headless-revise ]]; then
    local headless_ticks
    headless_ticks="$(process_start_ticks "$$" || true)"
    [[ "$headless_ticks" =~ ^[0-9]+$ ]] && lane_set "$lane" headless_revise_pid_start_ticks "$headless_ticks"
    # Provider adapters invoke headless resumes directly, so give their login
    # shell the same hydration-only watchdog as a fresh pane. The provider runs
    # after readiness and is never subject to this startup deadline.
    if [[ "${1:-}" == bash && "${2:-}" == -lc && -n "${3:-}" ]]; then
      local headless_command="$3"
      set -- bash -c "source $(printf '%q' "$WASPFLOW_LIB/core.sh"); tmux_lane_login_shell $(printf '%q' "$lane") $(printf '%q' "$headless_command")"
    fi
  fi
  case "$execution" in
    pane|escalation:*) child_environment=("WASPFLOW_PARENT_REF=$parent_ref") ;;
  esac

  # A headless resume of a large session can otherwise run unbounded behind a
  # blocked `revise`; the bound makes it reach a terminal state (rc 124).
  if [[ "$execution" == headless-revise ]] && command -v timeout >/dev/null 2>&1; then
    local revise_timeout; revise_timeout="$(numeric_knob WASPFLOW_REVISE_HEADLESS_TIMEOUT_SECONDS 3600)"
    [[ "$revise_timeout" -eq 0 ]] || set -- timeout --kill-after=30 "$revise_timeout" "$@"
  fi

  local scope_unavailable_reason=""
  if scope_unavailable_reason="$(tmux_cgroup_scope_unavailable_reason)"; then
    warn "systemd user scopes unavailable ($scope_unavailable_reason); continuing with tmux-only supervision"
    tmux_record_lane_cgroup_fallback "$lane" "$execution" "scope-unavailable:$scope_unavailable_reason" || return 1
    ( cd "$cwd" && env "${child_environment[@]}" "PAGER=$WASPFLOW_LANE_PAGER" "GIT_PAGER=$WASPFLOW_LANE_PAGER" "$@" )
    return $?
  fi

  unit="waspflow-${lane}-$(new_uuid).scope"
  marker="$(tmux_lane_scope_start_marker "$lane" "$unit")"
  rm -f "$marker"

  # `escalation:<transition-id>` is still an interactive pane launch. Its
  # distinct receipt label binds the provisional process tree to the durable
  # transition, while its execution lifecycle remains non-blocking like an
  # ordinary pane.
  if [[ "$execution" == pane || "$execution" == escalation:* ]]; then
    ( cd "$cwd" && systemd-run --user --scope --unit="$unit" --collect --quiet -- \
        env "WASPFLOW_HOME=$WASPFLOW_HOME" "WASPFLOW_LIB=$WASPFLOW_LIB" \
        "WASPFLOW_TMUX_SESSION=$WASPFLOW_TMUX_SESSION" "PATH=$PATH" \
        "${child_environment[@]}" \
        "PAGER=$WASPFLOW_LANE_PAGER" "GIT_PAGER=$WASPFLOW_LANE_PAGER" \
        bash -c 'source "$1"; tmux_enter_lane_scope "$2" "$3" "$4" "${@:5}"' -- \
        "$WASPFLOW_LIB/core.sh" "$lane" "$unit" "$execution" "$@" ) || rc=$?
  else
    run_dir="$(mktemp -d "$(lane_dir "$lane")/.scope-run.XXXXXX")"
    # No --no-block here: it never applied to scopes, and systemd 259.9 refuses it.
    ( cd "$cwd" && systemd-run --user --scope --unit="$unit" --collect --quiet -- \
        env "WASPFLOW_HOME=$WASPFLOW_HOME" "WASPFLOW_LIB=$WASPFLOW_LIB" \
        "WASPFLOW_TMUX_SESSION=$WASPFLOW_TMUX_SESSION" "PATH=$PATH" \
        "${child_environment[@]}" \
        "PAGER=$WASPFLOW_LANE_PAGER" "GIT_PAGER=$WASPFLOW_LANE_PAGER" \
        bash -c 'source "$1"; tmux_enter_lane_scope_and_capture "$2" "$3" "$4" "$5" "${@:6}"' -- \
        "$WASPFLOW_LIB/core.sh" "$lane" "$unit" "$execution" "$run_dir" "$@" ) || rc=$?
    # A successful submission is not proof the unit started. The
    # in-scope startup record is total for expected setup outcomes: ready after
    # receipt persistence, or failed with a terminal status. The bounded wait
    # below is only for that handshake, never for a provider's normal runtime.
    local tries=0
    while [[ ! -f "$run_dir/startup" && ! -f "$run_dir/status" && "$tries" -lt 50 ]]; do
      sleep 0.1
      tries=$((tries + 1))
    done
    if [[ -f "$run_dir/status" && ! -f "$run_dir/startup" ]]; then
      state="$(<"$run_dir/status")"
      tmux_replay_scope_capture_output "$run_dir"
      rm -rf "$run_dir" "$marker"
      [[ "$state" == startup-failed:* ]] && return "${state##*:}"
      return 125
    fi
    if [[ -f "$run_dir/startup" ]]; then
      startup="$(<"$run_dir/startup")"
      if [[ "$startup" == failed:* ]]; then
        tmux_replay_scope_capture_output "$run_dir"
        rm -rf "$run_dir" "$marker"
        return 125
      fi
      [[ "$startup" == ready:* ]] || {
        rm -rf "$run_dir" "$marker"
        return 125
      }
      IFS=: read -r _ supervisor_pid supervisor_ticks <<<"$startup"
      while [[ ! -f "$run_dir/status" ]]; do
        tmux_scope_capture_supervisor_live "$supervisor_pid" "$supervisor_ticks" || {
          rm -rf "$run_dir" "$marker"
          return 125
        }
        sleep 0.1
      done
      state="$(<"$run_dir/status")"
      tmux_replay_scope_capture_output "$run_dir"
      rm -rf "$run_dir" "$marker"
      [[ "$state" == completed:* ]] || return 125
      return "${state##*:}"
    fi
    if [[ -f "$marker" ]]; then
      rm -rf "$run_dir" "$marker"
      return 125
    fi
    rm -rf "$run_dir"
  fi

  if [[ -f "$marker" ]]; then
    rm -f "$marker"
    return "$rc"
  fi

  # A request that systemd accepted but never started is ambiguous: do
  # not duplicate a command that may be about to run outside our observation.
  # A definite launch failure (nonzero systemd-run, no start marker) is the P2
  # fallback case below.
  if [[ "$execution" != pane && "$rc" -eq 0 ]]; then
    return 1
  fi

  tmux_record_lane_cgroup_fallback "$lane" "$execution" "scope-launch-failed" || return 1
  ( cd "$cwd" && env "${child_environment[@]}" "PAGER=$WASPFLOW_LANE_PAGER" "GIT_PAGER=$WASPFLOW_LANE_PAGER" "$@" )
}

# A pane command is arbitrary shell syntax assembled by a provider adapter.
# Keep parsing at this boundary, then use the argv-based launcher above for the
# actual scope and fallback lifecycle.
# Record what the hydrated lane actually resolves, rather than presenting the
# spawner's PATH as evidence about another shell. Version probing is bounded.
# A login shell can define the provider as a function or alias (a wrapper): the
# probe cannot run those, so it uses the file the login PATH resolves instead
# (arg 5, from `type -P` in that shell).
# Args: lane resolved kind spawner [login_file [spawner_version]]
tmux_lane_provider_identity() {
  local lane="$1" resolved="$2" kind="$3" spawner="$4" login_file="${5:-}" spawner_version="${6:-unknown}" version=unknown
  [[ "$kind" == file || -z "$login_file" ]] || resolved="$login_file"
  if [[ "$kind" == file || -n "$login_file" ]] && [[ -n "$resolved" ]] && command -v timeout >/dev/null 2>&1; then
    version="$(timeout --kill-after=1 2 "$resolved" --version 2>&1)" || version=unknown
  fi
  lane_set "$lane" provider_binary_path "$resolved" provider_binary_kind "$kind" provider_binary_version "$version" \
    spawner_binary_path "$spawner" spawner_binary_version "$spawner_version"
}

# Tell the spawning terminal when the lane's login shell resolved a different
# provider binary than the spawner's PATH. The identity record is written inside
# the lane's pane, where a warning would never reach the caller.
tmux_warn_provider_mismatch() {
  local lane="$1" lane_path spawner_path lane_version spawner_version
  lane_path="$(lane_get "$lane" provider_binary_path)"
  spawner_path="$(lane_get "$lane" spawner_binary_path)"
  [[ -n "$lane_path" && -n "$spawner_path" && "$lane_path" != "$spawner_path" ]] || return 0
  lane_version="$(lane_get "$lane" provider_binary_version)"
  spawner_version="$(lane_get "$lane" spawner_binary_version)"
  warn "lane '$lane' runs '$lane_path' (${lane_version:-unknown}), not the spawner's '$spawner_path' (${spawner_version:-unknown}); its login shell resolves a different binary"
}

# Bound only login-shell startup, never the provider's task. The watchdog
# watches readiness AFTER profile hydration and cleans only owned processes.
tmux_lane_login_shell() {
  local lane="$1" execution="${2:-pane}" command_text="${3:-}" ready watchdog child rc=0 seconds ticks provider identity spawner spawner_version detached=0 receipt_command lane_uuid launch_id gate child_ticks
  # Keep the historical two-argument helper call shape for direct callers.
  if [[ -z "$command_text" ]]; then command_text="$execution"; execution=pane; fi
  provider="$(lane_get "$lane" provider)"
  case "$provider" in antigravity) provider=agy ;; deepseek) provider=dsh ;; esac
  spawner="$(command -v "$provider" || true)"
  spawner_version=unknown
  if [[ -n "$spawner" && -f "$spawner" ]] && command -v timeout >/dev/null 2>&1; then
    spawner_version="$(timeout --kill-after=1 2 "$spawner" --version 2>&1 </dev/null)" || spawner_version=unknown
  fi
  identity="source $(printf '%q' "$WASPFLOW_LIB/core.sh"); tmux_lane_provider_identity \"\$@\""
  seconds="$(numeric_knob WASPFLOW_SHELL_STARTUP_TIMEOUT_SECONDS 20)"
  [[ "$seconds" -gt 0 ]] || { err "shell startup timeout must be positive"; return 1; }
  ready="$(mktemp "$(lane_dir "$lane")/.shell-ready.XXXXXX")" || return 1
  ticks=$((seconds * 10))
  [[ -n "$command_text" ]] || return 2
  receipt_command="printf ready >$(printf '%q' "$ready")"
  if command -v setsid >/dev/null 2>&1; then
    lane_uuid="$(lane_get "$lane" lane_uuid)"
    if [[ ! "$lane_uuid" =~ ^[0-9A-Fa-f-]+$ ]]; then
      lane_uuid="$(new_uuid)" && lane_set "$lane" lane_uuid "$lane_uuid" || return 1
    fi
    launch_id="$(new_uuid)" || return 1
    gate="$(mktemp -u "$(lane_dir "$lane")/.pending-detached-gate.XXXXXX")" || return 1
    # The wrapper waits behind the durable journal. Its PID remains the same
    # across exec+setsid unless setsid forks; that exceptional case fails the
    # pending-to-receipt CAS and cannot run the provider command.
    receipt_command="( source $(printf '%q' "$WASPFLOW_LIB/core.sh"); tmux_record_lane_detached_session $(printf '%q' "$lane") $(printf '%q' "$execution") \"\$\$\" \"\$(ps -o pgid= -p \"\$\$\" | tr -d ' ')\" \"\$(ps -o sid= -p \"\$\$\" | tr -d ' ')\" \"\$(process_start_ticks \"\$\$\")\" $(printf '%q' "$lane_uuid") $(printf '%q' "$launch_id") ) || exit 125; printf ready >$(printf '%q' "$ready")"
    detached=1
  fi
  local -a login_shell=(bash -lc "$receipt_command; bash -c $(printf '%q' "$identity") -- $(printf '%q' "$lane") \"\$(command -v $(printf '%q' "$provider") || true)\" \"\$(type -t $(printf '%q' "$provider") || true)\" $(printf '%q' "$spawner") \"\$(type -P $(printf '%q' "$provider") || true)\" $(printf '%q' "$spawner_version"); $command_text")
  if [[ "$detached" -eq 1 ]]; then login_shell=(bash -c 'while [[ ! -f "$1" ]]; do sleep 0.01; done; shift; exec setsid "$@"' -- "$gate" "${login_shell[@]}"); fi
  if ( : </dev/tty ) 2>/dev/null; then
    "${login_shell[@]}" </dev/tty &
  else
    "${login_shell[@]}" </dev/null &
  fi
  child=$!
  if [[ "$detached" -eq 1 ]]; then
    child_ticks="$(process_start_ticks "$child" || true)"
    if ! tmux_record_pending_detached_launch "$lane" "$lane_uuid" "$launch_id" "$execution" "$child" "$child_ticks"; then
      kill -TERM "$child" 2>/dev/null || true
      return 1
    fi
    : >"$gate"
  fi
  (
    local i
    for ((i=0; i<ticks; i++)); do
      [[ -s "$ready" || -e "$ready.done" ]] && exit 0
      sleep 0.1
    done
    [[ -s "$ready" || -e "$ready.done" ]] && exit 0
    if [[ "$execution" == escalation:* ]]; then
      err "lane '$lane': provisional login-shell hydration timed out after ${seconds}s; preserving the committed lane"
    else
      lane_set "$lane" status spawn_failed spawn_submitted false startup_blocker shell-hydration-timeout
      err "lane '$lane': login-shell hydration timed out after ${seconds}s; stopping only its owned processes"
    fi
    # Before the child has written a receipt, only the direct PID is safe.
    kill "$child" 2>/dev/null || true
    if [[ "$execution" != escalation:* ]]; then
      tmux_kill_owned_lane_scopes "$lane"
      tmux_kill_owned_lane_detached_sessions "$lane"
      tmux_kill_owned_lane_window "$lane" || true
    fi
  ) &
  watchdog=$!
  wait "$child" || rc=$?
  # Signal the watchdog by file, not PID: it may already have exited and been
  # reaped, and its PID could name an unrelated process by now.
  : >"$ready.done"
  [[ "$detached" -eq 0 ]] || rm -f "$gate"
  wait "$watchdog" 2>/dev/null || true
  rm -f "$ready" "$ready.done"
  return "$rc"
}

tmux_run_owned_lane_shell_command() {
  local lane="$1" cwd="$2" execution="$3" shell_command="$4"
  # Provider adapters already quote their single bash -lc argument. Preserve
  # that exact argument and the login environment; wrap only fresh pane starts.
  if [[ ( "$execution" == pane || "$execution" == escalation:* ) && "$shell_command" == "bash -lc "* ]]; then
    shell_command="source $(printf '%q' "$WASPFLOW_LIB/core.sh"); tmux_lane_login_shell $(printf '%q' "$lane") $(printf '%q' "$execution") ${shell_command#bash -lc }"
  fi
  tmux_run_owned_lane_command "$lane" "$cwd" "$execution" -- bash -c "$shell_command"
}

# Emit each receipt as unit<RS>InvocationID. Legacy scalar fields are read for
# compatibility with the rejected v1 experiment, but all new writes use the
# append-only array above.
tmux_lane_scope_receipts() {
  local lane="$1" sf
  sf="$(lane_state_file "$lane")"
  [[ -f "$sf" ]] || return 0
  jq -r '
    ((.cgroup_scope_receipts // []) | if type == "array" then . else [] end)
    + (if (.cgroup_scope // "") != "" and (.cgroup_scope_invocation_id // "") != ""
       then [{unit:.cgroup_scope, invocation_id:.cgroup_scope_invocation_id}] else [] end)
    | unique_by(.unit, .invocation_id)[]
    | select(.unit | type == "string")
    | select(.invocation_id | type == "string")
    | .unit + "\u001e" + .invocation_id
  ' "$sf" 2>/dev/null || true
}

# ---- derived lane liveness --------------------------------------------------
#
# A pane PID is tmux ownership metadata, not process liveness: the pane shell
# can exit while a lane-owned descendant keeps running. Scope receipts are the
# kernel-backed ownership record. Read commands therefore take one fleet-wide
# scope snapshot, then derive each lane from its recorded receipt units.
#
# Output is a JSON array so callers can pass the immutable snapshot through a
# single jq process for many lane records. A failed query is deliberately
# distinguishable from an empty, successful query: without the oracle, live
# records are unknown rather than silently assumed live or interrupted.
waspflow_active_scope_snapshot() {
  local units
  # On failure, still print a valid empty array: callers assign this output even
  # when the status is non-zero, and an empty string breaks jq --argjson. The
  # exit status alone says "query unavailable" (no systemd user session).
  command -v systemctl >/dev/null 2>&1 || { echo '[]'; return 1; }
  units="$(systemctl --user list-units --all --type=scope --state=active \
    --no-legend --plain --full 'waspflow-*.scope' 2>/dev/null)" || { echo '[]'; return 1; }
  printf '%s\n' "$units" \
    | awk 'NF && $1 ~ /^waspflow-[A-Za-z0-9._-]+\.scope$/ { print $1 }' \
    | jq -Rsc 'split("\n") | map(select(length > 0)) | unique'
}

# Shared jq definitions for the single-lane status path and batched list path.
# A scope is sufficient evidence of current liveness; the stored lifecycle
# remains historical evidence. `scope-unavailable` is a durable declaration
# that a command ran without scope supervision, so it cannot honestly appear
# live when no owned active scope is present.
waspflow_liveness_jq_defs() {
  cat <<'JQ'
def waspflow_scope_units:
  (((.cgroup_scope_receipts // []) | if type == "array" then . else [] end)
   | map(.unit? | select(type == "string")))
  + ([.cgroup_scope?] | map(select(type == "string")))
  | map(select(test("^waspflow-[A-Za-z0-9._-]+\\.scope$")))
  | unique;
def waspflow_scope_unavailable:
  ((.cgroup_fallbacks // []) | if type == "array" then . else [] end)
  | any(.[]?; (.reason? | type == "string" and startswith("scope-unavailable")));
def waspflow_derived_lifecycle($active_scopes; $scope_query_available):
  waspflow_scope_units as $units
  | if (.status // "") == "spawn_failed" then "spawn_failed"
    elif ($units | any(.[]; . as $unit | ($active_scopes | index($unit)) != null)) then "live"
    # A completed reap is authoritative once no recorded scope is active.  A
    # historical scope-unavailable fallback explains why liveness could not be
    # observed while the lane was live; it must not relabel final cleanup as
    # unknown after every owned resource was reconciled.
    elif (.status // "") == "reaped" then "reaped"
    elif ($scope_query_available | not) then "unknown"
    elif waspflow_scope_unavailable then "unknown"
    elif (.status // "") == "live" then "interrupted"
    elif (.status // "") == "" then "unknown"
    else .status
    end;
JQ
}

waspflow_derived_lane_lifecycle() {
  local record="$1" active_scopes="$2" scope_query_available="$3"
  jq -r --argjson active_scopes "$active_scopes" \
    --argjson scope_query_available "$scope_query_available" \
    "$(waspflow_liveness_jq_defs)
waspflow_derived_lifecycle(\$active_scopes; \$scope_query_available)" <<<"$record"
}

# Scope receipts are normally lane-wide. Escalation also needs to bind its
# provisional process tree to one immutable transition id for crash cleanup.
tmux_lane_scope_receipts_for_execution() {
  local lane="$1" execution="$2" sf
  sf="$(lane_state_file "$lane")"
  [[ -f "$sf" ]] || return 0
  jq -c --arg execution "$execution" '
    (.cgroup_scope_receipts // [])
    | if type == "array" then . else [] end
    | map(select(.execution == $execution and (.unit | type == "string") and (.invocation_id | type == "string")))
  ' "$sf" 2>/dev/null || printf '[]\n'
}

tmux_kill_scope_receipt_if_owned() {
  local receipt="$1" unit invocation actual
  command -v systemctl >/dev/null 2>&1 || return 0
  unit="$(jq -r '.unit // empty' <<<"$receipt" 2>/dev/null)"
  invocation="$(jq -r '.invocation_id // empty' <<<"$receipt" 2>/dev/null)"
  # Receipts are advisory cleanup authority. A malformed or forged row must
  # never be acted on, but it also must not turn reaping a valid lane into an
  # error.
  [[ "$unit" =~ ^waspflow-[A-Za-z0-9._-]+\.scope$ && "$invocation" =~ ^[A-Fa-f0-9-]+$ ]] || return 0
  actual="$(systemctl --user show "$unit" -p InvocationID --value 2>/dev/null)" || return 0
  [[ "$actual" == "$invocation" ]] || return 0
  systemctl --user kill --kill-whom=all --signal=SIGKILL "$unit" >/dev/null 2>&1 || true
  systemctl --user stop --no-block "$unit" >/dev/null 2>&1 || true
}

# Reap every receipt independently. A stale/reused unit is harmless because its
# current InvocationID must equal the recorded value before it is signalled.
tmux_kill_owned_lane_scopes() {
  local lane="$1" unit invocation
  while IFS=$'\x1e' read -r unit invocation; do
    [[ -n "$unit" && -n "$invocation" ]] || continue
    tmux_kill_scope_receipt_if_owned "$(jq -cn --arg unit "$unit" --arg invocation "$invocation" '{unit:$unit,invocation_id:$invocation}')"
  done < <(tmux_lane_scope_receipts "$lane")
  return 0
}

# Create and claim a lane window as one provider-facing operation. `-P` returns
# the exact new window id, avoiding tmux's ambiguous name lookup when duplicate
# names exist. If ownership capture fails, kill that exact id before returning.
# Args: lane cwd shell_command. Echoes the exact window id.
tmux_create_owned_lane_window() {
  local lane="$1" cwd="$2" shell_command="$3" ownership="${4:-claim}" execution="${5:-pane}" window launcher window_lock lane_uuid lane_parent_ref="" provider session_id history_limit
  # tmux panes inherit the tmux SERVER's environment, not necessarily the
  # caller's current WASPFLOW_HOME. Export the lane runtime coordinates and
  # pager policy into the pane explicitly before it sources core, or its scope
  # receipt would be written to the operator's default state directory and an
  # explicit pager override would be lost to the tmux server environment.
  lane_uuid="$(lane_get "$lane" lane_uuid)"
  if [[ ! "$lane_uuid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
    # Legacy lane records predate lane_uuid. Ownership tagging needs one, so
    # mint it now rather than creating an untagged window that cannot be claimed.
    lane_uuid="$(new_uuid)" && lane_set "$lane" lane_uuid "$lane_uuid" || return 1
  fi
  if [[ "$lane_uuid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
    lane_parent_ref="waspflow:$lane_uuid"
  fi
  launcher="export WASPFLOW_HOME=$(printf '%q' "$WASPFLOW_HOME") WASPFLOW_LIB=$(printf '%q' "$WASPFLOW_LIB") WASPFLOW_TMUX_SESSION=$(printf '%q' "$WASPFLOW_TMUX_SESSION") WASPFLOW_LANE_PAGER=$(printf '%q' "$WASPFLOW_LANE_PAGER") WASPFLOW_SHELL_STARTUP_TIMEOUT_SECONDS=$(printf '%q' "${WASPFLOW_SHELL_STARTUP_TIMEOUT_SECONDS:-20}") WASPFLOW_PARENT_REF=$(printf '%q' "$lane_parent_ref") PATH=$(printf '%q' "$PATH"); source $(printf '%q' "$WASPFLOW_LIB/core.sh"); tmux_run_owned_lane_shell_command $(printf '%q' "$lane") $(printf '%q' "$cwd") $(printf '%q' "$execution") $(printf '%q' "$shell_command")"
  # tmux chooses the next numeric window index inside the server. Concurrent
  # callers can observe the same free index and one then fails with "index in
  # use". Serialize only this allocation syscall; the panes run concurrently.
  window_lock="$(tmux_session_allocation_lock)" || return 1
  local home instance
  home="$(cd "$WASPFLOW_HOME" && pwd -P)"
  instance="$(cat "$WASPFLOW_HOME/provenance-instance-id" 2>/dev/null || true)"
  provider="$(lane_get "$lane" provider)"
  session_id="$(lane_get "$lane" session_id)"
  history_limit="$WASPFLOW_TMUX_HISTORY_LIMIT"
  if [[ -z "$history_limit" && "$WASPFLOW_TMUX_HISTORY_LIMIT_EXPLICIT" != true ]]; then
    history_limit=100000
  fi
  _tmux_allocate_lane_window() {
    local indexes next=0 index
    indexes="$(tmux list-windows -t "$WASPFLOW_TMUX_SESSION" -F '#{window_index}' 2>/dev/null | sort -n)"
    while IFS= read -r index; do
      [[ "$index" =~ ^[0-9]+$ ]] || continue
      if (( index == next )); then
        next=$((next + 1))
      elif (( index > next )); then
        break
      fi
    done <<<"$indexes"
    if [[ -n "$history_limit" && "$history_limit" != 0 ]]; then
      tmux set-window-option -t "$WASPFLOW_TMUX_SESSION:" history-limit "$history_limit"
    else
      tmux set-window-option -u -t "$WASPFLOW_TMUX_SESSION:" history-limit
    fi
    tmux new-window -d -P -F '#{window_id}' -t "$WASPFLOW_TMUX_SESSION:$next" \
      -n "$lane" -c "$cwd" "bash -c $(printf '%q' "$launcher")" \
      \; set-option -w -t "$WASPFLOW_TMUX_SESSION:$next" @waspflow_home "$home" \
      \; set-option -w -t "$WASPFLOW_TMUX_SESSION:$next" @waspflow_lane_uuid "$lane_uuid" \
      \; set-option -w -t "$WASPFLOW_TMUX_SESSION:$next" @waspflow_provider "$provider" \
      \; set-option -w -t "$WASPFLOW_TMUX_SESSION:$next" @waspflow_session_id "$session_id" \
      \; set-option -w -t "$WASPFLOW_TMUX_SESSION:$next" @waspflow_instance "$instance"
  }
  if command -v flock >/dev/null 2>&1; then
    window="$(
      (
        flock -x 9
        tmux_ensure_session >/dev/null 2>&1
        _tmux_allocate_lane_window
      ) 9>"$window_lock"
    )" || return 1
  else
    tmux_ensure_session
    window="$(_tmux_allocate_lane_window)" || return 1
  fi
  unset -f _tmux_allocate_lane_window
  [[ "$window" == @* ]] || return 1
  [[ "$ownership" == claim || "$ownership" == provisional ]] || {
    tmux kill-window -t "$window" 2>/dev/null || true
    return 1
  }
  if [[ "$ownership" == claim ]] && ! tmux_capture_lane_ownership "$lane" "$window"; then
    tmux kill-window -t "$window" 2>/dev/null || true
    return 1
  fi
  printf '%s\n' "$window"
}

# Echo a recorded window id only when it still names the same pane in the same
# tmux session. This is the ownership boundary used by park: a stale/reused
# window id must be refused, never killed.
tmux_owned_lane_window_target() {
  local lane="$1" session window pane_pid got_session got_window got_pid got_home got_uuid expected_home expected_uuid
  session="$(lane_get "$lane" tmux_session)"
  window="$(lane_get "$lane" tmux_window)"
  pane_pid="$(lane_get "$lane" tmux_pane_pid)"
  expected_home="$(cd "$WASPFLOW_HOME" && pwd -P)"
  expected_uuid="$(lane_get "$lane" lane_uuid)"
  [[ "$session" == "$WASPFLOW_TMUX_SESSION" && -n "$window" && "$pane_pid" =~ ^[0-9]+$ && -n "$expected_uuid" ]] || return 1
  IFS='|' read -r got_session got_window got_pid got_home got_uuid < <(
    tmux display-message -p -t "$window" '#{session_name}|#{window_id}|#{pane_pid}|#{@waspflow_home}|#{@waspflow_lane_uuid}' 2>/dev/null
  ) || return 1
  [[ "$got_session" == "$session" && "$got_window" == "$window" && "$got_pid" == "$pane_pid" \
    && "$got_home" == "$expected_home" && "$got_uuid" == "$expected_uuid" ]] || return 1
  printf '%s\n' "$window"
}

tmux_owned_lane_window_exists() {
  tmux_owned_lane_window_target "$1" >/dev/null
}

tmux_kill_owned_lane_window() {
  local target
  target="$(tmux_owned_lane_window_target "$1")" || return 1
  tmux kill-window -t "$target"
}

# Kill a recorded window only if it still resolves to the exact session/pane
# that an escalation transition journaled.  This is the provisional-window
# cleanup boundary; a reused tmux id is never killed on our authority.
tmux_kill_window_if_owned() {
  local ownership="$1" target
  target="$(tmux_window_if_owned "$ownership")" || return 1
  tmux kill-window -t "$target"
}

# Echo a provisional window only when it still names the exact session/pane
# journaled by an escalation transition.
tmux_window_if_owned() {
  local ownership="$1" session window pane_pid home uuid got_session got_window got_pid got_home got_uuid
  session="$(jq -r '.tmux_session // empty' <<<"$ownership" 2>/dev/null)"
  window="$(jq -r '.tmux_window // empty' <<<"$ownership" 2>/dev/null)"
  pane_pid="$(jq -r '.tmux_pane_pid // empty' <<<"$ownership" 2>/dev/null)"
  home="$(jq -r '.waspflow_home // empty' <<<"$ownership" 2>/dev/null)"
  uuid="$(jq -r '.waspflow_lane_uuid // empty' <<<"$ownership" 2>/dev/null)"
  [[ "$session" == "$WASPFLOW_TMUX_SESSION" && "$window" == @* && "$pane_pid" =~ ^[0-9]+$ \
    && "$home" == "$(cd "$WASPFLOW_HOME" && pwd -P)" && -n "$uuid" ]] || {
    err "tmux: refusing provisional cleanup with malformed ownership"
    return 1
  }
  IFS='|' read -r got_session got_window got_pid got_home got_uuid < <(
    tmux display-message -p -t "$window" '#{session_name}|#{window_id}|#{pane_pid}|#{@waspflow_home}|#{@waspflow_lane_uuid}' 2>/dev/null
  ) || return 1
  [[ "$got_session" == "$session" && "$got_window" == "$window" && "$got_pid" == "$pane_pid" \
    && "$got_home" == "$home" && "$got_uuid" == "$uuid" ]] || {
    err "tmux: refusing provisional cleanup; recorded window identity no longer matches"
    return 1
  }
  printf '%s\n' "$window"
}

tmux_send_owned_window_shell_command() {
  local ownership="$1" shell_command="$2" target
  target="$(tmux_window_if_owned "$ownership")" || return 1
  tmux send-keys -t "$target" -l -- "exec $shell_command" || return 1
  tmux send-keys -t "$target" Enter
}

# Name lookup exists only for explicit legacy adoption. Safety-critical cleanup
# otherwise uses recorded window-id + pane-pid ownership.
tmux_named_lane_window_exists() {
  tmux list-windows -t "$WASPFLOW_TMUX_SESSION" -F '#{window_name}' 2>/dev/null \
    | grep -qxF "$1"
}

# One-shot fleet inventory for bulk list/audit. Format is internal and chosen
# from validated lane-name/window-id/PID alphabets so it can be parsed without
# tmux's non-interpreted escape sequences.
tmux_fleet_snapshot() {
  tmux list-windows -t "$WASPFLOW_TMUX_SESSION" \
    -F '#{window_id}|#{window_name}|#{pane_pid}' 2>/dev/null || true
}

tmux_snapshot_has_lane() {
  local lane="$1" snapshot="$2" window pane_pid
  window="$(lane_get "$lane" tmux_window)"
  pane_pid="$(lane_get "$lane" tmux_pane_pid)"
  if [[ -n "$window" && "$pane_pid" =~ ^[0-9]+$ ]]; then
    awk -F '|' -v w="$window" -v p="$pane_pid" '$1 == w && $3 == p { found=1 } END { exit !found }' <<<"$snapshot"
  else
    awk -F '|' -v n="$lane" '$2 == n { found=1 } END { exit !found }' <<<"$snapshot"
  fi
}

# Repair a recorded tmux window id that tmux restoration (reboot, resurrect)
# changed under a still-valid lane. Recorded ownership (session + window id +
# pane pid) is the safety boundary, so a mismatch is only repaired when exactly
# one window in the lane's tmux session carries the lane's name AND its pane
# runs in the lane's cwd. Returns 0 when nothing needed repair, the window is
# gone for real, or ownership was atomically re-recorded; returns 3 when a
# same-named window exists but cannot be proven the lane's (fail closed: the
# caller must not report the lane exited and start a parallel headless resume).
tmux_reconcile_lane_window() {
  local lane="$1" session cwd matches window path home uuid provider session_id pane_command
  [[ -n "$(lane_get "$lane" tmux_window)" ]] || return 0
  tmux_owned_lane_window_exists "$lane" && return 0
  session="$(lane_get "$lane" tmux_session)"; [[ -n "$session" ]] || session="$WASPFLOW_TMUX_SESSION"
  matches="$(tmux list-windows -t "=$session" -F '#{window_id}|#{window_name}|#{pane_current_path}|#{@waspflow_home}|#{@waspflow_lane_uuid}|#{@waspflow_provider}|#{@waspflow_session_id}|#{pane_current_command}' 2>/dev/null \
    | awk -F '|' -v n="$lane" '$2 == n')"
  [[ -n "$matches" ]] || return 0
  [[ "$(wc -l <<<"$matches")" -eq 1 ]] || return 3
  IFS='|' read -r window _ path home uuid provider session_id pane_command <<<"$matches"
  if [[ -z "$home" || -z "$uuid" || "$home" != "$(cd "$WASPFLOW_HOME" && pwd -P)" \
    || "$uuid" != "$(lane_get "$lane" lane_uuid)" \
    || "$provider" != "$(lane_get "$lane" provider)" \
    || "$session_id" != "$(lane_get "$lane" session_id)" \
    || "$pane_command" == sleep || "$pane_command" == cat ]]; then
    err "tmux: lane '$lane' has no matching durable ownership tags; refusing restoration"
    return 3
  fi
  cwd="$(lane_get "$lane" cwd)"
  [[ -n "$cwd" && ( "$path" == "$cwd" || "$path" == "$cwd"/* ) ]] || return 3
  tmux_capture_lane_ownership "$lane" "$window" || return 3
  log "lane '$lane': recorded tmux window was stale; re-recorded restored window $window"
}

tmux_window_exists() {
  # New lanes use recorded ownership. Keep only unambiguous name fallback for pre-ownership
  # records so existing callers retain their historical behavior; safety-critical
  # park deliberately uses tmux_owned_lane_window_exists instead.
  if [[ -n "$(lane_get "$1" tmux_window)" ]]; then
    tmux_owned_lane_window_exists "$1" && return 0
    return 1
  fi
  tmux_window_target "$1" >/dev/null
}

# Paste literal text into a tmux pane without key-name parsing or newline
# translation. `-p -r` enables bracketed paste and preserves LF bytes; without
# it tmux turns LF into CR, which can leave a multiline task in the composer.
# Use this for prompts/messages; `tmux send-keys -- "$text"` is unreliable for
# long text and can mangle spaces or special characters.
tmux_paste_text() {
  local target="$1" text="$2" tmp buffer
  tmp="$(mktemp)"
  buffer="waspflow-$$-$RANDOM"
  printf '%s' "$text" >"$tmp"
  tmux load-buffer -b "$buffer" "$tmp"
  tmux paste-buffer -p -r -d -b "$buffer" -t "$target"
  rm -f "$tmp"
}

# Strip ANSI escapes from captured pane text for human/log consumption.
# The streaming parser shares the pipe-pane grammar so peek's live-pane path
# handles the same control sequences as saved transcripts.
strip_ansi() { perl "$WASPFLOW_ROOT/scripts/strip-ansi.pl"; }

# Does a captured pane look like it is BLOCKED on an interactive prompt that
# expects a human keystroke? These appear MID-RUN and can't be predicted per
# provider — quota/model-downgrade offers ("switch to a lesser model"),
# security-check waits ("additional verification, keep waiting?"), y/n
# confirmations, numbered menus. We DETECT and SURFACE them (so `wait` returns a
# distinct blocked state instead of stalling blind), but deliberately DO NOT
# auto-answer: guessing could downgrade the model or approve something unwanted.
# The caller answers via `revise`. Matches a question/choice STRUCTURE, not the
# bare composer `❯`, so an actively-working pane isn't flagged (and `wait` only
# calls this once it has ALSO confirmed the session log stopped growing).
# Echoes a short reason if blocked; empty (rc 1) if not. Args: pane_text
wf_pane_looks_blocked() {
  local pane="$1"
  if grep -qiE 'enter to select|type something|chat about this|ctrl\+x ctrl\+s to send now|waiting for task|interrupt.*what should claude do' <<<"$pane"; then
    echo "provider waiting for input or task recovery"; return 0
  fi
  # A numbered choice menu with a selection cursor (trust gate, downgrade offers).
  if grep -qiE '(^|\n)[[:space:]]*(❯|>|\*)?[[:space:]]*[12]\.[[:space:]]*(yes|no|continue|proceed|keep|switch|use)' <<<"$pane"; then
    echo "numbered choice prompt"; return 0
  fi
  # Explicit y/n or Enter-to-confirm gates.
  if grep -qiE '\[y/n\]|\(y/n\)|\(y/N\)|\[Y/n\]|press enter|enter to confirm|enter to continue' <<<"$pane"; then
    echo "confirm/keystroke prompt"; return 0
  fi
  # Known interactive question phrasings a human is expected to answer.
  if grep -qiE 'switch to a (lesser|smaller|different) model|approaching your (usage )?limit|additional (security|verification)|keep waiting\?|do you want to (continue|proceed|keep)|would you like to (continue|switch)' <<<"$pane"; then
    echo "interactive question awaiting input"; return 0
  fi
  return 1
}

# A startup menu is a DIFFERENT hazard from a mid-run prompt: it appears before
# our prompt has been typed, so an injected Enter does not submit the task — it
# activates whatever the menu had selected. Observed live: codex offering
# "Update available! 0.149.0 -> 0.150.1" with "Update now" preselected, which
# swallowed the Enter and started an upgrade instead of the turn.
#
# Deliberately NARROW. This gates spawn on a match, so a false positive stalls a
# spawn that would have worked. Only launch-time banners that are known to steal
# the first Enter belong here; a mid-run confirmation is wf_pane_looks_blocked's
# job. Echoes a short reason if a startup menu is showing; rc 1 if not.
# Args: pane_text
wf_pane_startup_menu() {
  local pane="$1"
  # Update/upgrade offers shown at launch, before the composer accepts input.
  if grep -qiE 'update available|new version available|a new version of .* is available|would you like to (update|upgrade)|update now' <<<"$pane"; then
    echo "startup update prompt"; return 0
  fi
  # Capacity is a passive wait, never permission to switch models. At startup
  # it still owns the keyboard, so do not inject task text or Enter into it.
  if grep -qiE 'our systems are thinking a bit more|retry with a faster model' <<<"$pane"; then
    echo "provider capacity wait"; return 0
  fi
  # Hook review is deliberately not auto-approved.
  if grep -qiE 'hook.*trust|trust.*hook|review.*hooks|do you trust the (files|authors|contents)|trust this (folder|directory|workspace)|welcome to .*!.*(get started|continue)' <<<"$pane"; then
    echo "startup trust prompt"; return 0
  fi
  return 1
}

# ---- provider adapter dispatch ---------------------------------------------
# Each provider is a file lib/providers/<provider>.sh defining shell functions
# named  <provider>_spawn  <provider>_is_idle  <provider>_revise
#        <provider>_preflight  <provider>_discover_session <provider>_mcp_policy
# core.sh sources the right one and calls through these names.
load_provider() {
  local provider="$1"
  local f="$WASPFLOW_LIB/providers/$provider.sh"
  [[ -f "$f" ]] || die "unknown provider '$provider' (no adapter at $f)"
  # shellcheck disable=SC1090
  source "$f"
  local fn
  for fn in spawn is_idle revise preflight discover_session session_resumable turn_mark valid_models mcp_policy; do
    declare -F "${provider}_${fn}" >/dev/null \
      || die "provider '$provider' adapter is missing function ${provider}_${fn}"
  done
}

# Known providers (for validation / help).
WASPFLOW_PROVIDERS=(claude codex grok antigravity qwen deepseek)
is_known_provider() {
  local p
  for p in "${WASPFLOW_PROVIDERS[@]}"; do [[ "$p" == "$1" ]] && return 0; done
  return 1
}

# Refresh runtime attestation for whatever provider owns the lane. Providers
# without a refresher (or ones that fail to load) are a silent no-op: refresh
# is evidence-gathering, never a gate.
provider_refresh_runtime_settings() {
  local lane="$1" p
  p="$(lane_get "$lane" provider)"
  [[ -n "$p" ]] || return 0
  load_provider "$p" 2>/dev/null || return 0
  declare -F "${p}_refresh_runtime_settings" >/dev/null 2>&1 || return 0
  "${p}_refresh_runtime_settings" "$lane" || true
}
