# 在官方 OpenShell 0.1.11 上验证 openshell-credential-bridge（Vault 只读引用 → 沙箱）

日期：2026-12-04　集群：`k8s-221`（vm01=192.168.5.221 / vm02=192.168.5.222，K8s v1.37.2）
构建机：192.168.5.190（Ubuntu 24.04，docker 29.6.1，无 Go）　被测扩展：openshell-credential-bridge 0.3.1 / commit `79235ba`

## 结论先说

| 问题 | 结果 |
| --- | --- |
| 官方 0.1.11（未打补丁）能否把现有 Vault 的只读引用给沙箱用？ | **能**，通过外部凭据驱动 credential-bridge（UDS），不改一行核心代码 |
| 沙箱里能看到 Vault 明文吗？ | **不能**。沙箱里只有 `openshell:resolve:env:...` 占位符，真值由 supervisor 代理在出站点替换 |
| Vault 侧自己轮换，运行中的沙箱能自动拿到新值吗？ | **不能**（实测 150s 内不刷新）。必须 `provider update`（产生新凭据世代）或重建沙箱 |
| 引用路径由谁把关？ | 两道：驱动的配置白名单（写入口拒绝）+ Vault 自身 ACL（读权限）。缺 path/key 时 fail-closed |

一句话：`只读引用外部 Vault` 这件事，**只有外部扩展能做**；官方 0.1.11 没有只读引用能力，
`vault://…` 之类的字符串对它只是一个普通凭据值（下面第 6 步实测原样注入）。

---

## 第一部分　把集群换成社区官方 0.1.11

### 1. 先备份现网（回退用）

```
kubectl config current-context
helm -n openshell get values openshell
kubectl -n openshell get sts openshell -o yaml
kubectl -n openshell get cm openshell-config -o 'jsonpath={.data.gateway\.toml}'
```

实测备份（`snapshot/20261204T115701Z/`）：helm release `openshell` 用的 chart 是本地 `helm-chart-0.1.7`，
镜像被手工改成 `ghcr.io/nvidia/openshell/gateway:0.1.11-vault-resolver`（自建分支），
`gateway.toml` 里有官方不认识的键：`[openshell.gateway.vault_reference]`、vault 驱动的
`read_only = true`、`reference_path_allowlist`。

### 2. 确认官方 0.1.11 产物存在，并让节点先能拉到

```
curl -s "https://quay.io/api/v1/repository/ai-openshell/gateway/tag/?onlyActiveTags=true&limit=100"
```

实测有 `0.1.11`（gateway / supervisor / sandbox 三个镜像和 chart `oci://quay.io/ai-openshell/charts/openshell:0.1.11` 都在）。

```
ssh root@192.168.5.221 'ctr -n k8s.io images pull --platform linux/amd64 --hosts-dir /etc/containerd/certs.d quay.io/ai-openshell/gateway:0.1.11'
```

（supervisor、sandbox 同理。vm02 上第一次跑因为拉镜像超时，后面重跑即可。）

### 3. 检查 v0.1.11 到底支持哪些凭据相关字段

```
git fetch --depth=1 upstream refs/tags/v0.1.11:refs/tags/v0.1.11
git grep -c "vault_reference" v0.1.11 -- crates/openshell-server/src/config_file.rs
git grep -c "transport" v0.1.11 -- crates/openshell-server/src/config_file.rs
```

实测：`vault_reference` / `reference_path_allowlist` / vault 驱动 `read_only` **都没有**；
`credential_drivers`、`transport`、`socket_path` **有**（外部 UDS 驱动是官方能力）。
→ 换官方版本时，自建键必须删掉，否则网关起不来。

### 4. 渲染新 chart，逐行对比生成出来的 gateway.toml

```
helm pull oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 --untar
helm template openshell ./openshell -n openshell -f values-official-0.1.11.yaml
```

