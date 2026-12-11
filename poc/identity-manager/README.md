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