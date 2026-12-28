#!/usr/bin/env bash
# shellcheck disable=SC2250  # unbraced $vars are consistent throughout this codebase
# huddle-rotate.sh — daily coordination bead rotation, phase A (shell atomic).
#
# Phase A (this script) performs the atomic shell work:
#   1. Acquire exclusive lock on <STATE_DIR>/rotation.lock (60s timeout)
#   2. Re-check date inside the lock (exit 0 if peer already rotated)
#   3. Create new daily bead (+ monthly if month rolled) under root
#   4. Atomically update root notes JSON with new pointers
#   5. Post "→ continued in <new-bead>" comments on old beads (best-effort)
#   6. Print phase-B handoff variables to stdout
#   7. Cursor hygiene + stale session-names.json pruning (best-effort, silent)
#
# Phase B (LLM summarization, old-bead archiving, closing) is performed by the
# dispatching subagent after reading phase A stdout.
# Dispatch template: the plugin's skills/huddle/SKILL.md §rotation.
#
# Crash-safety: steps 1-4 are the "make consistent" path. If the process dies
# between step 4 and step 5, root notes already point to the new beads — the
# system is consistent. Old bead has no summary, but the next rotation subagent
# can back-fill it before proceeding with the current rotation.
#
# Usage:
#   <huddle>/lib/huddle-rotate.sh
#   # parse key=value lines:
#   #   OLD_TODAY=<id>
#   #   OLD_MONTHLY=<id>  (only when month rolled)
#   #   OLD_MONTH=<YYYY-MM>  (only when month rolled)
#   #   NEW_TODAY=<id>
#   #   NEW_MONTHLY=<id>
#   #   ROTATION_DATE=<YYYY-MM-DD>
#
# Exits 0 with no output if rotation is not needed (peer already rotated).

set -euo pipefail

for dep in jq bd python3; do
  command -v "$dep" >/dev/null 2>&1 || {
    printf 'huddle-rotate.sh: %s not found\n' "$dep" >&2
    exit 1
  }
done

LIB_SCRIPT="$(dirname "$0")/huddle-lib.sh"
[[ -f "$LIB_SCRIPT" ]] || { printf 'huddle-rotate.sh: huddle-lib.sh not found\n' >&2; exit 1; }
# shellcheck source=huddle-lib.sh disable=SC1091
source "$LIB_SCRIPT"
STATE_DIR=$(huddle_state_dir) || { printf 'huddle-rotate.sh: not in a git checkout\n' >&2; exit 1; }

CONFIG_FILE="$STATE_DIR/config.json"
[[ -f "$CONFIG_FILE" ]] || {
  printf 'huddle-rotate.sh: not bootstrapped — run huddle-bootstrap.sh first\n' >&2
  exit 1
}

ROOT_ID=$(jq -r '.root_bead_id // ""' "$CONFIG_FILE" 2>/dev/null)
[[ -n "$ROOT_ID" ]] || { printf 'huddle-rotate.sh: config.json missing root_bead_id\n' >&2; exit 1; }

# Beads Dolt mode gates the cross-machine sync machinery. In "server" mode both
# machines share one live `dolt sql-server`, so the verified pre-pull, post-push,
# and trailing pull below are unnecessary (no divergence, no stale child counter
# to collide). In "embedded" mode they stay. Computed once in the parent and
# exported so the locked do_rotation subshell sees it.
DOLT_MODE=$(huddle_dolt_mode)

LOCK_FILE="$STATE_DIR/rotation.lock"

# Platform-detected locking — same pattern as .claude/hooks/worktree-create.sh (PP-bg45).
# lockf(1) on macOS (ships with the OS), flock(1) on Linux (util-linux).
LOCK_TOOL=""
if command -v lockf >/dev/null 2>&1; then
  LOCK_TOOL="macos"
elif command -v flock >/dev/null 2>&1; then
  LOCK_TOOL="linux"
else
  printf 'huddle-rotate.sh: neither lockf nor flock found — cannot safely rotate\n' >&2
  exit 1
fi

