#!/bin/bash
# SPDX-FileCopyrightText: 2026 Joe Freeman joe@freemansoft.com
#
# SPDX-License-Identifier: MIT
#
# Usage: bash avs-check.sh path/to/config.json [--speech ["question"]]
# --speech also asks Alexa a spoken question. Needs macOS and Node.js 18 or later.
# Tests an AVS product's login and gateway access. Never prints or saves tokens.
cfg="${1:?usage: avs-check.sh config.json [--speech [question]]}"
speech="$2"; question="${3:-what is two plus two}"
get() { python3 -c 'import json,sys
try: print(json.load(sys.stdin).get(sys.argv[1],""))
except Exception: print("")' "$1"; }
info() { python3 -c 'import json,sys
d=json.load(open(sys.argv[1])); print(d.get("deviceInfo",d)[sys.argv[2]])' "$cfg" "$1"; }
client=$(info clientId) && product=$(info productId) || { echo "Could not read clientId/productId"; exit 1; }
scope_data=$(python3 -c 'import json,sys
print(json.dumps({"alexa:all":{"productID":sys.argv[1],"productInstanceAttributes":{"deviceSerialNumber":"avs-check-1"}}}))' "$product")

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
  echo "  A 401 usually means productId does not match the Product ID in the AVS console."; return 1
}
check_gateways "$token" || exit 1

if [ "$speech" = --speech ]; then
  node "$(dirname "$0")/avs-speech-test.mjs" "$cfg" \
    "https://alexa.$good_region.gateway.devices.a2z.com" "$question" <<<"$token"
fi
