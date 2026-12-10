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

## credential-bridge 集成版（已部署验证，2026-12-10）

同样的模式已做进 credential-bridge（fork 分支 `feat/tenant-mappings`）：

- 配置经**管理 API** 运行时写入（不用改 helm/values）：`PUT /api/v1/tenants`，
  body 就是上面 config.json 的形状（全量替换，校验后持久化）
- 配置持久化在 credential store（sqlite/**postgres**/memory 皆可，object type
  `bridge.tenant-mapping`）；**值只放内存**，按每条 mapping 的 rotation 周期重读
- `GET /api/v1/tenants`（token 脱敏）、`GET /api/v1/values`（当前内存值）
- 每个租户独立 Vault client：`role` 缺省 = namespace；`token` 可选（其他 ns 的 SA
  JWT，只能经 API 传入，YAML 里配置会被拒——保留上游对 `auth.token` 的防护）
- 开关：`server.adminAddress`（缺省空 = 关闭）

集群实测（gateway sidecar 挂新 bridge，镜像 `openshell-credential-bridge-go:mem-3`，
admin API 经 port-forward :9092）：

```
curl -X PUT :9092/api/v1/tenants --data-binary @config.json   # 204，3 个租户生效
GET /api/v1/values  -> 3 租户的 username/mylxx 全部读到（各自 role 各自的值）
改 Vault 值 -> 10s 内内存自动更新（rt-2 username = RT2-ROTATED-235041）
```

## 本验证 vs bridge 实现

| 本验证（独立程序） | bridge 实现 |
|---|---|
| config.json | credential store 里的配置对象（可换 postgres） |
| 命令行启动 | 管理 API `PUT /api/v1/tenants` |
| 内存 `Store` | 内存值缓存（不落盘），进程重启后从 store 重载配置重新拉值 |

坑记录：
1. KV v2 读路径必须带 `data/`（`/v1/<mount>/data/<logical>`），用户原设计里的
   `/v1/global/kv/secret/...` 少了 `data/` 段。
2. role 的 audience 与 SA token 的 audience 必须一致。
3. `vault/api` 的 kubernetes auth 选项是 `WithServiceAccountToken`（没有 `WithToken`）。
4. rotation 在 JSON 里是字符串（"10s"），Go 的 `time.Duration` 不能直接反序列化，要手动 parse。