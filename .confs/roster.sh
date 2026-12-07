#!/bin/sh
# rice roster — the list of people running this config.
#
# The roster is a plain list of one line per person:
#
#   firstname.lastname|v1.0|1730000000
#   ^ name (EPITA firstname.lastname)  ^ rice version  ^ last seen (epoch)
#
# Design rules (on purpose):
#  - NAME-BASED, not machine-based: no hostname, no IP, no email. The name is
#    the identifier people already use at EPITA.
#  - APPEND-ONLY: a person adds their own line and can update their own
#    version/last-seen. Nobody edits anyone else's line — the merge below
#    keeps the newest entry per name and never drops other people's lines.
#  - OFFLINE-FIRST: everything works with no network and no credentials.
#    ~/afs/.confs/roster is the local truth; syncing it anywhere is a separate,
#    optional step (`rice roster push`/`pull`), so a broken network can never
#    stop the rice.
#
# Commands:
#   rice roster                 show the roster
#   rice roster join [name]     add/update YOUR line (asks for the name once)
#   rice roster name <name>     change your displayed name
#   rice roster leave           remove your own line
#   rice roster path            print where the roster lives

# ---- identity ------------------------------------------------------------
# Stored separately from the roster: the roster is "who is on this config",
# the identity file is "who am I on this seat". Gitignored, never committed.
IDENTITY="$CONF/roster-identity"
ROSTER="$CONF/roster"

roster_me() {
  [ -f "$IDENTITY" ] && head -1 "$IDENTITY" 2>/dev/null
  return 0
}

# Best guess at this person's EPITA name (firstname.lastname), WITHOUT asking:
#   1. a saved identity (roster_me)
#   2. the seat login ($USER / $LOGNAME) — on a real seat that IS the student
#   3. the EPITA gitconfig seed, if it names someone
# Returns nothing when no source looks like firstname.lastname, so the caller
# can ask instead of publishing a wrong name.
roster_guess_name() {
  me=$(roster_me)
  [ -n "$me" ] && { printf '%s\n' "$me"; return 0; }
  for cand in "${USER:-}" "${LOGNAME:-}"; do
    roster_valid_name "$cand" && { printf '%s\n' "$cand"; return 0; }
  done
  # the seat seeds a gitconfig into .confs — it may carry the real name
  if [ -f "$CONF/gitconfig" ]; then
    n=$(sed -n 's/^[[:space:]]*name[[:space:]]*=[[:space:]]*//p' "$CONF/gitconfig" 2>/dev/null | head -1)
    e=$(sed -n 's/^[[:space:]]*email[[:space:]]*=[[:space:]]*//p' "$CONF/gitconfig" 2>/dev/null | head -1)
    # "firstname.lastname" as the git name, or the local part of the email
    roster_valid_name "$n" && { printf '%s\n' "$n"; return 0; }
    case "$e" in
      *@*) p=${e%%@*}
           roster_valid_name "$p" && { printf '%s\n' "$p"; return 0; } ;;
    esac
  fi
  return 0
}

roster_set_me() {
  # one line, no pipes/newlines: the name is the only thing stored
  printf '%s\n' "$1" > "$IDENTITY"
  chmod 600 "$IDENTITY" 2>/dev/null
  return 0
}

# validate a name: firstname.lastname, letters/dash/apostrophe/dot only
roster_valid_name() {
  case "$1" in
    '' | *'|'* | *' '* | *'	'*) return 1 ;;
  esac
  printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z'"'"'-]*\.[A-Za-z][A-Za-z'"'"'-]*$' ||
    return 1
  return 0
}

# the line describing THIS seat right now
roster_self_line() { # roster_self_line <name>
  _v=$(cat "$CONF/version" 2>/dev/null || echo unknown)
  printf '%s|v%s|%s\n' "$1" "$_v" "$(date +%s)"
}

# merge one line into the roster: newest wins per name, everyone else kept
roster_merge() { # roster_merge <line>
  line="$1"
  [ -n "$line" ] || return 0
  name=${line%%|*}
  ts=${line##*|}
  case "$ts" in '' | *[!0-9]*) ts=0 ;; esac
  mkdir -p "$(dirname "$ROSTER")"
  [ -f "$ROSTER" ] || : > "$ROSTER"
  _t=$(mktemp) || return 0
  # keep other people's lines as they are
  grep -v "^$name|" "$ROSTER" 2>/dev/null > "$_t"
  # and add ours (we are the newest by definition)
  printf '%s\n' "$line" >> "$_t"
  # newest first, so the file reads nicely
  sort -t'|' -k3,3nr "$_t" > "$ROSTER.tmp" 2>/dev/null &&
    mv -f "$ROSTER.tmp" "$ROSTER" || cat "$_t" > "$ROSTER"
  rm -f "$_t"
  return 0
}

