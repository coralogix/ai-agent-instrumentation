#!/bin/sh
# Coralogix Code Agents ROI hook for Cursor: machine-wide install for MDM (Jamf, Intune for macOS, Ansible).
# Run as root. Writes the hook with the endpoint and key baked in, and a system hooks.json:
#   macOS: /Library/Application Support/Cursor/{hooks.json,hooks/cursor-roi.sh}
#   Linux: /etc/cursor/{hooks.json,hooks/cursor-roi.sh}
# Usage: deploy-mdm.sh --endpoint https://ingress.<region>.coralogix.com:443 --api-key <key>
#          [--application <name>] [--subsystem <name>] [--target-dir <dir>]
# Or set CX_ENDPOINT, CX_API_KEY, CX_APPLICATION_NAME, CX_SUBSYSTEM_NAME.
# Jamf: put --endpoint=<url> and --api-key=<key> in script parameters 4 and 5.
# An existing hooks.json is never edited: if it differs from ours, the script prints the
# five entries to add and exits 1. The hook below is kept byte-for-byte in sync with
# cursor/hooks/cursor-roi.sh.

set -eu
umask 022

EP="${CX_ENDPOINT:-}"; KEY="${CX_API_KEY:-}"
APP="${CX_APPLICATION_NAME:-}"; SUB="${CX_SUBSYSTEM_NAME:-}"; TARGET_DIR=""
usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --endpoint)    shift; EP="${1:-}" ;;
    --endpoint=*)  EP="${1#*=}" ;;
    --api-key)     shift; KEY="${1:-}" ;;
    --api-key=*)   KEY="${1#*=}" ;;
    --application) shift; APP="${1:-}" ;;
    --application=*) APP="${1#*=}" ;;
    --subsystem)   shift; SUB="${1:-}" ;;
    --subsystem=*) SUB="${1#*=}" ;;
    --target-dir)  shift; TARGET_DIR="${1:-}" ;;
    --target-dir=*) TARGET_DIR="${1#*=}" ;;
    -h|--help)     usage 0 ;;
    -*) echo "Unknown option: ${1%%=*}" >&2; usage 1 >&2 ;;
    *) ;; # Jamf passes mount point, computer and user names as $1-$3
  esac
  [ $# -gt 0 ] && shift
done
[ -n "$EP" ] && [ -n "$KEY" ] || { echo "Missing --endpoint or --api-key (or CX_ENDPOINT / CX_API_KEY)." >&2; exit 1; }
case "$EP" in
  *@*) echo "The endpoint must not hold credentials." >&2; exit 1 ;;
  https://*) ;;
  http://localhost|http://localhost[:/]*|http://127.0.0.1|http://127.0.0.1[:/]*|http://\[::1\]|http://\[::1\][:/]*) ;;
  *://*) echo "The endpoint must start with https://: the API key must not travel in cleartext." >&2; exit 1 ;;
esac

if [ -z "$TARGET_DIR" ]; then
  case "$(uname -s)" in
    Darwin) TARGET_DIR="/Library/Application Support/Cursor" ;;
    *)      TARGET_DIR="/etc/cursor" ;;
  esac
fi
HOOK_FILE="$TARGET_DIR/hooks/cursor-roi.sh"
HOOKS_JSON="$TARGET_DIR/hooks.json"
mkdir -p "$TARGET_DIR/hooks"
# Every user runs this hook, so only root may own it.
if [ "$(id -u)" = 0 ]; then
  for _path in "$TARGET_DIR" "$TARGET_DIR/hooks"; do
    [ ! -L "$_path" ] || { echo "$_path is a link to another folder; remove it, then re-run." >&2; exit 1; }
    chown 0:0 "$_path"
  done
  if [ -e "$HOOKS_JSON" ] && [ -z "$(find "$HOOKS_JSON" -prune -type f -user 0)" ]; then
    echo "$HOOKS_JSON is not a file owned by root, and Cursor runs its commands for every user. Check it, then delete it or make root its owner, and re-run." >&2
    exit 1
  fi
