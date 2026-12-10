# 多租户 Vault 凭据管理：安装、使用与样例（2026-12-10）

模拟 onboarding 3 个 k8s namespace 的 SA（**同名 `vault-sa`**），各自关联
**不同的 Vault role/policy**；凭据映射配置经 API 运行时下发，值只放内存并按
rotation 周期自动轮换。

两个版本：
- **A. credential-bridge 集成版**（主推）：功能做进 bridge，运行时 API 配置，PR [AIAgentRuntime/openshell-credential-bridge#7](https://github.com/AIAgentRuntime/openshell-credential-bridge/pull/7)
- **B. 独立 SDK 验证程序**：纯 Go + `hashicorp/vault/api`，先验证模式可行性

```
t-50933-rt-1/SA vault-sa ──login(role=t-50933-rt-1)──▶ Vault client 1 ──▶ global/kv/data/t-50933-rt-1/*
t-50933-rt-2/SA vault-sa ──login(role=t-50933-rt-2)──▶ Vault client 2 ──▶ global/kv/data/t-50933-rt-2/*
t-50933-rt-3/SA vault-sa ──login(role=t-50933-rt-3)──▶ Vault client 3 ──▶ global/kv/data/t-50933-rt-3/*
                                            每租户独立 client ──▶ 值进内存，按 rotation 重读
```

---

## A. credential-bridge 集成版

### A.1 安装

**前置条件**（Vault 侧，一次性）：

1. KV v2 mount（本例 `global/kv`）
2. 每租户一个 policy（只读自己前缀）+ 一个 role：

```bash
# 以租户 t-50933-rt-1 为例；role 名建议 = namespace 名（bridge 缺省用 namespace 当 role）
vault policy write t-50933-rt-1 - <<EOF
path "global/kv/data/t-50933-rt-1/*" { capabilities = ["read"] }
EOF
vault write auth/kubernetes/role/t-50933-rt-1 \
  bound_service_account_names=vault-sa \
  bound_service_account_namespaces=t-50933-rt-1 \
  audience=https://kubernetes.default.svc.cluster.local \
  token_ttl=1h policies=t-50933-rt-1
```

3. 租户 namespace 里建 SA 并取 token（audience 必须与 role 一致）：

```bash
kubectl create ns t-50933-rt-1
kubectl -n t-50933-rt-1 create sa vault-sa
kubectl -n t-50933-rt-1 create token vault-sa \
  --audience=https://kubernetes.default.svc.cluster.local --duration=24h
```

**构建 bridge**（fork 分支 `laik/openshell-credential-bridge:feat/tenant-mappings`）：

```bash
# 在 linux/amd64 机器上（cgo 依赖，Mac 交叉编译不行）
CGO_ENABLED=1 go build -o openshell-vault-bridge ./cmd/driver
```

**部署到 OpenShell gateway（sidecar 模式）**：

1. 镜像里替换 `/usr/local/bin/openshell-vault-bridge`。
   ⚠️ 手拼镜像时 **必须同步更新 config.json 的 `rootfs.diff_ids`**（新 layer.tar
   的 sha256），否则 chain ID 不变，containerd 复用旧 snapshot，跑的还是旧二进制：

   ```bash
   python3 -c "import json,hashlib; h=hashlib.sha256(open('layer.tar','rb').read()).hexdigest(); \
   c=json.load(open('config.json')); c['rootfs']['diff_ids']=['sha256:'+h]; json.dump(c,open('config.json','w'))"
   ```

2. gateway StatefulSet 的 `install-bridge` / `prepare-bridge-state` init 容器镜像
   指向新镜像（bridge 二进制经 emptyDir 交给 gateway 进程拉起）。
3. ConfigMap 打开管理 API（缺省空 = 关闭）：

   ```yaml
   server:
     adminAddress: "0.0.0.0:9092"   # 建议只绑内网/127.0.0.1，API 无鉴权
   ```

4. 重启 gateway pod，日志出现 `tenant management API listening` 即成功。

**存储后端**：租户配置存在 credential store 里（object type
`bridge.tenant-mapping`）。POC 用 `storage.backend: memory`（进程重启配置丢）；
生产用 `postgres`（配置跨重启，值仍只在内存）。

### A.2 使用

管理 API（本集群实测经 `kubectl -n openshell port-forward pod/openshell-0 19092:9092`）：

| 方法 | 路径 | 说明 |
|---|---|---|
| PUT | `/api/v1/tenants` | **全量替换**租户集，校验后持久化并立即生效 |
| GET | `/api/v1/tenants` | 已配置租户（token 脱敏） |
| GET | `/api/v1/values` | 当前内存中的值 |

```bash
# 下发/更新租户（样例见 A.3）
curl -X PUT http://127.0.0.1:19092/api/v1/tenants --data-binary @tenants.json
# 204 = 成功；400 = 校验失败（rotation 非法、路径不是 /v1/<mount>/data/<logical>、key 重复等）

curl -s http://127.0.0.1:19092/api/v1/tenants | jq .   # 配置回读
curl -s http://127.0.0.1:19092/api/v1/values  | jq .   # 内存值
```

### A.3 样例

`tenants.json`（3 租户、同名 SA、各自 role）：

```json
[
  {
    "namespace": "t-50933-rt-1",
    "sa": "vault-sa",
    "token": "<该 ns 的 SA JWT，可省略>",
    "mapping": [
      {"key": "username", "path": "/v1/global/kv/data/t-50933-rt-1/secret/svc.admin.x", "rotation": "10s"},
      {"key": "mylxx",    "path": "/v1/global/kv/data/t-50933-rt-1/secret/abc123",      "rotation": "10s"}
    ]
  },
  {"namespace": "t-50933-rt-2", "...": "..."},
  {"namespace": "t-50933-rt-3", "...": "..."}
]
```

字段说明：
- `namespace`：租户标识，也是 role 缺省值
- `sa` / `token`：以哪个 k8s SA 身份登录；`token` 省略时用 bridge 自己的
  projected token（仅当 role 绑定了 bridge 的 SA 时可行）。token 只能经 API 传，
  YAML 里配 `auth.token` 会被拒（保留上游防护）
- `path`：KV v2 完整路径，**必须带 `data/` 段**
- `rotation`：Go duration 字符串（`"10s"`、`"60s"`），到点重读该 key

验证轮换：

```bash
vault kv put global/kv/t-50933-rt-2/secret/svc.admin.x username=RT2-ROTATED-xxx
sleep 12
curl -s :19092/api/v1/values | jq '."t-50933-rt-2".username'   # "RT2-ROTATED-xxx"
```

### A.4 集群实测结果（2026-12-10，gateway sidecar + 真 Vault）

| 步骤 | 结果 |
|---|---|
| `PUT /api/v1/tenants` 下发 3 租户 | ✅ 204，立即生效 |
| `GET /api/v1/values` | ✅ 3 租户 username/mylxx 全部读到（各自 role 各自的值） |
| role 隔离（租户1 client 读租户2 路径） | ✅ permission denied |
| Vault 改值 → 内存自动更新 | ✅ 10s 内 `RT2-ROTATED-235041` |

---

## B. 独立 SDK 验证程序（本目录）

```bash
bash setup.sh        # 一键建 ns/SA/token/policy/role/种子密钥，生成 config.json（含 token，不入库）
go build -o vmt .    # 在能连到 Vault 的机器上（ClusterIP 不可达时到 vm01 上跑）
VAULT_ADDR=http://10.103.125.108:8200 ./vmt -config config.json
```

行为：3 租户各自 k8s login → 按 mapping 读 KV v2 → 值进内存 `Store` →
每 entry 按 rotation 重读 → 15s 打印内存快照；`-deny-test` 额外验证跨租户拒绝。
`setup.sh` 生成的 config.json 可直接当 A.3 的 `tenants.json` 用。

---

## 坑记录

1. KV v2 读路径必须带 `data/`（`/v1/<mount>/data/<logical>`）。
2. role 的 audience 与 SA token 的 audience 必须一致，否则 login 400。
3. `vault/api` 的 kubernetes auth 选项是 `WithServiceAccountToken`（没有 `WithToken`）。
4. rotation 在 JSON 里是字符串，Go `time.Duration` 不能直接反序列化，要手动 parse。
5. 手拼 OCI 镜像忘更新 `rootfs.diff_ids` → chain ID 不变 → containerd 用旧
   snapshot，pod 里跑的还是旧二进制（现象极具迷惑性：报"配置解析失败"）。
6. 本集群节点 `/etc/containerd/certs.d/192.168.5.221:5000/hosts.toml` 强制 https，
   而 registry 实际是 http——CRI 拉取会静默拿到坏缓存；用
   `ctr -n k8s.io images import` 直接导入两节点最稳。