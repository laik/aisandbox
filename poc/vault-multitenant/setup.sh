#!/usr/bin/env bash
# 模拟 onboarding：3 个 namespace、同名 SA vault-sa、各自不同的 Vault role/policy。
# 产出: config.json（含 3 个 SA token），供 go 验证程序使用。
# 用法: TENANT_PREFIX=demo bash setup.sh   （需要 kubectl + 能 exec 进 vault pod）
# 租户 namespace 为 ${TENANT_PREFIX}-rt-1/2/3，Vault role 名 = namespace 名
set -euo pipefail
CTX=${CTX:-k8s-221}
PREFIX=${TENANT_PREFIX:-demo}
K="kubectl --context $CTX"
VP=$($K -n vault-demo get pods -o name | grep -m1 '^pod/vault-' | cut -d/ -f2)   # vault 本体（非 prefix）
VT() { $K -n vault-demo exec "$VP" -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root sh -c "$1"; }
AUD=https://kubernetes.default.svc.cluster.local
MOUNT=global/kv

NS_LIST="${PREFIX}-rt-1 ${PREFIX}-rt-2 ${PREFIX}-rt-3"

echo "== 1. namespace + SA vault-sa + token =="
TOKENS=""
for ns in $NS_LIST; do
  $K create ns "$ns" >/dev/null 2>&1 || true
  $K -n "$ns" create sa vault-sa >/dev/null 2>&1 || true
  TOK=$($K -n "$ns" create token vault-sa --audience="$AUD" --duration=24h)
  TOKENS="$TOKENS$TOK"$'\n'
  echo "   $ns vault-sa -> token(${#TOK} chars)"
done

echo "== 2. Vault: KV mount $MOUNT =="
VT "vault kv metadata list $MOUNT >/dev/null 2>&1 || vault secrets enable -path=$MOUNT -version=2 kv" || true

echo "== 3. per-tenant policy + role（同名 SA、不同 role）=="
i=1
for ns in $NS_LIST; do
  role="$ns"   # role 名 = namespace 名，Go 程序直接拿 namespace 当 role
  VT "vault policy write $role - <<EOF
path \"$MOUNT/data/$ns/*\" { capabilities = [\"read\"] }
EOF" >/dev/null
  VT "vault write auth/kubernetes/role/$role \
      bound_service_account_names=vault-sa \
      bound_service_account_namespaces=$ns \
      audience=$AUD token_ttl=1h policies=$role" >/dev/null
  echo "   role $role -> SA vault-sa @ $ns (policy $role)"
  i=$((i+1))
done

echo "== 4. 种子密钥（每租户同 key 不同值）=="
i=1
for ns in $NS_LIST; do
  VT "vault kv put $MOUNT/$ns/secret/svc.admin.x username=admin-$ns" >/dev/null
  VT "vault kv put $MOUNT/$ns/secret/abc123 mylxx=lxx-$ns-v$i" >/dev/null
  echo "   seeded $ns"
  i=$((i+1))
done

echo "== 5. 生成 config.json =="
{
  echo '['
  i=1
  for ns in $NS_LIST; do
    TOK=$(echo "$TOKENS" | sed -n "${i}p")
    [ "$i" -gt 1 ] && echo ','
    cat <<EOF
  {
    "namespace": "$ns",
    "sa": "vault-sa",
    "token": "$TOK",
    "mapping": [
      {"key": "username", "path": "/v1/$MOUNT/data/$ns/secret/svc.admin.x", "rotation": "10s"},
      {"key": "mylxx",    "path": "/v1/$MOUNT/data/$ns/secret/abc123",       "rotation": "10s"}
    ]
  }
EOF
    i=$((i+1))
  done
  echo ']'
} > "$(dirname "$0")/config.json"
echo "   config.json 已生成"