fi
chmod 755 "$TARGET_DIR" "$TARGET_DIR/hooks"

# A private directory: another user must not be able to create these files first.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cursor-roi.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
TMP="$WORK/hook"

cat <<'CURSOR_ROI_HOOK' > "$TMP"
#!/bin/sh
# Coralogix Code Agents ROI hook for Cursor (macOS/Linux). Fill the two values below.
CX_ENDPOINT=""          # e.g. https://ingress.eu2.coralogix.com:443
CX_API_KEY=""           # Coralogix Send-Your-Data API key
CX_APPLICATION_NAME=""  # optional, default cursor
CX_SUBSYSTEM_NAME=""    # optional, default cursor-hook

# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# One span per event to <endpoint>/v1/traces; no prompts, code or file paths. Prints {}, exits 0.

HOOK_VERSION="1.0.0"
SERVICE_NAME="cursor-hook"
SOURCE_TYPE="anysphere-cursor"
AGENT_NAME="cursor"
# The time and reason of the last failed send, never the key. Deleted by the next good send.
LAST_ERROR_FILE="$HOME/.cursor/coralogix-hook-last-error.txt"

printf '{}\n'

LC_ALL=C; export LC_ALL

EP="$(printf '%s' "$CX_ENDPOINT" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
KEY="$(printf '%s' "$CX_API_KEY" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
[ -n "$EP" ] && [ -n "$KEY" ] || exit 0
case "$EP" in
  *@*) exit 0 ;;
  https://*) ;;
  http://localhost|http://localhost[:/]*|http://127.0.0.1|http://127.0.0.1[:/]*|http://\[::1\]|http://\[::1\][:/]*) ;;
  *://*) exit 0 ;; # never send the key in cleartext
  *) EP="https://$EP" ;;
esac
EP="${EP%/}"

EV="$(tr '\r\n' '  ' 2>/dev/null)"
[ -n "$EV" ] || exit 0

json_str() { # $1=key -> last string value of "key" in $EV, unescaped
  printf '%s' "$EV" \
    | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"\\\\]*\\(\\\\.[^\"\\\\]*\\)*\\)\".*/\\1/p" \
    | sed 's/\\\//\//g; s/\\"/"/g; s/\\\\/\\/g'
}

json_first() { # $1=array key -> first string element
  printf '%s' "$EV" \
    | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\\[[[:space:]]*\"\\([^\"\\\\]*\\(\\\\.[^\"\\\\]*\\)*\\)\".*/\\1/p" \
    | sed 's/\\\//\//g; s/\\"/"/g; s/\\\\/\\/g'
}

CURSOR_EVENT="$(json_str hook_event_name)"
SID="$(json_str conversation_id)"
[ -n "$SID" ] || SID="$(json_str session_id)"
# An id or email of another shape is not one: malformed input must not leak other text.
case "$SID" in ''|*[!A-Za-z0-9._:-]*) exit 0 ;; esac
[ ${#SID} -le 128 ] || exit 0

EMAIL="${CURSOR_USER_EMAIL:-}"
[ -n "$EMAIL" ] || EMAIL="$(json_str user_email)"
case "$EMAIL" in *[[:space:]\"\\\<\>,\;:]*|*@*@*) EMAIL="" ;; ?*@?*) ;; *) EMAIL="" ;; esac
[ ${#EMAIL} -le 254 ] || EMAIL=""
ROOT="${CURSOR_PROJECT_DIR:-}"
[ -n "$ROOT" ] || ROOT="$(json_first workspace_roots)"

TOOL=""; DIR="$ROOT"
case "$CURSOR_EVENT" in
  sessionStart)       HOOK="SessionStart" ;;
  beforeSubmitPrompt) HOOK="UserPromptSubmit" ;;
  stop)               HOOK="Stop" ;;
  sessionEnd)         HOOK="SessionEnd" ;;
  afterFileEdit)
    HOOK="PostToolUse"; TOOL="Edit"
    _file="$(json_str file_path)"
    [ -n "$_file" ] && [ -d "$(dirname "$_file")" ] && DIR="$(dirname "$_file")"
    ;;
  *) exit 0 ;;
