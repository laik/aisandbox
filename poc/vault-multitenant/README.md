# 多租户 Vault SDK 验证：同名 SA × 不同 role × 内存轮换（2026-12-10）

目的：为 credential-bridge 的"配置放 pgsql、值放内存"模式做 SDK 级验证。
模拟 onboarding 3 个 k8s namespace 的 SA（**同名 `vault-sa`**），各自关联
**不同的 Vault role/policy**，Go 程序拿这些配置去 Vault 取值，值只放内存并按
rotation 周期刷新。

## 结构

```
t-50933-rt-1/SA vault-sa ──login(role=t-50933-rt-1)──▶ Vault client 1 ──▶ global/kv/data/t-50933-rt-1/*
t-50933-rt-2/SA vault-sa ──login(role=t-50933-rt-2)──▶ Vault client 2 ──▶ global/kv/data/t-50933-rt-2/*
t-50933-rt-3/SA vault-sa ──login(role=t-50933-rt-3)──▶ Vault client 3 ──▶ global/kv/data/t-50933-rt-3/*
                                                                  └── 值进 sync.RWMutex 内存 Store，按 rotation 重读
```

- **role 名 = namespace 名**（程序直接拿 namespace 当 role），每个 role 绑
  `bound_service_account_names=vault-sa` + 自己的 namespace + 只读自己前缀的 policy。
- KV mount：`global/kv`（KV v2），路径形如 `/v1/global/kv/data/<ns>/secret/svc.admin.x`
  （注意 KV v2 读路径要带 `data/` 段）。
- SA token 用 `kubectl create token vault-sa -n <ns> --audience=https://kubernetes.default.svc.cluster.local`
  （audience 必须和 role 的 audience 一致，否则 login 400）。

## 用法

```bash
bash setup.sh        # 建 ns/SA/token/policy/role/种子密钥，生成 config.json（含 token，不入库）
go build -o vmt .    # 在能连到 Vault 的机器上（本机连不到 ClusterIP，实测在 vm01 上跑）
VAULT_ADDR=http://10.103.125.108:8200 ./vmt -config config.json
```

config.json 即用户设计的参数形状：

```json
[{
  "namespace": "t-50933-rt-1",
  "sa": "vault-sa",
  "token": "..",
  "mapping": [
    {"key": "username", "path": "/v1/global/kv/data/t-50933-rt-1/secret/svc.admin.x", "rotation": "10s"},
    {"key": "mylxx",    "path": "/v1/global/kv/data/t-50933-rt-1/secret/abc123",      "rotation": "10s"}
  ]
}]
```

## 实测结果（2026-12-10，vault-demo 的真 Vault）

| 用例 | 结果 |
|---|---|
| 3 个租户各自 k8s login（同名 SA、不同 role） | ✅ 全部 200 |
| 按 mapping 读 KV v2、抽 key | ✅ 每租户读到自己的值 |
| role 隔离：租户1 的 client 读租户2 路径 | ✅ permission denied |
| rotation：改 Vault 值后内存自动更新 | ✅ `username` 10s 内变为 `ROTATED-230735` |

## 到 credential-bridge 的映射（下一步）

| 本验证 | credential-bridge 对应物 |
|---|---|
| config.json | pgsql 里的配置表（tenant/sa/role/mapping/rotation） |
| `login()` 每租户一个 client | bridge 的 per-workspace Vault client（已有 `vault.auth.roles` 概念） |
| 内存 `Store` | bridge 已有的内存缓存（`cache.ttl`），或 memory backend 的 store |
| rotation ticker | bridge 目前是拉式（resolve 时读）；推送式刷新是新增能力 |

坑记录：
1. KV v2 读路径必须带 `data/`（`/v1/<mount>/data/<logical>`），用户原设计里的
   `/v1/global/kv/secret/...` 少了 `data/` 段。
2. role 的 audience 与 SA token 的 audience 必须一致。
3. `vault/api` 的 kubernetes auth 选项是 `WithServiceAccountToken`（没有 `WithToken`）。
4. rotation 在 JSON 里是字符串（"10s"），Go 的 `time.Duration` 不能直接反序列化，要手动 parse。