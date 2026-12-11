# Identity Manager POC — 自动化 Runbook

> 本文档面向**执行者（人或 AI）**：按顺序执行即可从零完成
> 构建 → 发布 → 部署 → 验证 → 越权测试 全流程。每步都给出命令与**期望输出**，
> 不符即停、按"坑"一节排查。

## 0. 这套东西是什么

OpenShell 网关内嵌的 **credential bridge**（Go 驱动）替换默认实现，提供：

- **Identity Manager**（`internal/identity`）：每个租户/角色一个 Vault 身份，
  相同 Spec 去重共享 session，`MaxIdentities=256`
- **多租户密钥映射**（`internal/tenants`）：3+ 个 k8s namespace（同名 SA
  `vault-sa`、不同 Vault role）onboard 进 bridge；配置持久化（存储后端），
  **密钥值只放内存**并按 rotation 周期轮换
- **管理 API**（默认 `:9092`）：`PUT/GET/DELETE /api/v1/tenants`、
  `GET /api/v1/values`；**全端点要求 `Authorization: Bearer <token>`**
  （token 来自 `server.adminTokenFile`，fail-closed）
- **workspace 前缀强制**：onboard 租户的 mapping 路径首段派生 per-workspace
  前缀，越权引用在 bridge 层拒绝（`outside the workspace's onboarded prefixes`）

上游仓库：`github.com/AIAgentRuntime/openshell-credential-bridge`（main 即最新，
含全部功能：PR #6 memory backend、#7 tenant mappings、#10/#11 workspace 前缀、
#13 Identity Manager、#14 管理 API 鉴权、#15 vuln/fmt 修复）。

## 1. 环境与前置条件

| 角色 | 地址 | 说明 |
|---|---|---|
| 操作机 | 本机 | kubectl context `k8s-221`、`openshell` CLI、ssh 免密到下列主机 |
| 构建机 | `192.168.5.190` | x86_64，`/usr/local/go/bin/go`（≥1.23，GOTOOLCHAIN=auto 拉 1.26）、gcc、docker（有 Docker Hub 凭据） |
| VM01 | `192.168.5.221` | k8s control-plane + 节点；registry `:5000`（plain-http）；`/tmp/memimg3` 为镜像基底目录（debian rootfs） |
| VM02 | `192.168.5.222` | k8s 节点 |
| Vault | ns `vault-demo` | KV v2 mount `global/kv` 与 `secret/`；k8s auth 已启用 |
| 网关 | sts `openshell/openshell` | bridge 以子进程跑在容器 `openshell-gateway` 里 |

前置检查（全部通过才开始）：

```bash
kubectl get pod openshell-0 -n openshell                      # 1/1 Running
kubectl -n vault-demo get pods | grep vault-                  # Running
export OPENSHELL_GATEWAY_INSECURE=true
openshell -g os-tadmin workspace list                          # 能列表即可; token 过期则:
#   bash ../identity/relogin.sh os-tadmin <user> <pass>
```

## 2. 环境变量（全部可覆盖）

```bash
BUILD_HOST=root@192.168.5.190     # 构建机
VM01=root@192.168.5.221
VM02=root@192.168.5.222
IMAGE_TAG=im-3                    # 每次改动递增
REPO=192.168.5.221:5000/credential-bridge-go
UPSTREAM=https://github.com/AIAgentRuntime/openshell-credential-bridge
BRANCH=main                       # 镜像构建源
ADMIN_PORT=19092                  # 本机 port-forward
```

## 3. 一键流程（推荐路径）

```bash
# 0) 造 demo 租户数据（Vault 里写 3 个租户的密钥, 幂等）
TENANT_PREFIX=demo bash ../vault-multitenant/setup.sh
#    生成 ../vault-multitenant/config.json（verify 阶段的 PUT 负载）

# 1) 构建→发布→部署→验证（可分段: build|publish|deploy|verify|all）
bash build-publish-deploy-verify.sh all
```

各阶段期望输出：

| 阶段 | 期望 |
|---|---|
| build | `二进制 md5: <32位>`（记录之，后面比对） |
| publish | `diff_id: <16位>` + `manifest:201` + 两节点 `import ... saved` |
| deploy | `1/1 Running` + 日志含 `tenant management API listening` 和 `credential driver ready` |
| verify | `401/401/200` + PUT `204` + values 3 租户 + DELETE 后少一个 + 恢复 + 非法 400 + 脱敏 False |

脚本做的事（手动排查时照此核对）：
1. **build**：190 上 `git clone --depth 5 $UPSTREAM -b $BRANCH` →
   `CGO_ENABLED=1 go build -tags sqlite_all ./cmd/driver` → 二进制传到 VM01
2. **publish**：VM01 上复制 `$BASE_IMG_DIR`（默认 `/tmp/memimg3`）→ 替换
   `layer/usr/local/bin/openshell-vault-bridge` → 重打 layer.tar 并**同步
   config.json 的 rootfs.diff_ids**（见坑#1）→ OCI tar → registry PUT +
   `ctr images import` 到两节点
3. **deploy**：`ensure_admin_auth`（Secret `bridge-admin-token` 不存在则
   `head -c 32 /dev/urandom | base64` 生成；sts 挂 volume 到
   `/etc/credential-bridge/admin-token`；cm `rust-bridge-config` 写入
   `adminTokenFile: /etc/credential-bridge/admin-token/token`）→ patch sts
   镜像 → 删 pod 滚动
4. **verify**：port-forward `:9092` → token 从 Secret 读出 → 鉴权矩阵 +
   租户 CRUD + 值读取

## 4. 手动验证（不依赖脚本）