roster_drop_me() {
  me=$(roster_me)
  [ -n "$me" ] || return 0
  [ -f "$ROSTER" ] || return 0
  _t=$(mktemp) || return 0
  grep -v "^$me|" "$ROSTER" 2>/dev/null > "$_t"
  mv -f "$_t" "$ROSTER"
  return 0
}

# ---- commands ------------------------------------------------------------
# ---- online sync (optional, off by default) -----------------------------
# The list can live in one place on the internet so everyone shares it.
# That needs a host that accepts anonymous writes with no account — Firebase
# Realtime Database does (free, no card); pastebin does NOT (it wants a dev
# key). Nothing is hardcoded: put the database URL in one file and it works.
#
#   echo 'https://YOUR-PROJECT-default-rtdb.firebaseio.com' \
#        > ~/afs/.confs/roster-online-url
#
# Until that file exists, `rice roster` is purely local — no network, no
# secrets, and a broken/absent endpoint can never stop the rice.
ROSTER_URL_FILE="$CONF/roster-online-url"

roster_url() {
  [ -f "$ROSTER_URL_FILE" ] || return 0
  u=$(tr -d '[:space:]' < "$ROSTER_URL_FILE" 2>/dev/null)
  case "$u" in https://*) printf '%s\n' "$u" ;; esac
  return 0
}

# publish MY line only (append/refresh mine, never touch anyone else's)
roster_push() {
  u=$(roster_url)
  [ -n "$u" ] || { echo "roster: no online endpoint — see 'rice roster help'"; return 0; }
  me=$(roster_guess_name)
  [ -n "$me" ] || { echo "roster: no name yet — rice roster join firstname.lastname" >&2; return 1; }
  line=$(roster_self_line "$me")
  key=${line%%|*}
  _t=$(mktemp) || return 0
  # read the shared list, keep everyone but me, add mine, write it back
  timeout 20 curl -sf "$u/roster.json" > "$_t" 2>/dev/null
  python3 - "$u" "$line" "$_t" <<'PY' 2>/dev/null
import json, sys, urllib.request
url, line, tmp = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    cur = json.load(open(tmp)) or {}
except Exception:
    cur = {}
if not isinstance(cur, dict):
    cur = {}
cur[line.split('|')[0]] = line
open(tmp, 'w').write(json.dumps(cur))
req = urllib.request.Request(url + '/roster.json',
                             data=open(tmp, 'rb').read(),
                             headers={'Content-Type': 'application/json'},
                             method='PUT')
with urllib.request.urlopen(req, timeout=20) as r:
    print('roster: pushed to the shared list (%s)' % r.status)
PY
  rm -f "$_t"
  return 0
}

# download the shared list into the local one (merge, never clobber)
roster_pull() {
  u=$(roster_url)
  [ -n "$u" ] || { echo "roster: no online endpoint — see 'rice roster help'"; return 0; }
  _t=$(mktemp) || return 0
  timeout 20 curl -sf "$u/roster.json" > "$_t" 2>/dev/null || {
    echo "roster: could not reach the shared list — keeping the local one" >&2
    rm -f "$_t"; return 0
  }
  python3 - "$_t" "$ROSTER" <<'PY' 2>/dev/null
import json, sys
src, dst = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(src)) or {}
except Exception:
    data = {}
rows = [v for v in data.values() if isinstance(v, str) and v.count('|') == 2]
old = set()
try:
    for l in open(dst):
        if l.count('|') == 2:
            old.add(l.strip())
except IOError:
    pass
rows = sorted(set(rows) | old,
              key=lambda r: -int(r.rsplit('|', 1)[1]) if r.rsplit('|', 1)[1].isdigit() else 0)
if rows:
    open(dst, 'w').write('\n'.join(rows) + '\n')
PY
  rm -f "$_t"
  return 0
}

roster_show() {
  if [ ! -s "$ROSTER" ]; then
    echo "roster: empty — add yourself with: rice roster join"
    return 0
  fi
  me=$(roster_me)
  echo "people running epidots ($(wc -l < "$ROSTER" | tr -d ' ')):"
  echo
  while IFS='|' read -r n v t; do
    [ -n "$n" ] || continue
    if [ "$n" = "$me" ]; then
      printf '  %-24s %-8s %s  <- you\n' "$n" "$v" \
        "$(date -d "@$t" '+%Y-%m-%d' 2>/dev/null || echo '?')"
    else
      printf '  %-24s %-8s %s\n' "$n" "$v" \
        "$(date -d "@$t" '+%Y-%m-%d' 2>/dev/null || echo '?')"
    fi
  done < "$ROSTER"
  return 0
}