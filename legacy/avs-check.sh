#!/bin/bash
# SPDX-FileCopyrightText: 2026 Joe Freeman joe@freemansoft.com
#
# SPDX-License-Identifier: MIT
#
# Usage: bash avs-check.sh path/to/config.json [--keep-login] [--speech ["question"]]
# --speech also asks Alexa a spoken question. Needs macOS and Node.js 18 or later.
# --keep-login saves the login, and uses the saved one next time. See below.
#
# Tests an AVS product's login and gateway access, in up to four steps:
#   1. Amazon accepts the client ID and Product ID, and gives a code to enter on its website.
#   2. Once you enter the code, Amazon logs this script in.
#   3. An Alexa gateway accepts that login.
#   4. With --speech, Alexa answers a spoken question.
#
# Normally every run asks for a new code, on purpose. Amazon also returns a refresh token, which
# could renew the login without a code, but the script neither reads nor saves one, because:
#   - This is an occasional check, so it should not leave a long-lived login on your computer.
#   - Starting over tests the whole login each time, not just a saved one.
#
# With --keep-login, the refresh token is saved in ~/.config/avs/avs-check-login.json, which only
# your user can read. It is not encrypted. Later runs with --keep-login use it and skip step 1. They
# ask for a code again if Amazon no longer accepts it, or the config is for another product.
# To forget the login, delete that file. Tokens are never printed.
usage="usage: avs-check.sh config.json [--keep-login] [--speech [question]]"
cfg="${1:?$usage}"; shift
speech=""; keep=""; question="what is two plus two"
while [ $# -gt 0 ]; do
  case "$1" in
    --keep-login) keep=1;;
    --speech) speech=1; case "${2:-}" in ""|--*) ;; *) question="$2"; shift;; esac;;
    *) echo "Unknown option: $1"; echo "$usage"; exit 2;;
  esac
  shift
