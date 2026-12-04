#!/bin/sh
last=$(kubectl -n vault-demo exec deploy/vault -- sh -c 'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv get -field=value secret/myapp/token' 2>/dev/null)
echo "$(date -u +%T) watcher start, last=$last"
while :; do
  cur=$(kubectl -n vault-demo exec deploy/vault -- sh -c 'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv get -field=value secret/myapp/token' 2>/dev/null)
  if [ "$cur" != "$last" ] && [ -n "$cur" ]; then
    echo "$(date -u +%T) vault value changed: $last -> $cur, pushing provider update"
    openshell --gateway k8s-221 --workspace tenant-b-runtime provider update bridge-ref \
      --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/token#value' --wait --timeout 60 2>&1 | grep -E "Installed|Wait" | tail -2
    last=$cur
  fi
  sleep 10
done
