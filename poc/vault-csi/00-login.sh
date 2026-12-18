#!/usr/bin/env bash
# Legacy lab helper only. For staging, use openshell gateway login.
set -uo pipefail
PROF=${1:?Supply a gateway profile}
ISS=${ISS:?Set ISS to your OIDC issuer URL}
USER=${2:?Supply a username}
PASS=${PASS:?Set PASS for this lab account}
F=$HOME/.config/openshell/gateways/$PROF/oidc_token.json
[ -d "$(dirname "$F")" ] || { echo "Unknown gateway profile $PROF. Run openshell gateway add first."; exit 1; }
curl -sS -X POST "$ISS/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=openshell-cli -d username="$USER" -d password="$PASS" \
  | python3 -c '
import json,sys,time
t=json.load(sys.stdin)
if "access_token" not in t: print("ERR",t); sys.exit(1)
json.dump({"access_token":t["access_token"],"refresh_token":t["refresh_token"],
           "expires_at":int(time.time())+t["expires_in"],
           "issuer":sys.argv[1],"client_id":"openshell-cli"},open(sys.argv[2],"w"))
print("token ok, ttl",t["expires_in"])' "$ISS" "$F"