对比结论：与现网只差三处 —— 删掉自建键、`supervisor_image` 变成 `quay.io/ai-openshell/supervisor:0.1.11`、
不选任何外部凭据驱动（走默认加密数据库存储，沿用已有 KEK Secret，既有凭据句柄仍可解析）。

### 5. 升级

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11.yaml
kubectl -n openshell rollout status sts/openshell
```

第一次升级后 CLI 报 `role 'os-user' required`：现网原本把 `[openshell.gateway.oidc] user_role/admin_role` 置空
（mTLS 客户端没有 OIDC 角色），我的原始 port 把它们填成了 `os-user/os-admin`。
在 values 里补回置空后第二次升级即正常：

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11.yaml
```

实测：`quay.io/ai-openshell/gateway:0.1.11` Running，KEK Secret 仍是 11-22 创建的那个（chart 用 `lookup` 复用），
CLI `workspace list` / `provider list` 正常。

### 6. 对照组：官方 0.1.11 + 无扩展，`vault://` 会被怎么对待

先确认旧 provider 在新配置下已经不可用（这条本身就是有用证据）：

```
kubectl -n tenant-b-runtime logs <os-supervisor-xxx>
```

实测报：`provider credential_handles['VAULTPROBE_TOKEN'] references credential driver 'vault' that is not enabled`
→ 句柄带驱动归属，换驱动前必须先清掉旧凭据（`provider delete corp-ref` 在驱动关闭后删不掉，只能临时把原驱动打开再删；
这个残留我在最后没清理，见"遗留"）。

然后新建一个 provider，把引用字符串当普通值存进默认数据库存储：

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider profile import --file vaultprobe-profile.yaml
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-ref --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=vault://secret/myapp/token#value'
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox create --name off-literal --provider bridge-ref \
  --policy bridge-policy.yaml --from nvcr.io/nvidia/base/ubuntu:24.04 --no-tty --detach -- sleep 600
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox exec off-literal --no-tty -- sh -c \
  'echo "ENV=${BRIDGE_TOKEN:-<not-injected>}"; wget -qO- --header="Authorization: Bearer ${BRIDGE_TOKEN}" http://vault-echo.openshell.svc.cluster.local/'