done
login_file="$HOME/.config/avs/avs-check-login.json"
get() { python3 -c 'import json,sys
try: print(json.load(sys.stdin).get(sys.argv[1],""))
except Exception: print("")' "$1"; }
info() { python3 -c 'import json,sys
d=json.load(open(sys.argv[1])); print(d.get("deviceInfo",d)[sys.argv[2]])' "$cfg" "$1"; }
client=$(info clientId) && product=$(info productId) || { echo "Could not read clientId/productId"; exit 1; }
scope_data=$(python3 -c 'import json,sys
print(json.dumps({"alexa:all":{"productID":sys.argv[1],"productInstanceAttributes":{"deviceSerialNumber":"avs-check-1"}}}))' "$product")

# Reads Amazon's reply on stdin, and saves its refresh token. mkstemp makes a file that only you can read.
save_login() {
  python3 -c 'import json,os,sys,tempfile
path,client,product=sys.argv[1:]
token=json.load(sys.stdin).get("refresh_token")
if not token: sys.exit("no refresh token in the reply")
os.makedirs(os.path.dirname(path),mode=0o700,exist_ok=True)
fd,new=tempfile.mkstemp(dir=os.path.dirname(path))
with os.fdopen(fd,"w") as f: json.dump({"clientId":client,"productId":product,"refresh_token":token},f)
os.replace(new,path)' "$login_file" "$client" "$product" 2>/dev/null \
    && echo "  Login saved in $login_file" || echo "  Could not save the login."
}

# Prints the saved refresh token, or nothing if there is none for this product.
saved_login() {
  python3 -c 'import json,sys
try:
    d=json.load(open(sys.argv[1]))
    if [d["clientId"],d["productId"]]==sys.argv[2:]: print(d["refresh_token"])
except Exception: pass' "$login_file" "$client" "$product"
}

token=""
[ -n "$keep" ] && refresh=$(saved_login) || refresh=""
if [ -n "$refresh" ]; then
  r=$(curl -s -m 20 https://api.amazon.com/auth/O2/token --data-urlencode grant_type=refresh_token \
    --data-urlencode "client_id=$client" -K - <<<"data-urlencode = \"refresh_token=$refresh\"")
  token=$(get access_token <<<"$r")
  if [ -n "$token" ]; then
    echo "STEP 1 SKIPPED: using the saved login."
    echo "STEP 2 OK: Amazon renewed the saved login."
    # Amazon may replace the refresh token.
    if [ -n "$(get refresh_token <<<"$r")" ]; then save_login <<<"$r"; fi
  elif [ "$(get error <<<"$r")" = invalid_grant ]; then
    echo "Amazon no longer accepts the saved login, so a new code is needed."
  elif [ -z "$r" ]; then
    echo "STEP 2 FAILED: no reply from Amazon. Check your network. The saved login was kept."; exit 1
  else
    echo "STEP 2 FAILED: could not renew the saved login: $(get error <<<"$r"): $(get error_description <<<"$r")"; exit 1
  fi
fi

if [ -z "$token" ]; then
  r=$(curl -s -m 20 https://api.amazon.com/auth/O2/create/codepair \
    --data-urlencode response_type=device_code --data-urlencode "client_id=$client" \
    --data-urlencode scope=alexa:all --data-urlencode "scope_data=$scope_data")
  user=$(get user_code <<<"$r"); device=$(get device_code <<<"$r")
  if [ -z "$user" ]; then
    echo "STEP 1 FAILED: $(get error <<<"$r"): $(get error_description <<<"$r")"; exit 1
  fi
  echo "STEP 1 OK: Amazon accepts this product."
  echo "Open $(get verification_uri <<<"$r") and enter code: $user"

  for _ in $(seq 60); do
    sleep 10
    # Codes go in on stdin so other programs cannot see them in the process list.
    r=$(curl -s -m 20 https://api.amazon.com/auth/O2/token --data-urlencode grant_type=device_code -K - \
      <<<"data-urlencode = \"device_code=$device\"
data-urlencode = \"user_code=$user\"")
    token=$(get access_token <<<"$r"); [ -n "$token" ] && break
    e=$(get error <<<"$r")
    case "$e" in authorization_pending|slow_down|"") ;; *) echo "STEP 2 FAILED: $e: $(get error_description <<<"$r")"; exit 1;; esac
  done
  [ -n "$token" ] || { echo "STEP 2 FAILED: timed out waiting for the code"; exit 1; }
  echo "STEP 2 OK: device login works."
  if [ -n "$keep" ]; then save_login <<<"$r"; fi
fi

# Same first request SDK 3.0.0 makes. A good connection stays open, so curl times out with code 200.
# Tries every region twice, in case a new login takes a moment to register.
check_gateways() {
  local body try region code; body=$(mktemp)
  for try in 1 2; do
    for region in na eu fe; do
      : > "$body"
      code=$(curl -s --http2 -m 8 -o "$body" -w '%{http_code}' -K - \
        "https://alexa.$region.gateway.devices.a2z.com/v20160207/directives" <<<"header = \"Authorization: Bearer $1\"")
      if [ "$code" = 200 ]; then echo "STEP 3 OK: the $region gateway accepted the connection."; good_region=$region; rm -f "$body"; return 0; fi
      echo "  try $try, $region: HTTP $code $(head -c 300 "$body" | tr '\r\n' '  ')"
    done
    [ "$try" = 1 ] && sleep "${RETRY_WAIT:-20}"
  done
  rm -f "$body"; echo "STEP 3 FAILED: no gateway accepted this login."
  echo "  A 401 usually means productId does not match the Product ID in the AVS console."
  [ -n "$refresh" ] && echo "  This used the saved login. To start over, delete $login_file"
  return 1
}
check_gateways "$token" || exit 1

if [ -n "$speech" ]; then
  node "$(dirname "$0")/avs-speech-test.mjs" "$cfg" \
    "https://alexa.$good_region.gateway.devices.a2z.com" "$question" <<<"$token"
fi