```bash
kubectl -n openshell port-forward pod/openshell-0 19092:9092 &
TOKEN=$(kubectl -n openshell get secret bridge-admin-token -o jsonpath='{.data.token}' | base64 -d)
A=http://127.0.0.1:19092
curl -o /dev/null -w '%{http_code}\n' $A/api/v1/tenants                             # 401
curl -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer x" $A/api/v1/tenants # 401
curl -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $TOKEN" $A/api/v1/tenants # 200
curl -X PUT -H "Authorization: Bearer $TOKEN" --data-binary @../vault-multitenant/config.json $A/api/v1/tenants # 204
sleep 12; curl -s -H "Authorization: Bearer $TOKEN" $A/api/v1/values                # 3 租户的内存值
curl -X DELETE -H "Authorization: Bearer $TOKEN" $A/api/v1/tenants/demo-rt-2        # 204, 值消失
```

## 5. 跨 workspace 越权测试

```bash
bash cross-workspace-test.sh    # 前置条件见脚本头部注释
```

原理：**Vault 角色 policy 故意放开两个 demo 前缀**（Vault 层不设防），
越权拦截只能靠 bridge 的 workspace 前缀强制。期望：

- 各 workspace 存自己 onboarded 的 key → `Created provider`
- A 存 B 的 key / B 存 A 的 key → `outside the workspace's onboarded prefixes`
- 两个 sandbox（xs1/xs2）Ready 且 `HCV_TOKEN` 已注入
- 网关日志出现 `StoreCredential PermissionDenied` 留痕

已知边界（设计如此）：**未 onboard 的 workspace 不受前缀限制**，只受全局
`allowedPrefixes` 约束——生产上全局 allowlist 应只放本进程该管的路径。
env 注入的是惰性解析句柄（`openshell:resolve:env:...`），真实值首次使用时
经网关解析，解析同样过 workspace 检查。

## 6. 发布到 Docker Hub（可选）

```bash
ssh $BUILD_HOST 'cd /tmp/im-docker && cp /tmp/bridge-im3-amd64 bridge-im-amd64 \
  && docker build -q -t laiks/openshell-credential-bridge:im-3 . \
  && docker push laiks/openshell-credential-bridge:im-3'   # TLS 超时就重试
```

镜像记录：

| Tag | 内容 |
|---|---|
| `docker.io/laiks/openshell-credential-bridge:im-3` | **当前**：main `fc29d14`（含 #15 vuln/fmt 修复），digest `sha256:2c57e85a…` |
| `192.168.5.221:5000/credential-bridge-go:im-3` | 同内容本地 registry 副本（集群在用） |
| `im-2` / `im-1` | 历史版本（im-2 无 #15 修复；im-1 无管理 API 鉴权） |

## 7. 坑（踩过，务必看）

1. **手拼 OCI 镜像必须同步 `config.json` 的 `rootfs.diff_ids`** 为新
   layer.tar 的 sha256，否则 containerd 复用旧 snapshot → Pod 跑旧二进制，
   报错还极具迷惑性（`invalid configuration document`）
2. 管理 API 无 token / 错 token 一律 401；`adminAddress` 配了但
   `adminTokenFile` 缺失或为空 → **驱动拒绝启动**（fail-closed，日志
   `admin token file: ...`）
3. K8s Secret 挂到目录：文件在 `<mountPath>/token`（`--from-literal=token=`
   的 key 名），cm 里路径要写全
4. KV v2 读路径必须带 `data/`：`/v1/<mount>/data/<logical>`
5. Vault role 的 audience 必须与 SA token audience 一致，否则 login 400
6. `pkill` 会匹配到自己的 ssh 命令行——别在远程命令里用宽泛 pkill
7. 网关容器里没有 `sh`；`kubectl debug` 的 ephemeral 容器看不到主容器文件
8. Mac 无法交叉编译 linux/amd64（cgo）；构建一律在 190
9. 190/本机到 GitHub 的 TLS 经常抖——clone/push 都包重试循环
10. sandbox exec 是新进程，provider 凭据要走 policy 的 `credential_binding`
    才注入；新建 workspace 的 ns 需要 `openshell.ai/workspace=true` 标签
11. `tenant-a-runtime` workspace 自带 CSI 卷依赖 `secret/data/csi/db`，
    缺了 sandbox 卡 Init（已补种子值，重建集群时要再补）
12. 网关重启后 memory backend 的 store 清空 → provider handle NotFound，
    需重新 provider create（生产切 postgres）

## 8. 清理

```bash
export OPENSHELL_GATEWAY_INSECURE=true
openshell -g os-tadmin --workspace tenant-a-runtime sandbox delete xs1   # 若还在
openshell -g os-tadmin --workspace tenant-a-runtime provider delete own  # 若还在
# Vault 角色恢复窄 policy（测试时临时放开过）:
#   vault write auth/kubernetes/role/openshell-gateway ... policies=bridge-e2e
# 管理 API token 轮换: 更新 Secret 后删 pod 滚动
```

## 9. 历史验证记录

- **2026-12-11 集群验证（im-3, main fc29d14）**：鉴权 401/401/200、PUT 204、
  values 3 租户、越权双向拒绝、xs1/xs2 Ready —— 全过
- **本地冒烟（Mac, 假 Vault + 真二进制）**：401/401/200/204，与集群一致；
  KEK 缺失启动失败（fail-closed）
- **CI**：Go quality gate + Docker validation 全绿（#15 起）；govulncheck
  0 漏洞（toolchain go1.26.12、x/net v0.64.0）
- 早期记录（im-1/im-2 时期）见 git 历史：`b1b1aed`、`0e048e5`、`ba27ee9`