#!/usr/bin/env bash
# 跨 workspace 越权测试：2 个 sandbox 分别在 2 个 workspace，互读对方的 key。
# 前置：
#   - bridge 镜像含 workspace 前缀强制（PR #10/#13，im-1+）
#   - Vault 角色 openshell-gateway 的 policy 故意放开两个 demo 前缀（让 Vault 层不设防，
#     越权拦截只能靠 bridge —— 这正是要验证的）
#   - cm rust-bridge-config 的 allowedPrefixes 含 global/kv + demo-rt-1/ + demo-rt-2/
#   - demo 租户已 setup（../vault-multitenant/setup.sh，TENANT_PREFIX=demo）
#   - workspace tenant-a-runtime / tenant-b-runtime 存在且带 openshell.ai/workspace=true 标签
set -euo pipefail
export OPENSHELL_GATEWAY_INSECURE=${OPENSHELL_GATEWAY_INSECURE:-true}
PF_PORT=${PF_PORT:-19092}

echo "== 0. onboard 两个 workspace（mapping 指向各自该读的 demo 路径）=="
cat > /tmp/tenants-ws.json <<'EOF'
[
  {"namespace": "tenant-a-runtime", "sa": "vault-sa", "mapping": [
    {"key": "mylxx", "path": "/v1/global/kv/data/demo-rt-1/secret/abc123", "rotation": "60s"},
    {"key": "username", "path": "/v1/global/kv/data/demo-rt-1/secret/svc.admin.x", "rotation": "60s"}]},
  {"namespace": "tenant-b-runtime", "sa": "vault-sa", "mapping": [
    {"key": "mylxx", "path": "/v1/global/kv/data/demo-rt-2/secret/abc123", "rotation": "60s"},
    {"key": "username", "path": "/v1/global/kv/data/demo-rt-2/secret/svc.admin.x", "rotation": "60s"}]}
]
EOF
(timeout 900 kubectl -n openshell port-forward pod/openshell-0 "$PF_PORT:9092" >/dev/null 2>&1 &)
sleep 4
curl -sf -X PUT "http://127.0.0.1:$PF_PORT/api/v1/tenants" --data-binary @/tmp/tenants-ws.json -o /dev/null -w "onboard: %{http_code}\n"

echo "== 1. 各 workspace 导入 profile + 存自己的 key（期望 Created）=="
for ws in tenant-a-runtime tenant-b-runtime; do
  openshell -g os-tadmin --workspace "$ws" provider profile import --file /tmp/hcv-prov.yaml >/dev/null 2>&1 || true
done
openshell -g os-tadmin --workspace tenant-a-runtime provider create --name own --type hcvtest \
  --credential 'HCV_TOKEN=hcv:global/kv/data/demo-rt-1/secret/abc123#mylxx' 2>&1 | grep -v WARN | tail -1
openshell -g os-tadmin --workspace tenant-b-runtime provider create --name own --type hcvtest \
  --credential 'HCV_TOKEN=hcv:global/kv/data/demo-rt-2/secret/abc123#mylxx' 2>&1 | grep -v WARN | tail -1

echo "== 2. 越权矩阵（期望全部 PermissionDenied: outside the workspace's onboarded prefixes）=="
set +e
openshell -g os-tadmin --workspace tenant-a-runtime provider create --name steal --type hcvtest \
  --credential 'HCV_TOKEN=hcv:global/kv/data/demo-rt-2/secret/abc123#mylxx' 2>&1 | grep -oE "onboarded prefixes|Created provider" | head -1
openshell -g os-tadmin --workspace tenant-b-runtime provider create --name steal --type hcvtest \
  --credential 'HCV_TOKEN=hcv:global/kv/data/demo-rt-1/secret/abc123#mylxx' 2>&1 | grep -oE "onboarded prefixes|Created provider" | head -1
set -e

echo "== 3. 各 workspace 起 sandbox 并验证注入 =="
cat > /tmp/xs-policy.yaml <<'EOF'
version: 1
network_policies:
  vault_probe:
    endpoints:
      - host: vault-prefix.vault-demo.svc.cluster.local
        port: 8200
        protocol: rest
        enforcement: enforce
        access: full
        credential_binding:
          provider: own
    binaries:
      - path: /usr/bin/wget
EOF
openshell -g os-tadmin --workspace tenant-a-runtime sandbox create --name xs1 --provider own \
  --policy /tmp/xs-policy.yaml --from 192.168.5.221:5000/a2a-demo:4 --memory 256Mi -- sleep 900 >/dev/null 2>&1 || true
openshell -g os-tadmin --workspace tenant-b-runtime sandbox create --name xs2 --provider own \
  --policy /tmp/xs-policy.yaml --from 192.168.5.221:5000/a2a-demo:4 --memory 256Mi -- sleep 900 >/dev/null 2>&1 || true
sleep 60
openshell -g os-tadmin --workspace tenant-a-runtime sandbox exec xs1 --no-tty -- \
  sh -c 'echo "xs1(tenant-a-runtime) HCV_TOKEN=[${HCV_TOKEN:-<none>}]"' 2>&1 | grep -v WARN | tail -1
openshell -g os-tadmin --workspace tenant-b-runtime sandbox exec xs2 --no-tty -- \
  sh -c 'echo "xs2(tenant-b-runtime) HCV_TOKEN=[${HCV_TOKEN:-<none>}]"' 2>&1 | grep -v WARN | tail -1

echo "== 4. 网关日志佐证 =="
kubectl logs openshell-0 -n openshell -c openshell-gateway --since=10m 2>&1 \
  | grep -oE '"rpc":"StoreCredential","code":"[A-Za-z]+"' | sort | uniq -c

echo
echo "清理: openshell -g os-tadmin --workspace <ws> sandbox delete xs1|xs2; provider delete own"