esac
EV=""

TIME_NS="$(date +%s%N 2>/dev/null)"
case "$TIME_NS" in
  ''|*[!0-9]*) TIME_NS="$(perl -MTime::HiRes=time -e 'printf("%.0f", time()*1e9)' 2>/dev/null)" ;;
esac
case "$TIME_NS" in ''|*[!0-9]*) TIME_NS="$(date +%s)000000000" ;; esac

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256
  else openssl dgst -sha256 -r
  fi 2>/dev/null | cut -c1-64
}
TRACE_ID="$(printf '%s' "$SID" | sha256_hex | cut -c1-32)"
SPAN_ID="$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
[ ${#TRACE_ID} -eq 32 ] && [ ${#SPAN_ID} -eq 16 ] || exit 0

GIT_BIN=""
if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
  # /usr/bin/git is the xcode-select shim on macOS: it can pop an install dialog.
  for _cand in /opt/homebrew/bin/git /usr/local/bin/git \
    /Library/Developer/CommandLineTools/usr/bin/git \
    /Applications/*.app/Contents/Developer/usr/bin/git; do
    if [ -x "$_cand" ]; then GIT_BIN="$_cand"; break; fi
  done
  if [ -z "$GIT_BIN" ]; then
    _p="$(command -v git 2>/dev/null)"
    case "$_p" in ""|/usr/bin/git) ;; *) GIT_BIN="$_p" ;; esac
  fi
else
  GIT_BIN="$(command -v git 2>/dev/null)"
fi

git_bounded() { # git args...; stdout of git; killed after 5s
  [ -n "$GIT_BIN" ] || return 1
  _o="$(mktemp "${TMPDIR:-/tmp}/cx-git.XXXXXX")" || return 1
  # The file has no name while it holds the URL, so a killed hook leaves nothing behind.
  exec 4>"$_o"; exec 5<"$_o"; rm -f "$_o"
  # explicit: ignore a bare repository that a cloned repository carries as plain files.
  "$GIT_BIN" -c safe.bareRepository=explicit "$@" </dev/null >&4 2>/dev/null 4>&- 5<&- & _gp=$!
  ( sleep 5; kill -TERM "$_gp" 2>/dev/null ) </dev/null >/dev/null 2>&1 4>&- 5<&- & _gw=$!
  wait "$_gp" 2>/dev/null; _rc=$?
  kill -TERM "$_gw" 2>/dev/null; wait "$_gw" 2>/dev/null
  cat <&5; exec 4>&- 5<&-
  return "$_rc"
}

parse_remote() { # $1=origin URL -> sets REPO_URL REPO_NAME, no user info
  REPO_URL=""; REPO_NAME=""
  [ ${#1} -le 2048 ] || return 1
  case "$1" in
    "") return 1 ;;
    *://*)
      _scheme="${1%%://*}"
      _rest="${1#*://}"
      _authority="${_rest%%/*}"
      _host="${_authority##*@}"
      case "$_host" in
        *[?#]*) _host="${_host%%[?#]*}"; _path="" ;;
        *)
          case "$_rest" in */*) _path="/${_rest#*/}" ;; *) _path="" ;; esac
          _path="${_path%%[?#]*}"
          ;;
      esac
      case "$_scheme" in http|https|ssh|git) ;; *) return 1 ;; esac
      [ -n "$_host" ] || return 1
      REPO_URL="$_scheme://$_host$_path"
      ;;
    *:*)
      _prefix="${1%%:*}"
      _path="${1#*:}"
      _host="${_prefix##*@}"
      case "$_path" in :*) return 1 ;; esac
      case "$_prefix" in */*|*\\*) return 1 ;; esac
      [ ${#_host} -ge 2 ] || return 1
      while case "$_path" in /*) true ;; *) false ;; esac; do _path="${_path#/}"; done
      REPO_URL="ssh://$_host/$_path"
      ;;
    *) return 1 ;;
  esac
  # What is left of an unusual remote can still hold credentials.
  case "$REPO_URL" in *@*|*[[:space:]]*) REPO_URL=""; return 1 ;; esac
  case "$_host" in \[*\]|\[*\]:*) _port="${_host##*\]}"; _port="${_port#:}" ;; *:*) _port="${_host#*:}" ;; *) _port="" ;; esac
  case "$_port" in *[!0-9]*) REPO_URL=""; return 1 ;; esac
  while case "$_path" in /*) true ;; *) false ;; esac; do _path="${_path#/}"; done
  while case "$_path" in */) true ;; *) false ;; esac; do _path="${_path%/}"; done
  _path="${_path%.git}"
  case "$_path" in
    */*) _parent="${_path%/*}"; REPO_NAME="${_parent##*/}/${_path##*/}" ;;
    *)   REPO_NAME="$_path" ;;
  esac
}

