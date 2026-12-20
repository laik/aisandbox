# Start an application with a Vault file (no CSI)

**[完全手工操作 / Manual terminal walkthrough](MANUAL.md)** — kubectl + curl + jq + base64 + OpenShell. No pipeline or launcher required.

[Azure DevOps 部署指南 / Azure DevOps walkthrough](ADO.md) · [Pipeline YAML](azure-pipelines.yml)

## ADO 快速开始 / ADO quick start

1. 确认 Agent 能为指定 SA 申请短期 JWT，Vault 角色只读目标文档。Confirm TokenRequest access for the named SA and read access to the Vault document.
2. 按 [手动验证 / Manual check](ADO.md#手动验证--manual-check) 在 Agent 上试跑。The SQLite fixture should return `42`.
3. 修改 [Pipeline](azure-pipelines.yml) 的 `pool.name` 和 `env`，在 Azure DevOps 手动运行。Set the agent pool and environment, then queue a manual run. Expect `PASS`.
4. 验证后按日志里的名称删除测试 Sandbox。Delete the test sandbox using the name in the job log.

**启动顺序 / Startup order** — `create --detach --upload` → `sandbox exec`. 镜像主进程启动时文件还未就绪。The image must start without the file.

## How it works

A trusted launcher reads one base64 field from Vault KV v2, decodes it on the launcher, uploads the file to a fresh OpenShell sandbox and starts your command. No change to Gateway or OCB is required.

**Timing matters.** OpenShell starts its main process before the upload finishes. Use an image that stays running without the file. This example starts SQLite with `sandbox exec` after `sandbox create --detach --upload` succeeds. If the image entrypoint needs the file immediately, use a [CSI volume](../vault-csi/README.md) or a platform-managed init container and shared volume.

## 1. Prepare a small test file once

Ask the Vault owner to store a consistent, closed SQLite snapshot as a **single-line standard base64** field. The following optional fixture creates a new test document only. Run it with Python 3 and an authenticated Vault CLI on the owner's machine. Do not use an existing production path.

```bash
python3 - <<'PY'
import base64, sqlite3, subprocess, tempfile
from pathlib import Path
with tempfile.TemporaryDirectory() as d:
    db = Path(d) / "demo.db"
    con = sqlite3.connect(db)
    con.execute("CREATE TABLE sample(id INTEGER)")
    con.execute("INSERT INTO sample VALUES (42)")
    con.commit()
    con.close()
    encoded = Path(d) / "db.b64"
    encoded.write_bytes(base64.b64encode(db.read_bytes()))
    subprocess.run(["vault", "kv", "put", "-mount=secret", "-cas=0",
                    "demo/db", "file=@" + str(encoded)], check=True)
PY
```

The Vault owner binds role `file-reader` to service account `file-reader` in namespace `upload-demo` with audience `vault` and a short token TTL. Only this permission is needed in Vault.

```hcl
path "secret/data/demo/db" { capabilities = ["read"] }
```

## 2. Run the launcher

Use a trusted Linux machine with Python 3.9+, writable `/dev/shm`, kubectl and a signed-in OpenShell CLI. Check your Kubernetes context and Gateway first. Run from `poc/vault-upload`. Replace the example values with the settings your operators provide.

```bash
export GATEWAY=staging WORKSPACE=team-a BOX=sqlite-demo
export IMAGE=nvcr.io/nvidia/base/ubuntu:24.04
export VAULT_ADDR=https://vault.example.com VAULT_ROLE=file-reader
export SA_NS=upload-demo SA=file-reader AUDIENCE=vault
export KV_PATH=secret/data/demo/db FIELD=file FILENAME=demo.db

python3 launch.py python3 -c '
import sqlite3
db = sqlite3.connect("file:/sandbox/demo.db?mode=ro", uri=True)
print(db.execute("SELECT id FROM sample").fetchone()[0])
'
```

Expect **42**. For your application, use a fresh sandbox name, change the field and filename, and replace everything after `python3 launch.py` with your command, for example `my-client --key /sandbox/client.key`. The command must exist in your image. The launcher stays attached until it exits.

Delete the sandbox when finished, including after a failed upload that created a sandbox.

```bash
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox delete "$BOX"
```

## Authentication and boundaries

- Prefer a launcher Pod with a short-lived projected service account token scoped to Vault. Set `JWT_FILE` to its mounted path to skip kubectl. Otherwise the launcher uses [kubectl create token](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_create/kubectl_create_token/) with a requested duration of ten minutes. The caller needs `create` on `serviceaccounts/token` for the selected account in its namespace. Kubernetes `--as` impersonation alone supplies no JWT to [Vault Kubernetes auth](https://developer.hashicorp.com/vault/docs/auth/kubernetes).
- The launcher reads plaintext. The app and other processes running as the same sandbox user can read the uploaded copy. Only use a trusted image and workspace. Never expose arbitrary service account, path or workspace selection to tenants through a privileged launcher. Bind these values to approved identities server-side.
- Set `AUTH_MOUNT` if your Kubernetes auth mount differs from `kubernetes`, `VAULT_CACERT` for a private CA, or `VAULT_NAMESPACE` for Vault Enterprise. Only loopback test tunnels may use HTTP.
- This is a one-time copy. There is no automatic rotation or write-back. Use small files that fit Vault request and storage limits. Base64 adds about one third. Use object storage for large databases. The private staging directory is removed on normal exit or a handled failure. A killed launcher may leave a file behind.

## Local verification

OpenShell CLI 0.1.7 and Vault 1.20.1, isolated dev Vault, synthetic SQLite fixture. The fixture owner configured Vault separately. The launcher used Kubernetes login and read-only Vault access.

| Check | Observed |
| --- | --- |
| Restricted launcher account | Could request a token for the reader, could not request one for a second account or read Kubernetes Secrets |
| File input via JWT_FILE | Passed with a short-lived TokenRequest JWT saved to a file. Pod projection itself was not tested |
| SQLite transfer | 8 KiB, matching SHA-256 before and after, mode 0600, query returned 42 |
| Unapproved Vault path | HTTP 403 before sandbox creation |
| Invalid base64 or empty value | Stopped before sandbox creation |
