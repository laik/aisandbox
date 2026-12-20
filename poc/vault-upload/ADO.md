# Azure DevOps → Vault → OpenShell

[不使用流水线，完全手工操作 / Manual steps without a pipeline](MANUAL.md)

[中文](#中文) · [English](#english) · [Pipeline YAML](azure-pipelines.yml) · [Launcher](launch.py)

## 中文

**目标**　在可信 Linux Agent 上运行一条手动流水线。它用 Kubernetes 身份从 Vault 只读获取一个 Base64 文件，上传到新 Sandbox，最后在 Sandbox 内执行 SQLite 查询。无需 CSI、Vault CLI、Vault 管理员令牌或 Kubernetes Secret 读取权限。

### 1. 首次运行前确认权限

- 平台管理员为 Agent 配置专用 kubeconfig。流水线身份仅需在目标命名空间对指定 SA 的 `serviceaccounts/token` 执行 `create`。这是代表该账号申请令牌的权限，请使用低权限专用 SA。下方有可选 RBAC 示例。
- Vault 管理员确认已启用 Kubernetes Auth，角色绑定正确的 SA 名称、命名空间和 audience。KV v2 只需对指定文档授予 `read`。登录使用 POST，不修改 KV。若网络策略只允许 GET，须先解决登录接口的访问问题。
- 请数据所有者准备测试文件，使用 [README 第 1 步](README.md#1-prepare-a-small-test-file-once) 生成含 `sample` 表和数值 `42` 的 SQLite 文件，存入 `secret/data/demo/db` 的 `file` 字段。生产已有文件时跳过造数，并替换验证命令。流水线本身不写 Vault。
- Agent 需要 Python 3.9+、kubectl、已登录目标 Gateway 的 OpenShell CLI、可写的 `/dev/shm`，并能访问 Kubernetes、Vault 和 Gateway。OpenShell 身份需具备目标 Workspace 的创建和执行权限，清理还需删除权限。按租户隔离 Agent 和审批权限，禁止未审核分支使用这些身份。

### 2. 在 Agent 上验证

用实际运行 Agent 的系统账号执行下方共用命令。确认当前集群、Gateway 和 Workspace 正确。令牌预检成功时只显示 `TokenRequest OK`，拿到的 JWT 会被丢弃。手动试跑和流水线都会自行申请新 JWT。

### 3. 配置 ADO

1. 把本目录中的 `launch.py` 和 `azure-pipelines.yml` 放到受保护仓库的 `poc/vault-upload/`。保持目录结构。
2. 打开 [YAML](azure-pipelines.yml)，把 `pool.name` 改为可信 Agent 池名称，按下表修改 `env`。不要将令牌、密码或 kubeconfig 内容写入 YAML。限制谁可以改动或运行该流水线。
3. 在 Azure DevOps 选择 **Pipelines → New pipeline → 代码仓库 → Existing Azure Pipelines YAML file**，选择受保护分支和 `/poc/vault-upload/azure-pipelines.yml`。保存并手动运行。
4. 查看日志中的 Sandbox 名称和 `PASS`。这表示文件已经解码、上传，并在 Sandbox 内按只读模式查询成功。示例保留 Sandbox，验证后执行下方清理命令。

### 4. 换成自己的应用

保留 YAML 的环境检查，把从 `python3 poc/vault-upload/launch.py` 开始的整段 SQLite 命令替换成下方应用示例，同时修改镜像、文件字段及文件名。镜像需要包含 `sh`、`chmod` 和应用程序，且能在没有目标文件时先启动。上传在主进程启动后完成，应用由 `sandbox exec` 启动。流水线会等待该命令退出，常驻服务须另行设计启动和健康检查。

## English

**Goal** Run a manual pipeline on a trusted Linux agent. It authenticates with Kubernetes, reads one base64 field from Vault, uploads the decoded file and queries SQLite in a fresh sandbox. No CSI, Vault CLI, Vault admin token or Kubernetes Secret read permission is required.

### 1. Confirm access once

- Have the platform owner configure a dedicated kubeconfig. Grant the pipeline identity `create` on `serviceaccounts/token` for the named SA in the target namespace. This permits minting tokens as that identity. Use a dedicated low-privilege account. An optional RBAC example follows.
- Ask the Vault owner to check the Kubernetes auth mount and role binding for the SA name, namespace and audience. The KV v2 policy needs only `read` on the document. Login uses POST and leaves KV unchanged. A GET-only network proxy must also permit the login endpoint.
- Ask the data owner to prepare [the SQLite fixture](README.md#1-prepare-a-small-test-file-once) with a `sample` table containing `42`, stored in the `file` field at `secret/data/demo/db`. For an existing file, skip fixture creation and change the verification command. The pipeline never writes to Vault.
- Provide Python 3.9+, kubectl, a signed-in OpenShell CLI, writable `/dev/shm` and network access to Kubernetes, Vault and Gateway. Allow sandbox creation and execution in the chosen workspace, plus deletion for cleanup. Isolate agents and approvals by tenant. Keep unreviewed branches away from these identities.

### 2. Check the agent

Run the shared commands below as the agent's OS user. Check the cluster, Gateway and workspace. The preflight discards the JWT and prints `TokenRequest OK` on success. Each launch requests a fresh JWT.

### 3. Configure Azure DevOps

1. Copy `launch.py` and `azure-pipelines.yml` into `poc/vault-upload/` in a protected repository.
2. Edit [the YAML](azure-pipelines.yml). Set `pool.name` to your trusted pool and update `env` using the table below. Keep tokens, passwords and kubeconfig contents out of YAML. Restrict who can edit or queue the pipeline.
3. Select **Pipelines → New pipeline → your repository → Existing Azure Pipelines YAML file**. Choose the protected branch and `/poc/vault-upload/azure-pipelines.yml`. Save and run manually.
4. Look for the sandbox name and `PASS`. The database was decoded, uploaded and queried read-only inside the sandbox. Delete the retained sandbox after verification.

### 4. Use your own application

Keep the environment checks. Replace the entire SQLite invocation starting at `python3 poc/vault-upload/launch.py` with the application example below. Update the image, field and filename together. The image must contain `sh`, `chmod` and the app, and must start without the file. Upload finishes after the main process starts. The launcher starts the app via `sandbox exec` and waits for it to exit. Long-running services need a separate startup and health-check plan.

## 参数 / Settings

| YAML | Example | 说明 / Meaning |
| --- | --- | --- |
| EXPECTED_CONTEXT | staging | kubeconfig 上下文 / Kubernetes context |
| TENANT_NS, SA | team-a, vault-sa | SA 所属命名空间和名称 / SA namespace and name |
| AUDIENCE | vault | 必须匹配 Vault 角色 / Match the Vault role |
| VAULT_ADDR, AUTH_MOUNT | https://vault.example.com, kubernetes | 地址及认证挂载点 / Origin and auth mount without `auth/` |
| VAULT_ROLE | team-a-reader | 已绑定的角色 / Existing role |
| KV_PATH, FIELD | secret/data/demo/db, file | KV v2 路径省略 `/v1/`，字段值为单行标准 Base64 / KV v2 API path without `/v1/` and single-line standard base64 field |
| FILENAME | demo.db | 写入 / Written to `/sandbox/demo.db` |
| GATEWAY, WORKSPACE | staging, team-a | OpenShell 别名与工作区，可与 SA 命名空间不同 / Gateway alias and workspace, independent of SA namespace |
| VAULT_CACERT, VAULT_NAMESPACE | optional | 私有 CA 文件路径及 Enterprise 命名空间 / Private CA file path and Enterprise namespace if required |

## 手动验证 / Manual check

从仓库根目录运行，先替换示例值。Run from the repository root after replacing the examples.

```bash
set -euo pipefail
umask 077
unset JWT_FILE
export TENANT_NS=team-a SA=vault-sa AUDIENCE=vault
export SA_NS="$TENANT_NS"
export VAULT_ADDR=https://vault.example.com AUTH_MOUNT=kubernetes
export VAULT_ROLE=team-a-reader KV_PATH=secret/data/demo/db FIELD=file
export GATEWAY=staging WORKSPACE=team-a FILENAME=demo.db
export BOX="db-manual-$(date +%s)" IMAGE=nvcr.io/nvidia/base/ubuntu:24.04
kubectl config current-context
openshell gateway list
echo "$WORKSPACE $BOX"
```

```bash
kubectl -n "$TENANT_NS" create token "$SA" \
  --audience="$AUDIENCE" --duration=10m >/dev/null
echo "TokenRequest OK"
python3 poc/vault-upload/launch.py python3 -c '
import sqlite3
db = sqlite3.connect("file:/sandbox/demo.db?mode=ro", uri=True)
print(db.execute("SELECT id FROM sample").fetchone()[0])
'
```

预期输出 / Expected query result: `42`.

### 应用示例 / Application example

```bash
python3 poc/vault-upload/launch.py my-agent --database /sandbox/demo.db
```

### 清理 / Cleanup

手动测试使用当前变量。流水线运行后请先将 BOX 改为日志里的名称。上传失败时也要检查是否已创建 Sandbox。For a pipeline run, set BOX to the logged name before deleting. Check for a retained sandbox even after an upload failure.

```bash
openshell --gateway "$GATEWAY" --workspace "$WORKSPACE" sandbox delete "$BOX"
```

### 可选授权 / Optional RBAC

仅平台管理员在缺少授权时应用。示例假设流水线身份是 `ado-agents` 中的 `ado-runner`。Only the platform owner should apply this if missing. Replace the example runner identity first.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: request-vault-sa, namespace: team-a}
rules:
  - apiGroups: [""]
    resources: ["serviceaccounts/token"]
    resourceNames: ["vault-sa"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: request-vault-sa, namespace: team-a}
subjects:
  - {kind: ServiceAccount, name: ado-runner, namespace: ado-agents}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: request-vault-sa}
```

## 排错 / Troubleshooting

| Result | 检查 / Check |
| --- | --- |
| TokenRequest Forbidden | Agent 的 kubeconfig 和上述 RoleBinding / Runner identity and named SA permission |
| Vault POST 400/403 | `/v1/auth/kubernetes/login` 的角色、SA、命名空间、audience 和网络策略 / Auth mount, role binding, audience and network access |
| Vault GET 403/404 | 文档路径、读取策略、Enterprise 命名空间 / KV v2 path, read policy and Vault namespace |
| Launch failed / Empty file | 字段名、Base64 格式、CA 和临时目录 / Field, base64, CA and staging directory |

明文会经过 Agent 并留在 Sandbox。不要开启命令跟踪、打印文件或发布临时目录。临时文件在正常上传后删除，异常终止后需检查残留。文件为一次性副本，不自动轮转。

Plaintext passes through the agent and remains in the sandbox. Avoid shell tracing, file logging and staging-directory artifacts. Normal uploads remove the temporary file. Check for leftovers after abrupt termination. The uploaded copy does not rotate automatically.