```

实测：

```
ENV=openshell:resolve:env:v8982912677038509705_BRIDGE_TOKEN
AUTH=[Bearer vault://secret/myapp/token#value]
```

→ 官方 0.1.11 完全不理解这个字符串，原样注入。沙箱侧机制是清楚的：环境变量是占位符，真值在代理侧替换。

清理：`sandbox delete off-literal`、`provider delete bridge-ref`（此时默认存储还在，能正常删）。

---

## 第二部分　在 192.168.5.190 构建 credential-bridge

### 7. 取源码

```
ssh root@192.168.5.190 'cd ~/build && git clone --depth 1 https://github.com/fourhu/openshell-credential-bridge.git'
```

实测 HEAD = `79235ba Omit namespace from Vault health checks`，`VERSION` = 0.3.1。

### 8. 构建镜像（构建机没有 Go，走 Dockerfile 里的 golang:1.26 + CGO SQLite）

```
ssh root@192.168.5.190 'cd ~/build/openshell-credential-bridge && docker build --build-arg VERSION=0.3.1 --build-arg REVISION=79235ba -t 192.168.5.221:5000/openshell-credential-bridge:0.3.1 .'
```

实测成功，镜像 103MB。

### 9. 推到集群侧私有 registry（HTTPS 自签 CA，必须先给 docker 配 CA）

```
scp root@192.168.5.221:/root/ca.crt root@192.168.5.190:/etc/docker/certs.d/192.168.5.221:5000/ca.crt
ssh root@192.168.5.190 'docker push 192.168.5.221:5000/openshell-credential-bridge:0.3.1'
```

实测：`digest: sha256:571e0f1fa48e91bf3420b858a15f8e7754a576045659604c7698ecdd72cc81c3`。

### 10. 两个节点预拉（顺便验证 containerd 信任该 registry）

```
ssh root@192.168.5.221 'ctr -n k8s.io images pull --hosts-dir /etc/containerd/certs.d 192.168.5.221:5000/openshell-credential-bridge:0.3.1'
```

实测两节点都 3s 拉完。

### 11. 扩展自身的协议兼容性（不跑起来也能确认）

驱动侧 vendored 的 `proto/credential_driver.proto`、`proto/extension.proto` 与官方 main 逐字节相同：

```
diff cb/proto/credential_driver.proto <(git show origin/main:proto/credential_driver.proto)
```

实测 `IDENTICAL` → 它 README 写的是 v0.1.11，但对当前官方协议无兼容问题。

---

## 第三部分　装配到网关 Pod

### 12. 命名空间内四个对象（PVC / KEK / Vault CA / 驱动配置）

```
kubectl apply -f bridge-pvc.yaml
head -c 32 /dev/urandom > ~/secrets/openshell-bridge-kek.bin   # 32 个原始字节，不要放进 git
kubectl -n openshell create secret generic openshell-bridge-kek --from-file=kek=$HOME/secrets/openshell-bridge-kek.bin
kubectl -n vault-demo get secret vault-prefix-tls -o 'jsonpath={.data.tls\.crt}' | base64 -d > /tmp/x.crt   # 查 SAN 用
kubectl -n openshell get cm vault-ca -o 'jsonpath={.data.ca\.crt}' > vault-ca.crt
kubectl -n openshell create configmap credential-bridge-vault-ca --from-file=ca.crt=vault-ca.crt
kubectl -n openshell create configmap credential-bridge-config --from-file=credential-bridge.yaml=bridge-config.yaml
```

配置要点（`bridge-config.yaml`）：

- `vault.allowedPrefixes: [{mount: secret, prefix: myapp/}]` —— 运维侧第二道闸门，不含 KV v2 的 `data/` 段；
- `storage.allowManaged: true` —— 必须开。网关自己生成的凭据（沙箱 SSH host key、refresh material）要有地方存，
  否则整个租户跑不起来（驱动只有 Vault 引用是只读的，托管值落它自己的 SQLite）；
- `cache.ttl: 0s` —— 测试期关缓存，让每次 resolve 真读 Vault；生产建议 60s；
- `auth.method` 只支持 `kubernetes`（源码里显式校验），所以要 projected SA token + Vault kubernetes auth role。

顺带确认 Vault 侧权限够用（现有 role/policy 已满足，不需要为驱动改策略）：

```
kubectl -n vault-demo exec deploy/vault -- sh -c 'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault read auth/kubernetes/role/openshell'
kubectl -n vault-demo exec deploy/vault -- sh -c 'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault policy read default'
```

实测 role 绑定 SA `openshell`/ns `openshell`，policy 有 `secret/data/myapp/*` read；
`auth/token/lookup-self`、`renew-self` 在 Vault 默认策略里就有，不用额外加。

### 13. 一次性初始化 SQLite（正常启动会拒绝不存在的库）

```
kubectl apply -f bridge-init.yaml
kubectl -n openshell logs bridge-init
```

实测：`{"level":"INFO","msg":"credential storage initialized"}` → 之后 `kubectl -n openshell delete pod bridge-init`。

### 14. 让网关选这个驱动（先看它 fail-closed）

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11-bridge.yaml
kubectl -n openshell logs openshell-0
```

实测网关直接 CrashLoop：

```
transport error: failed to connect to credential driver 'credential-bridge' socket '/run/openshell/credential-bridge.sock': transport error
```

→ 没有 socket 就不启动，没有回退到数据库存储。这是好事，也说明 sidecar 必须和它同 Pod。

### 15. 打 sidecar 补丁

```
kubectl -n openshell patch statefulset openshell --patch-file bridge-sidecar-patch.yaml
kubectl -n openshell delete pod openshell-0
```

（StatefulSet 在 pod 处于 CrashLoopBackOff 时不会自动滚到新 revision，删 pod 强制滚一次。）

踩到的两个权限坑，都记录在补丁注释里：

1. 只挂 `emptyDir` 时驱动报 `socket directory must be private to gateway and driver` —— 驱动要求 socket 目录
   **不能带 other 权限位**（源码 `perm & 0007 == 0`）；
2. 因此需要一个 root initContainer 把目录设成 `65532:1000 2770`：驱动 uid 是 65532，网关 uid/fsGroup 是 1000，
   驱动把 socket 自己 chmod 成 0660，靠 setgid 目录把 socket 属组带给网关，两边才都能连。

实测 pod `2/2 Running`，驱动日志：

```
{"msg":"vault HTTP request","operation":"auth","status":200,"result":"success"}
{"msg":"credential rpc","rpc":"GetCapabilities","code":"OK"}
```

→ projected SA token（`audience: vault`）+ 现有 kubernetes auth role 直接可用，无需新建 Vault role。

### 16. 第三个坑：TLS 主机名

第一次 auth 失败：`{"operation":"auth","reason":"tls_hostname_mismatch"}`。

```
kubectl -n vault-demo get secret vault-prefix-tls -o 'jsonpath={.data.tls\.crt}' | base64 -d | openssl x509 -noout -text
```

实测 SAN 只有 `vault-prefix.vault-demo.svc`、`vault-prefix.vault-demo`、`vault-prefix`、`localhost`，
而我写的是 `vault-prefix.vault-demo.svc.cluster.local`。改成 `https://vault-prefix.vault-demo.svc:8443` 后
`operation":"health","status":200`，全链路通。

（顺带：驱动的 `vault.address` 校验不接受 path/query，所以**不能**用 `api_path_prefix` 那种 `/v1/bu-a/…` 前缀写法；
现网的 `vault-prefix` nginx 同时代理了不带前缀的 `/v1/`，所以能直接用。）

---

## 第四部分　功能验证

### 17. 在 Vault 里放一个已知值（模拟外部发布系统）

```
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv put secret/myapp/token value=bridge-v1'
```

### 18. 用引用创建 provider（此时不读 Vault）

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-ref --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/token#value'
```

实测 `✓ Created provider bridge-ref`；驱动日志只有一条 `StoreCredential code=OK`，没有任何 Vault read。

### 19. 建沙箱并验证注入

```
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox create --name bridge-test --provider bridge-ref \
  --policy bridge-policy.yaml --from nvcr.io/nvidia/base/ubuntu:24.04 --no-tty --detach -- sleep 900
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox exec bridge-test --no-tty -- sh -c \
  'echo "ENV=${BRIDGE_TOKEN:-<not-injected>}"; wget -qO- --header="Authorization: Bearer ${BRIDGE_TOKEN}" http://vault-echo.openshell.svc.cluster.local/'
```

实测：

```
ENV=openshell:resolve:env:v12313922916630447188_BRIDGE_TOKEN
AUTH=[Bearer bridge-v1]
```

驱动日志同一时刻：`{"rpc":"ResolveCredentials","code":"OK","cache_hit":0,"cache_miss":1}` → 是真读了 Vault。
（沙箱能正常起来也顺带证明托管凭据那条路径——SSH host key——走 SQLite 是通的。）

### 20. Vault 侧轮换：运行中的沙箱不会自动换

```
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv put secret/myapp/token value=bridge-v2'
```

之后 10 次 exec（每 15s，共 150s）全部还是 `AUTH=[Bearer bridge-v1]`，驱动日志里**没有新的 ResolveCredentials**。

原因：这个引用字符串作为凭据值本身没变，OpenShell 没有"值已变更"的信号，supervisor 侧解析结果被缓存；
驱动侧 `cache.ttl: 0s` 帮不上忙。→ **只读引用的新鲜度由 OpenShell 的凭据世代决定，不由 Vault 决定。**

### 21. 唯一的推送路径：provider update（换新世代）

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider update bridge-ref \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/token#value' --wait --timeout 60
```

实测回执 `Installed: credentials=true, policy=true, future process environment=true`；新进程里
`ENV=openshell:resolve:env:v1149542877267162669_BRIDGE_TOKEN`（占位符换新）、
`AUTH=[Bearer bridge-v2]`，驱动日志 `ResolveCredentials ... cache_miss:34/35`。

（要在长驻进程里不换占位符，profile 里可以开 `stable_placeholder: true`，v0.1.11 支持；本次没测。
它同样需要一次 provider update 才重新解析。）

### 22. 白名单外的引用：写入口就拒绝

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-out --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/other/secret#value'
```

实测：`code: 'The caller does not have permission ...' message: "Vault reference is outside allowed prefixes"`
→ 不会退化成普通字符串存储（这正是"引用必须有出处"的边界；也意味着换驱动前先删旧凭据）。

### 23. 白名单内但 Vault 里不存在：fail-closed

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider update bridge-ref \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/missing#value' --wait --timeout 30
```

实测：创建能过（存时不读 Vault），安装阶段失败——
`{"rpc":"ResolveCredentials","code":"NotFound"}`、`{"operation":"read","reason":"not_found","status":404}`，
CLI 报就绪等待未完成；不会注入空值。改回正确引用后立即恢复 `AUTH=[Bearer bridge-v2]`。

### 24. 删除 provider 不动外部密钥

```
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox delete bridge-test
openshell --gateway k8s-221 --workspace tenant-b-runtime provider delete bridge-ref
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv get -field=value secret/myapp/token'
```

实测仍返回 `bridge-v2`。

---

## 现在的集群状态与回退

- helm release `openshell` = 官方 chart `openshell-0.1.11`（revision 56），镜像
  `quay.io/ai-openshell/gateway:0.1.11`，`supervisor_image = quay.io/ai-openshell/supervisor:0.1.11`，
  凭据驱动 `credential_drivers = ["credential-bridge"]`（UDS）。
- 网关 Pod `2/2 Running`：`credential-bridge-socket-setup` + 原生 sidecar `credential-bridge`
  + `openshell-gateway`。SQLite 在 PVC `openshell-bridge-data`，KEK 在 Secret `openshell-bridge-kek`。
- 回退到"官方 0.1.11 不带扩展"：

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11.yaml
kubectl -n openshell delete pod openshell-0
```

- sidecar 不在 chart 里，**每次 helm upgrade 之后都要重新打** `bridge-sidecar-patch.yaml`。

## 遗留 / 未覆盖

- 旧 `corp-ref` provider 删不掉：它的句柄属于已关闭的 `vault` 驱动。要清就得临时把原 vault 驱动打开再删
  （`default` 里的 `vaultprobe`、`tenant-a-runtime` 里的 `dburl` 同理）。这正是官方文档那条规则的现实版：
  **换驱动前先删受影响的凭据**。
- 没测：`stable_placeholder` 的取值传播、HA/多副本（驱动文档要求单活网关）、SQLite 与 KEK 备份恢复、KEK 轮转、
  驱动的 `/metrics`、Vault 故障与恢复（`failFast: false` 路径）、升级/回滚时新旧驱动混合版本的句柄行为。
- KEK 明文在 `~/secrets/openshell-bridge-kek.bin`（32 原始字节，与 PVC 分开备份；丢了 = 托管凭据全废）。
- 本地状态目录：`snapshot/20261204T115701Z/`（升级前备份）、`values-official-0.1.11.yaml`（基线）、
  `values-official-0.1.11-bridge.yaml`（带扩展）、`bridge-config.yaml`、`bridge-sidecar-patch.yaml`、
  `bridge-pvc.yaml`、`bridge-init.yaml`、`vaultprobe-profile.yaml`、`bridge-policy.yaml`。