json_escape() { # drops control characters
  printf '%s' "$1" | tr -d '\000-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

ATTRS=""
add_attr() { # $1=key $2=value, skipped when empty
  [ -n "$2" ] || return 0
  ATTRS="${ATTRS:+$ATTRS,}{\"key\":\"$1\",\"value\":{\"stringValue\":\"$(json_escape "$2")\"}}"
}

record_error() { # $1=reason
  [ -d "$HOME/.cursor" ] || return 0
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" 2>/dev/null >"$LAST_ERROR_FILE"
}

send_span() {
  for _var in $(env | sed -n 's/^\(GIT_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$_var"; done

  add_attr agent_name "$AGENT_NAME"
  add_attr hook_event "$HOOK"
  add_attr session_id "$SID"
  add_attr user_email "$EMAIL"
  if [ -n "$TOOL" ]; then
    add_attr tool_name "$TOOL"
    add_attr tool_success true
  fi
  if [ -n "$DIR" ] && [ -d "$DIR" ] && parse_remote "$(git_bounded -C "$DIR" remote get-url origin)"; then
    add_attr vcs_repository_url_full "$REPO_URL"
    add_attr vcs_repository_name "$REPO_NAME"
    _ref="$(git_bounded -C "$DIR" symbolic-ref --quiet HEAD)"
    [ ${#_ref} -le 1024 ] || _ref=""
    case "$_ref" in refs/heads/?*) add_attr vcs_ref_head_name "${_ref#refs/heads/}" ;; esac
  fi

  _rattrs="{\"key\":\"service.name\",\"value\":{\"stringValue\":\"$SERVICE_NAME\"}},{\"key\":\"cx.source.integration.type\",\"value\":{\"stringValue\":\"$SOURCE_TYPE\"}},{\"key\":\"cx.integration.source.version\",\"value\":{\"stringValue\":\"$HOOK_VERSION\"}}"
  _rattrs="$_rattrs,{\"key\":\"cx.application.name\",\"value\":{\"stringValue\":\"$(json_escape "${CX_APPLICATION_NAME:-cursor}")\"}}"
  _rattrs="$_rattrs,{\"key\":\"cx.subsystem.name\",\"value\":{\"stringValue\":\"$(json_escape "${CX_SUBSYSTEM_NAME:-cursor-hook}")\"}}"
  _span="{\"traceId\":\"$TRACE_ID\",\"spanId\":\"$SPAN_ID\",\"name\":\"agent_hook.$HOOK\",\"kind\":1,\"startTimeUnixNano\":\"$TIME_NS\",\"endTimeUnixNano\":\"$TIME_NS\",\"attributes\":[$ATTRS]}"
  _payload="{\"resourceSpans\":[{\"resource\":{\"attributes\":[$_rattrs]},\"scopeSpans\":[{\"scope\":{\"name\":\"$SERVICE_NAME\",\"version\":\"$HOOK_VERSION\"},\"spans\":[$_span]}]}]}"

  # A proxy would get the key in cleartext, and could not reach a local collector.
  case "$EP" in http://*) set -- --noproxy '*' ;; *) set -- ;; esac
  # curl reads the key from a file descriptor: every user can read a command line.
  _code="$(printf '%s' "$_payload" | curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
    -X POST "$EP/v1/traces" \
    -H 'Content-Type: application/json' \
    -K /dev/fd/3 "$@" \
    --data-binary @- 2>/dev/null 3<<CURL_CONFIG
header = "Authorization: Bearer $(json_escape "$KEY")"
CURL_CONFIG
)"
  _rc=$?
  case "$_rc:$_code" in
    0:2??) rm -f "$LAST_ERROR_FILE" ;;
    0:*)   record_error "HTTP $_code" ;;
    127:*) record_error "curl is not installed" ;;
    *)     record_error "curl exit $_rc" ;;
  esac
}