# The rotation body runs as an exported function so the lock covers the entire
# atomic operation. Variables needed inside are exported below.
do_rotation() {
  set -euo pipefail

  # Pull peer state before allocating any child id. A stale local child counter
  # (this machine behind the remote) would mint a colliding daily id → an
  # unmergeable Dolt conflict across machines (PP-1d51). So this pull is VERIFIED,
  # not fail-open: if it FAILS on a merge conflict, refuse to rotate rather than
  # mint the daily bead off a possibly-stale counter. Offline/unreachable stays
  # fail-open — a single active machine cannot collide, and rotation must still
  # work without a network.
  #
  # If another machine already rotated and pushed cleanly, this pull surfaces
  # today's date and we no-op below — the cross-machine equivalent of the
  # local-lock peer check.
  #
  # Note: --quiet is dropped deliberately so the conflict message is captured in
  # pull_out for the conflict check below.
  #
  # SERVER MODE: skip entirely. There is one shared DB and one child counter —
  # no divergence, no stale-counter collision, nothing to pull. The adopt-by-
  # title below (which queries that live DB) is the cross-machine guard.
  if [[ "${DOLT_MODE:-embedded}" != "server" ]]; then
    local pull_rc=0 pull_out
    pull_out=$(bd dolt pull 2>&1) || pull_rc=$?
    if [[ "$pull_rc" -ne 0 ]] && grep -qiE 'conflict|operator resolution' <<< "$pull_out"; then
      printf 'huddle-rotate.sh: beads sync has unresolved merge conflicts — refusing to rotate.\n' >&2
      printf 'Rotating now would allocate the daily bead off a possibly-stale child counter and collide across machines (see PP-1d51).\n' >&2
      printf 'Resolve the beads Dolt conflict first (bd dolt pull), then re-run rotation.\n' >&2
      exit 1
    fi
  fi

  # Re-check date inside the lock (idempotency: a peer may have rotated first).
  # Reserve `exit 0` for the explicit "already up to date" case below. Anything
  # else (bd unreachable, root bead unreadable, notes corrupted) is a hard error
  # — silently `exit 0` here would make a caller treat a broken state as
  # "successful no-op" and skip a required rotation.
  local root_json notes_str today_bead_date today
  if ! root_json=$(bd show "$ROOT_ID" --json 2>&1); then
    printf 'huddle-rotate.sh: failed to fetch root bead %s: %s\n' "$ROOT_ID" "$root_json" >&2
    exit 1
  fi
  if ! notes_str=$(printf '%s' "$root_json" | jq -r '.[0].notes // ""' 2>&1); then
    printf 'huddle-rotate.sh: failed to parse root bead JSON: %s\n' "$notes_str" >&2
    exit 1
  fi
  [[ -n "$notes_str" ]] || {
    printf 'huddle-rotate.sh: root bead has no notes — was huddle-bootstrap.sh run?\n' >&2
    exit 1
  }

  today=$(date +%F)
  # today_bead.date is a required field; if it's missing or parse fails, the
  # notes JSON is corrupted and proceeding would overwrite root pointers based
  # on an empty-string compare. Fail clearly instead.
  if ! today_bead_date=$(printf '%s' "$notes_str" | python3 -c "
import sys, json
n = json.loads(sys.stdin.read())
d = n.get('today_bead', {}).get('date', '')
if not d:
    raise SystemExit('today_bead.date missing or empty in root notes')
print(d)
" 2>&1); then
    printf 'huddle-rotate.sh: %s\n' "$today_bead_date" >&2
    exit 1
  fi

  if [[ "$today_bead_date" == "$today" ]]; then
    # Peer already rotated — no-op, exit silently
    exit 0
  fi

  # Parse current pointers from notes
  local old_today_id old_monthly_id old_month settings current_month
  old_today_id=$(printf '%s' "$notes_str" | python3 -c "
import sys, json
try:
    n = json.loads(sys.stdin.read())
    print(n.get('today_bead', {}).get('id', ''))
except Exception:
    print('')
" 2>/dev/null || echo "")
  old_monthly_id=$(printf '%s' "$notes_str" | python3 -c "
import sys, json
try:
    n = json.loads(sys.stdin.read())
    print(n.get('monthly_bead', {}).get('id', ''))
except Exception:
    print('')
" 2>/dev/null || echo "")
  old_month=$(printf '%s' "$notes_str" | python3 -c "
import sys, json
try:
    n = json.loads(sys.stdin.read())
    print(n.get('monthly_bead', {}).get('month', ''))
except Exception:
    print('')
" 2>/dev/null || echo "")
  settings=$(printf '%s' "$notes_str" | python3 -c "
import sys, json
try:
    n = json.loads(sys.stdin.read())
    default = {'n_dailies_to_inject': 2, 'day_boundary_tz': 'local', 'stale_name_cutoff_days': 14}
    print(json.dumps(n.get('settings', default)))
except Exception:
    print('{\"n_dailies_to_inject\":2,\"day_boundary_tz\":\"local\",\"stale_name_cutoff_days\":14}')
" 2>/dev/null || echo '{"n_dailies_to_inject":2,"day_boundary_tz":"local","stale_name_cutoff_days":14}')

  current_month=$(date +%Y-%m)
  local month_rolled=0
  if [[ "$old_month" != "$current_month" ]]; then
    month_rolled=1
  fi

  # Create new daily bead (orphan until root notes are updated), OR adopt one a
  # peer machine already created for today — idempotent across machines. We
  # queried after the pull above, so a peer's pushed daily is visible here.
  local new_today_id
  new_today_id=$(bd children "$ROOT_ID" --json 2>/dev/null \
    | jq -r --arg t "Huddle daily $today" \
      '[ .[] | select(.title==$t and .status!="closed") ] | sort_by(.id) | (.[0].id // "")' 2>/dev/null || echo "")
  if [[ -z "$new_today_id" ]]; then
    # NON-ephemeral (PP-9lq5): a daily must survive after it closes. Session-start
    # injects recent CLOSED dailies' descriptions, and rotation summarizes a
    # daily into the monthly. `bd purge` deletes closed ephemeral beads, so the
    # ephemeral+wisp marking (#1631) made closed dailies purge-eligible and lost
    # the day's log before it was read/summarized. Plain task beads are never
    # purge-eligible, so the coordination history is durable.
    new_today_id=$(bd create -t task \
      --parent "$ROOT_ID" \
      --title "Huddle daily $today" \
      --description "Active coordination bead for $today. Agents post updates here. At midnight rotation this bead gets a categorized summary and closes." \
      --silent)
  fi

  local new_monthly_id="$old_monthly_id"
  if [[ "$month_rolled" -eq 1 ]]; then
    new_monthly_id=$(bd children "$ROOT_ID" --json 2>/dev/null \
      | jq -r --arg t "Huddle monthly $current_month" \
        '[ .[] | select(.title==$t and .status!="closed") ] | sort_by(.id) | (.[0].id // "")' 2>/dev/null || echo "")
    if [[ -z "$new_monthly_id" ]]; then
      new_monthly_id=$(bd create -t task \
        --parent "$ROOT_ID" \
        --title "Huddle monthly $current_month" \
        --description "Monthly coordination summary for $current_month. Receives aggregated summaries of daily beads when they close." \
        --silent)
    fi
  fi

  local now
  now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

  # Build new notes JSON. Root notes hold only genuine pointers + settings now —
  # `recent_dailies` was a cache of DB state (and the source of the PP-9lq5
  # dangling pointers); readers query `bd children <root>` by title at read time
  # instead (see huddle-session-start.sh).
  local new_notes
  new_notes=$(python3 -c "
import sys, json
notes = {
    'schema_version': 1,
    'today_bead': {'id': sys.argv[1], 'date': sys.argv[2]},
    'monthly_bead': {'id': sys.argv[3], 'month': sys.argv[4]},
    'settings': json.loads(sys.argv[5]),
    'last_rotation': sys.argv[6]
}
print(json.dumps(notes))
" "$new_today_id" "$today" "$new_monthly_id" "$current_month" "$settings" "$now")

  # ATOMIC: update root notes — after this the system is consistent
  # --force: replacing the state JSON is deliberate, and bd 1.4 refuses to
  # overwrite non-empty notes without it.
  bd update "$ROOT_ID" --notes "$new_notes" --force

  # Push the new pointers so peer machines converge fast and don't double-rotate.
  # Fail-open: a transient push failure doesn't abort (pre-push + next sync catch up).
  # SERVER MODE: no-op — the update above already landed on the shared DB, so the
  # peer sees it immediately; the DoltHub bridge handles remote replication.
  if [[ "${DOLT_MODE:-embedded}" != "server" ]]; then
    bd dolt push --quiet >/dev/null 2>&1 || true
  fi

  # Post continuation comments on old beads (best-effort: failures do not abort)
  if [[ -n "$old_today_id" ]]; then
    bd comments add "$old_today_id" "→ continued in $new_today_id (rotation $today)" 2>/dev/null || true
  fi
  if [[ "$month_rolled" -eq 1 ]] && [[ -n "$old_monthly_id" ]]; then
    bd comments add "$old_monthly_id" "→ continued in $new_monthly_id (month rolled to $current_month)" 2>/dev/null || true
  fi

  # Output phase-B handoff on stdout (key=value format, one per line)
  printf 'OLD_TODAY=%s\n' "$old_today_id"
  if [[ "$month_rolled" -eq 1 ]]; then
    printf 'OLD_MONTHLY=%s\n' "$old_monthly_id"
    printf 'OLD_MONTH=%s\n' "$old_month"
  fi
  printf 'NEW_TODAY=%s\n' "$new_today_id"
  printf 'NEW_MONTHLY=%s\n' "$new_monthly_id"
  printf 'ROTATION_DATE=%s\n' "$today"
}

export -f do_rotation
export ROOT_ID STATE_DIR CONFIG_FILE DOLT_MODE

# Acquire exclusive lock and run the rotation body
case "$LOCK_TOOL" in
  macos)
    # lockf -k: keep lock file (prevents delete/recreate races).
    # -t 60: wait up to 60s (longer than PP-bg45's 30s because rotation
    # includes bd creates, not just git worktree add).
    lockf -k -t 60 "$LOCK_FILE" bash -c 'do_rotation'
    ;;
  linux)
    # flock -x: exclusive lock; -w 60: wait up to 60s.
    flock -x -w 60 "$LOCK_FILE" bash -c 'do_rotation'
    ;;
esac

# Safety-net dedup (runs in the parent shell, where huddle-lib.sh is sourced and
# huddle_reconcile_today is defined). If a peer machine created a duplicate daily
# for today inside the race window — both rotated before either pushed — collapse
# to the deterministic canonical. Silent + fail-open; no-op in the common case.
#
# Pull once more first: in the "both machines created before either pushed" race,
# the peer's duplicate may not be in our local DB yet, so without a fresh pull the
# reconcile would just no-op. Rotation is rare, so the extra pull is cheap and
# makes the safety-net materially more effective. Fail-open (offline → skip).
# SERVER MODE: skip — the reconcile already queries the one shared DB, which
# holds any peer's duplicate the instant it's created.
if [[ "$DOLT_MODE" != "server" ]]; then
  bd dolt pull --quiet >/dev/null 2>&1 || true
fi
huddle_reconcile_today || true

# --- Cursor hygiene & stale session-name pruning (best-effort, fail-open) ---
# Rotation is the natural once-a-day sweep point. Drop poll cursors not touched
# in ~14 days (worktrees long gone — 135 had accumulated) and any leftover
# session-names prune backups. Never fatal; a failure here must not fail rotation.
find "$STATE_DIR" -maxdepth 1 -name 'last-seen-*' -type f -mtime +14 -delete 2>/dev/null || true
find "$STATE_DIR" -maxdepth 1 -name 'session-names.json.pre-prune-*' -type f -delete 2>/dev/null || true
# Quiet-session nudge clocks (PP-llkj): one per session id, so they accumulate
# faster than poll cursors. A session outliving a day is already unusual; two
# days is a safe floor for "that conversation is over".
find "$STATE_DIR" -maxdepth 1 -name 'nudged-*' -type f -mtime +2 -delete 2>/dev/null || true

# Prune stale entries from machine-local session-names.json (§8.4).
# Scans huddle dailies and monthlies within `stale_name_cutoff_days` (default 14)
# for sign-offs matching "—<name>" or "—Claude-<name>" and atomically evicts
# unmatched entries. Fails open on any bd/parse error so a transient outage
# never wipes active registrations; silent on stdout to preserve Phase A's
# key=value (or empty no-op) output contract.
prune_stale_session_names() {
  local names_json="$STATE_DIR/session-names.json"
  [[ -f "$names_json" ]] || return 0

  python3 - "$STATE_DIR" "$ROOT_ID" <<'PY' >/dev/null 2>&1 || true
import datetime
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

state_dir = Path(sys.argv[1])
root_id = sys.argv[2]
names_path = state_dir / "session-names.json"

try:
    initial_map = json.loads(names_path.read_text(encoding="utf-8"))
except Exception:
    sys.exit(0)

if not isinstance(initial_map, dict) or not initial_map:
    sys.exit(0)


def run_bd_json(args: list[str]) -> tuple[bool, object]:
    try:
        proc = subprocess.run(
            ["bd", *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
        )
    except OSError:
        return False, None
    if proc.returncode != 0:
        return False, None
    raw = proc.stdout.strip()
    if not raw:
        return False, None
    try:
        return True, json.loads(raw)
    except json.JSONDecodeError:
        return False, None


cutoff_days = 14
ok_root, root_data = run_bd_json(["show", root_id, "--json"])
if ok_root and isinstance(root_data, list) and root_data and isinstance(root_data[0], dict):
    notes_raw = root_data[0].get("notes")
    if isinstance(notes_raw, str) and notes_raw.strip():
        try:
            notes_obj = json.loads(notes_raw)
            if isinstance(notes_obj, dict):
                val = notes_obj.get("settings", {}).get("stale_name_cutoff_days")
                if isinstance(val, int) and not isinstance(val, bool) and val >= 1:
                    cutoff_days = val
        except json.JSONDecodeError:
            pass

ok_children, children = run_bd_json(["children", root_id, "--json"])
if not ok_children or not isinstance(children, list):
    sys.exit(0)

today = datetime.date.today()
cutoff_date = today - datetime.timedelta(days=cutoff_days)
cutoff_iso = cutoff_date.isoformat()
cutoff_month = cutoff_date.strftime("%Y-%m")

daily_re = re.compile(r"^Huddle daily (\d{4}-\d{2}-\d{2})$")
monthly_re = re.compile(r"^Huddle monthly (\d{4}-\d{2})$")

in_window: list[dict[str, object]] = []
for child in children:
    if not isinstance(child, dict):
        continue
    title = child.get("title")
    if not isinstance(title, str):
        continue
    dm = daily_re.match(title)
    if dm and dm.group(1) >= cutoff_iso:
        in_window.append(child)
        continue
    mm = monthly_re.match(title)
    if mm and mm.group(1) >= cutoff_month:
        in_window.append(child)

# Fail-safe: a real rotated huddle always has at least today's daily bead in
# the window. Never evict if bd children returned no in-window beads.
if not in_window:
    sys.exit(0)

corpus_chunks: list[str] = []
for bead in in_window:
    desc = bead.get("description")
    if isinstance(desc, str) and desc:
        corpus_chunks.append(desc)

    notes = bead.get("notes")
    has_notes = isinstance(notes, str) and bool(notes.strip())
    if has_notes:
        corpus_chunks.append(notes)
        try:
            archived = json.loads(notes)
        except json.JSONDecodeError:
            archived = None
        if isinstance(archived, list):
            for entry in archived:
                if isinstance(entry, dict):
                    text = entry.get("text")
                    if isinstance(text, str) and text:
                        corpus_chunks.append(text)

    status = bead.get("status")
    bid = bead.get("id")
    if isinstance(bid, str) and bid and (status != "closed" or not has_notes):
        ok_comments, comments = run_bd_json(["comments", bid, "--json"])
        if not ok_comments:
            # Fail-safe: abort prune if live comments cannot be read.
            sys.exit(0)
        if comments is None:
            comments = []
        if not isinstance(comments, list):
            sys.exit(0)
        for comment in comments:
            if isinstance(comment, dict):
                text = comment.get("text")
                if isinstance(text, str) and text:
                    corpus_chunks.append(text)

corpus = "\n".join(corpus_chunks)

evict: dict[str, str] = {}
for sid, name in initial_map.items():
    if not isinstance(sid, str) or not isinstance(name, str) or not name:
        continue
    pattern = re.compile(rf"—(?:Claude-)?{re.escape(name)}(?![A-Za-z0-9_-])")
    if not pattern.search(corpus):
        evict[sid] = name

if not evict:
    sys.exit(0)

# Re-read right before writing so concurrent registrations during the scan
# are preserved untouched.
try:
    latest_mode = stat.S_IMODE(names_path.stat().st_mode)
    latest_map = json.loads(names_path.read_text(encoding="utf-8"))
except Exception:
    sys.exit(0)

if not isinstance(latest_map, dict):
    sys.exit(0)

pruned = {
    sid: val
    for sid, val in latest_map.items()
    if not (sid in evict and val == evict[sid])
}

if pruned == latest_map:
    sys.exit(0)

tmp_path: str | None = None
try:
    with tempfile.NamedTemporaryFile(
        mode="w",
        encoding="utf-8",
        dir=state_dir,
        prefix="session-names.json.tmp.",
        delete=False,
    ) as fh:
        tmp_path = fh.name
        json.dump(pruned, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.chmod(tmp_path, latest_mode)
    os.replace(tmp_path, names_path)
    tmp_path = None
finally:
    if tmp_path is not None:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
PY
}

prune_stale_session_names || true
