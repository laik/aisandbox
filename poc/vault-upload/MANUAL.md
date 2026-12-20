# 手工上传 Vault 文件到 OpenShell / Manual Vault upload

在可信 Linux 终端逐段执行。无需 ADO、`launch.py`、Vault CLI 或 CSI。示例把一个已存在的 Base64 字段还原为 `/sandbox/demo.db`。只读用户不需要创建或修改 Vault 数据。

Run each block in one trusted Linux terminal. No pipeline, launcher, Vault CLI or CSI is required. The example restores an existing base64 field to `/sandbox/demo.db`. The reader never writes to Vault KV.

**前提 / Before you start**

- 准备 Bash、kubectl、curl、jq、GNU base64、可写的 `/dev/shm` 和已登录的 OpenShell CLI。Use a signed-in CLI with sandbox create, exec and delete permissions.
- 确认当前身份能为指定 SA 调用 TokenRequest。Vault 管理员已将该 SA、命名空间、audience 绑定到只读角色。Confirm permission to mint a token for the named SA and an existing Vault role bound to that SA, namespace and audience.
- KV v2 文档的 `file` 字段必须是标准 Base64。可请数据所有者准备 [SQLite 测试数据](README.md#1-prepare-a-small-test-file-once)。For a known result, ask the data owner for that fixture. For a different file, replace the path, field, filename and final check.
- 镜像必须能在没有文件时启动。上传后才执行应用。The image must start without the file. The app runs after upload.

## 1. 确认环境 / Check the target

先启动一个独立 Bash 会话，后续命令都在其中执行。失败时会退出该会话并清理临时目录。Start a dedicated Bash session. A failed command exits this session and triggers local cleanup.

```bash
bash
```

```bash
set +x
set -euo pipefail
umask 077
kubectl config current-context
openshell gateway list
```

核对集群并替换下列示例值。SA 所在命名空间可以与 Workspace 不同。Check the cluster and edit these examples. The SA namespace and workspace can differ.

```bash
TENANT_NS=team-a
SA=vault-sa
AUDIENCE=vault
VAULT_ADDR=https://vault.example.com
AUTH_MOUNT=kubernetes
VAULT_ROLE=team-a-reader
KV_PATH=secret/data/demo/db
FIELD=file
FILE=demo.db
GATEWAY=staging
WORKSPACE=team-a
IMAGE=nvcr.io/nvidia/base/ubuntu:24.04
BOX="db-$(date +%s)"
TARGET="/sandbox/$FILE"
echo "$GATEWAY $WORKSPACE $BOX"
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox list
```

记下输出的 Sandbox 名称。以下请求使用 HTTPS。私有 CA 可设置 `export CURL_CA_BUNDLE=/path/to/ca.crt`。Keep the sandbox name for cleanup. Use your trusted CA for private TLS. For Vault Enterprise, add the namespace header below if required.

```bash
WORK=$(mktemp -d /dev/shm/vault-upload.XXXXXXXX)
trap 'rm -rf -- "$WORK"' EXIT
HEADERS="$WORK/headers"
printf '%s\n' 'Content-Type: application/json' > "$HEADERS"
# Vault Enterprise only / 仅按需启用
# printf '%s\n' 'X-Vault-Namespace: your-namespace' >> "$HEADERS"
```

## 2. 申请短期 JWT / Request a short-lived JWT

```bash
kubectl -n "$TENANT_NS" create token "$SA" \
  --audience="$AUDIENCE" --duration=10m > "$WORK/jwt"
test -s "$WORK/jwt"
echo 'TokenRequest OK'
```

不需要 `--as`。不要打印 JWT。No impersonation flag is needed. Never print the JWT.

## 3. 登录 Vault / Log in to Vault

POST 仅用于登录，返回短期 Vault Token。令牌通过文件传给 curl，避免出现在命令参数和日志中。This POST authenticates the SA. The token stays out of command arguments and logs.

```bash
jq -Rn --arg role "$VAULT_ROLE" '{role: $role, jwt: input}' < "$WORK/jwt" |
  curl -q -fsS -H "@$HEADERS" --data-binary @- \
    "$VAULT_ADDR/v1/auth/$AUTH_MOUNT/login" |
  jq -er '.auth.client_token | strings | select(length > 0) | "X-Vault-Token: " + .' \
    > "$WORK/token-header"
cat "$WORK/token-header" >> "$HEADERS"
rm -f "$WORK/jwt" "$WORK/token-header"
echo 'Vault login OK'
```

## 4. 读取并解码 / Read and decode

`KV_PATH` 包含 KV v2 的 `data/`，不包含 `/v1/`。只取选定字段。Use the KV v2 API path including `data/` and omit the leading `/v1/`. Only the selected field is decoded.

```bash
curl -q -fsS -H "@$HEADERS" "$VAULT_ADDR/v1/$KV_PATH" |
  jq -erj --arg field "$FIELD" '.data.data[$field] | strings | select(length > 0)' |
  base64 --decode > "$WORK/$FILE"
rm -f "$HEADERS"
test -s "$WORK/$FILE"
stat -c 'mode=%a bytes=%s' "$WORK/$FILE"
```

预期权限 `600`，大小大于零。请勿打印文件内容。Expect mode `600` and a nonzero byte count. Do not print the file.

## 5. 创建并上传 / Create and upload

```bash
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox create \
  --name "$BOX" --from "$IMAGE" --detach \
  --upload "$WORK/$FILE:$TARGET"
rm -f "$WORK/$FILE"
```

看到 `Files uploaded` 后继续。不要在 create 后追加应用命令。Wait for upload success. The main process starts before upload finishes, so run the workload separately.

## 6. 在 Sandbox 中验证 / Verify inside the sandbox

```bash
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox exec -n "$BOX" -- \
  sh -ec 'test -s "$1"; chmod 600 "$1"; echo "File OK"' sh "$TARGET"
```

仅针对上面的 SQLite 测试数据，预期输出 `42`。For the SQLite fixture only, expect `42`.

```bash
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox exec -n "$BOX" -- \
  python3 -c 'import sqlite3; db=sqlite3.connect("file:/sandbox/demo.db?mode=ro",uri=True); print(db.execute("SELECT id FROM sample").fetchone()[0])'
```

使用自己的镜像时，把最后一条命令中的 `python3 -c ...` 替换为应用命令，例如 `my-agent --database /sandbox/demo.db`。For your own image, replace the Python check with the application command. The uploaded copy does not rotate or sync back to Vault.

## 7. 清理 / Clean up

测试完成后执行。保留 Sandbox 时跳过删除，只执行 `exit`。若上传失败且会话已退出，请根据第 1 步记录的名称检查并删除残留 Sandbox。Delete the test sandbox when finished. To keep it, run only `exit`. After a failed upload, use the recorded gateway, workspace and sandbox name to check for a leftover sandbox.

```bash
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox delete "$BOX"
exit
```

| 失败位置 / Failure | 检查项 / Check |
| --- | --- |
| TokenRequest Forbidden | 目标 SA 的 `serviceaccounts/token` 权限 / [Named SA RBAC](ADO.md#可选授权--optional-rbac) |
| POST 400/403 | 登录路径、角色、SA 绑定及 audience / Auth mount, role, SA binding and audience |
| GET 403/404 | KV v2 路径、只读策略及 Vault 命名空间 / KV path, read policy and Vault namespace |
| jq / base64 | 字段是否存在且为标准 Base64 / Field name and encoding |