( trap '' HUP; send_span ) </dev/null >/dev/null 2>&1 &
exit 0
CURSOR_ROI_HOOK

# Values go through ENVIRON, so no character in the key needs escaping here.
CX_ENDPOINT="$EP" CX_API_KEY="$KEY" CX_APPLICATION_NAME="$APP" CX_SUBSYSTEM_NAME="$SUB" \
awk -v sq="'" '
  function shq(s,  r, i) {
    r = ""
    while ((i = index(s, sq)) > 0) { r = r substr(s, 1, i - 1) sq "\\" sq sq; s = substr(s, i + 1) }
    return sq r s sq
  }
  function bake(name) {
    if (!done[name] && index($0, name "=") == 1) { print name "=" shq(ENVIRON[name]); done[name] = 1; return 1 }
    return 0
  }
  bake("CX_ENDPOINT") || bake("CX_API_KEY") || bake("CX_APPLICATION_NAME") || bake("CX_SUBSYSTEM_NAME") { next }
  { print }
' "$TMP" > "$TMP.baked"
# Readable by every user: Cursor runs the hook as the signed-in user.
chmod 755 "$TMP.baked"
mv -f "$TMP.baked" "$HOOK_FILE"
echo "Installed $HOOK_FILE"

cat > "$TMP.json" <<'JSON'
{
  "version": 1,
  "hooks": {
    "sessionStart": [{ "command": "./hooks/cursor-roi.sh" }],
    "beforeSubmitPrompt": [{ "command": "./hooks/cursor-roi.sh" }],
    "afterFileEdit": [{ "command": "./hooks/cursor-roi.sh" }],
    "stop": [{ "command": "./hooks/cursor-roi.sh" }],
    "sessionEnd": [{ "command": "./hooks/cursor-roi.sh" }]
  }
}
JSON

has_all_entries() {
  for _event in sessionStart beforeSubmitPrompt afterFileEdit stop sessionEnd; do
    tr '\r\n' '  ' < "$HOOKS_JSON" | grep -q "\"$_event\"[[:space:]]*:[[:space:]]*\[[^]]*hooks/cursor-roi\.sh" || return 1
  done
}

if [ ! -e "$HOOKS_JSON" ]; then
  chmod 644 "$TMP.json"
  mv -f "$TMP.json" "$HOOKS_JSON"
  echo "Wrote $HOOKS_JSON"
elif cmp -s "$TMP.json" "$HOOKS_JSON"; then
  echo "$HOOKS_JSON already up to date"
elif has_all_entries; then
  echo "$HOOKS_JSON already references the hook; left unchanged"
else
  cat >&2 <<MSG
$HOOKS_JSON already exists and was not changed: merging JSON safely needs jq or python.
Add this entry first in each of the five events under "hooks" in that file, then re-run:
  "sessionStart":       [ { "command": "./hooks/cursor-roi.sh" }, ... ]
  "beforeSubmitPrompt": [ { "command": "./hooks/cursor-roi.sh" }, ... ]
  "afterFileEdit":      [ { "command": "./hooks/cursor-roi.sh" }, ... ]
  "stop":               [ { "command": "./hooks/cursor-roi.sh" }, ... ]
  "sessionEnd":         [ { "command": "./hooks/cursor-roi.sh" }, ... ]
The hook itself is installed at $HOOK_FILE.
MSG
  exit 1
fi
