# Identity Manager 部署验证记录（2026-12-11）

对应上游 PR：[AIAgentRuntime/openshell-credential-bridge#13](https://github.com/AIAgentRuntime/openshell-credential-bridge/pull/13)（Phase 1–3，未合并，等验收）

## 构建 → 发布 → 部署链路

| 步骤 | 机器 | 结果 |
|---|---|---|
| 构建 linux/amd64 | 192.168.5.190（go 1.23 + GOTOOLCHAIN=auto 拉 1.26） | ✅ 33,820,792 B，md5 `8e9621bb59d91d9dde0b04632c33773e` |
| 打镜像（rootfs 替换二进制，**diff_id 同步更新**） | vm01 | ✅ 新 diff_id `0dfcf06a…` |
| 发布 registry `192.168.5.221:5000/openshell-credential-bridge-go:im-1` | vm01 → :5000（plain-http） | ✅ layer/config/manifest 全 201 |
| 导入节点（CRI https 路径坏，走 `ctr images import`） | vm01 + vm02 | ✅ |
| 滚动 gateway sts（init 容器 → im-1） | k8s-221 | ✅ `1/1 Running`，日志 `tenant management API listening` |
| 镜像内二进制 == 190 构建产物 | vm01 | ✅ md5 一致 |

## 功能验证（经 port-forward :19092 → pod :9092）

| # | 用例 | 期望 | 实测 |
|---|---|---|---|
| 1 | `PUT /api/v1/tenants`（demo-rt-1/2/3） | 204 | ✅ 204 |
| 2 | `GET /api/v1/values` | 3 租户 × 2 key | ✅ 全读到 |
| 3 | `DELETE /api/v1/tenants/demo-rt-2` | 204 + 值消失 | ✅ after: [rt-1, rt-3] |
| 4 | 重新 PUT | 204 + 值恢复 | ✅ restored（含 Vault 轮换值） |
| 5 | 非法 path（`/etc/passwd`） | 400 | ✅ 400 |
| 6 | `GET /api/v1/tenants` 无 token | False | ✅ False |

## 手工验证

```bash
cd poc/identity-manager
# 全流程（或分段：build | publish | deploy | verify）
bash build-publish-deploy-verify.sh all

# 只重跑功能验证（集群已是 im-1 时）：
#   先准备 demo 租户: TENANT_PREFIX=demo bash ../vault-multitenant/setup.sh
#   再: bash build-publish-deploy-verify.sh verify
```

脚本按阶段拆分，可单独重跑；`IMAGE_TAG`/`BRANCH`/主机都可用环境变量覆盖。

## 注意

- 集群当前 `storage.backend: memory`：gateway pod 重启后租户配置清空，需重新 PUT（脚本 verify 的第 4 步已覆盖该场景）
- SA JWT 现在经 KEK 密封入库（PR #13 新功能）；memory backend 下无感，切 postgres 后生效
- 验收通过后：合并 PR #13 → 需要的话再做 Phase 4（driver 侧 `IdentityFor`）
## 跨 workspace 越权测试（2026-12-11，实测通过）

脚本：`cross-workspace-test.sh`。实测结果：

| 用例 | 期望 | 实测 |
|---|---|---|
| tenant-a-runtime 存自己 onboarded 的 key | Created | ✅ |
| tenant-b-runtime 存自己 onboarded 的 key | Created | ✅ |
| tenant-a-runtime 存 demo-rt-2（B 的）key | 拒绝 | ✅ `outside the workspace's onboarded prefixes` |
| tenant-b-runtime 存 demo-rt-1（A 的）key | 拒绝 | ✅ 同上 |
| xs1（tenant-a-runtime）sandbox | Ready + HCV_TOKEN 注入 | ✅ |
| xs2（tenant-b-runtime）sandbox | Ready + HCV_TOKEN 注入 | ✅ |
| 网关日志 | StoreCredential PermissionDenied 留痕 | ✅ |

测试设计要点：**Vault 角色 policy 故意放开两个 demo 前缀**（Vault 层不设防），
越权拦截完全由 bridge 的 workspace 前缀强制完成——证明防线的独立性。

已知边界（设计如此，文档有写）：
- **未 onboard 的 workspace 不受限**，只受全局 allowedPrefixes 约束。实测
  `default` workspace 能存 demo key（因为测试把 demo 前缀加进了全局 allowlist）。
  生产上全局 allowlist 应只放本进程该管的路径。
- env 注入的是惰性解析句柄（`openshell:resolve:env:...`），真实值在首次使用时
  经网关解析，解析同样过 workspace 检查。

踩坑记录：
- 新建 workspace 的 ns 需要 `openshell.ai/workspace=true` 标签（operator 模式）
- tenant-a-runtime 自带 CSI vault-inline 卷依赖 `secret/data/csi/db`，缺了会卡
  Init（已补种子值）
- sandbox exec 是新进程，provider env 走 credential_binding + policy 注入

## 镜像（含管理 API 鉴权，2026-12-11）

| 镜像 | 说明 |
|---|---|
| `docker.io/laiks/openshell-credential-bridge:im-2` | **当前**：Identity Manager Phase 1–3 + 管理 API bearer 鉴权（`adminTokenFile`，fail-closed）+ workspace 前缀强制。digest `sha256:a5185a1f0abeb482ec6552726f8bf745f7688aa795491833867e937f526afb04`，190 上构建（CGO sqlite_all），linux/amd64 |
| `192.168.5.221:5000/credential-bridge-go:im-2` | 同内容，本地 registry 副本（集群实际拉取用，OCI tar `ctr images import` 分发到 vm01/vm02） |
| `docker.io/laiks/openshell-credential-bridge:im-1` | 上一版：无管理 API 鉴权（已被 im-2 取代，仅留档） |

集群部署 im-2 需要：
- Secret `openshell/bridge-admin-token`（内容 = `openssl rand -hex 32`），挂到
  `/etc/credential-bridge/admin-token/token`
- cm `rust-bridge-config` 的 `server.adminTokenFile: /etc/credential-bridge/admin-token/token`

鉴权实测（im-2）：

| 请求 | 结果 |
|---|---|
| 无 token | 401 |
| 错 token | 401 |
| 对 token `GET /tenants` | 200 |
| 对 token `PUT /tenants` | 204 |
| 对 token `GET /values` | 200（3 租户值读到） |

## 本地冒烟测试（2026-12-11，Mac，无集群）

假 Vault（python stub，login/health/KV read）+ 真驱动二进制（`go build ./cmd/driver`）：

```bash
go build -o /tmp/bridge-local ./cmd/driver
head -c 32 /dev/urandom > /tmp/bl-kek.bin        # storage KEK（必填，缺失启动失败）
echo synthetic-jwt > /tmp/bl-jwt
echo "local-test-token-123" > /tmp/bl-admin-token
# bridge-local.yaml: vault.backend + memory storage + adminAddress + adminTokenFile
/tmp/bridge-local -config /tmp/bridge-local.yaml &
TOKEN=$(cat /tmp/bl-admin-token)
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18092/api/v1/tenants                      # 401
curl -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer bad" http://127.0.0.1:18092/api/v1/values  # 401
curl -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18092/api/v1/tenants # 200
curl -o /dev/null -w '%{http_code}\n' -X PUT -H "Authorization: Bearer $TOKEN" -d @tenants.json http://127.0.0.1:18092/api/v1/tenants # 204
```

结果：401 / 401 / 200 / 204，与集群一致。注意 KEK 文件缺失时驱动直接启动失败
（`invalid credential encryption key`）——这是 fail-closed 设计的一部分。

测试套件（本机全绿）：`go test ./...`（12 包）、`-race`（tenants/config）、
`go test -tags integration ./tests/`。
