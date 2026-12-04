# 大白话版：不改 OpenShell 一行代码，能不能让沙箱用上 Vault 里已有的密钥？

时间：2026-12-04
我的环境：自己的两台虚拟机组成的 K8s（192.168.5.221 / .222），另有一台编译机 192.168.5.190，
        集群里还跑着一个 Vault（在 `vault-demo` 命名空间）。
被测的东西：别人写的一个插件 `openshell-credential-bridge` 0.3.1（commit `79235ba`）。
被改的 OpenShell：从"我自己改过源码的版本"退回"官方发布的 0.1.11"。

## 一句话答案

**能。** 官方 OpenShell 0.1.11 一行代码都不用改，挂上这个插件，就能让沙箱用 Vault 里现成的密钥去访问外部服务。

但有三件事要先说清楚（都是实测出来的，不是猜的）：

1. **沙箱里看不到真值。** 沙箱里的环境变量是一串假字符串（占位符），沙箱发出的请求经过代理时，代理才把假字符串换成真密钥。真密钥从来不进沙箱。
2. **Vault 里自己改了值，正在跑的沙箱不会自动换。** 我等了 150 秒、请求了 10 次，还是旧值。要让它换，必须在 OpenShell 这边"重新保存一次这个 provider"（或者重建沙箱）。
3. **能不能读哪个路径，有两道门。** 插件自己的配置白名单 + Vault 自己的权限。读不到就报错，不会给空值糊弄过去。

顺便回答我自己上一轮的疑问：官方 0.1.11 **完全没有**"Vault 引用"这个概念。我在 OpenShell 源码里查了 v0.1.11 这个 tag，
配置里没有 `vault_reference`、没有 vault 驱动的 `read_only`。也就是说：
你写 `vault://...` 这种字符串，官方版本只会把它当成一段普通文本原样塞进沙箱（第 6 步实测证明）。
所以"只读复用已有 Vault"这件事，**只能靠插件做**。

---

## 第一部分　先把集群换回官方 0.1.11

### 1. 动手前先把现在的状态存一份，出问题能回去

```
helm -n openshell get values openshell
kubectl -n openshell get sts openshell -o yaml
kubectl -n openshell get cm openshell-config -o 'jsonpath={.data.gateway\.toml}'
```

存下来的东西在 `snapshot/20261204T115701Z/`。当时状态：用的是我自己打包的 chart，
镜像是我自己编译的 `0.1.11-vault-resolver`，配置文件里有几个官方版本根本不认识的字段。

### 2. 确认官方真的发布了 0.1.11，节点能下载

```
curl -s "https://quay.io/api/v1/repository/ai-openshell/gateway/tag/?onlyActiveTags=true&limit=100"
```

看到了 `0.1.11`：网关、supervisor、sandbox 三个镜像和 Helm chart 都有。然后先在两台节点上手动拉一次，省得等会儿卡在下载上：

```
ssh root@192.168.5.221 'ctr -n k8s.io images pull --platform linux/amd64 --hosts-dir /etc/containerd/certs.d quay.io/ai-openshell/gateway:0.1.11'
```

### 3. 看官方 0.1.11 支持哪些配置字段（这一步决定我要删什么）

```
git fetch --depth=1 upstream refs/tags/v0.1.11:refs/tags/v0.1.11
git grep -c "vault_reference" v0.1.11 -- crates/openshell-server/src/config_file.rs
git grep -c "transport" v0.1.11 -- crates/openshell-server/src/config_file.rs
```

结果：`vault_reference`（我加的只读引用功能）没有；
`credential_drivers`、`transport`、`socket_path`（挂外部插件的能力）**有**。
→ 所以升级前必须把我那些私有字段删掉，否则网关起不来。

### 4. 先把新配置生成出来看一遍，别直接推

```
helm pull oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 --untar
helm template openshell ./openshell -n openshell -f values-official-0.1.11.yaml
```

对比现在正在跑的配置，只差三处：删掉我的私有字段、supervisor 镜像换成官方的、暂时不挂任何插件
（先用 OpenShell 自带的加密数据库存密钥，这样老账号还能用）。

### 5. 升级

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11.yaml
kubectl -n openshell rollout status sts/openshell
```

第一次升级后命令行报错：`role 'os-user' required`。原因：我这集群原本把 OIDC 的角色要求设成空
（我用的是客户端证书登录，没有 OIDC 角色），我照抄旧 values 时把它填成了 `os-user`，就把我挡在外面了。
把它改回空再升级一次就好了。

结果：官方 `quay.io/ai-openshell/gateway:0.1.11` 正常跑，命令行能列工作区。
顺便确认了一件事：加密密钥的那个 Secret 还是原来那个（chart 会复用已有的），所以老数据没废。

### 6. 关键对照实验：官方版本 + 不挂插件，会怎么处理 `vault://...`

先看看老账号还管不管用。看沙箱的 supervisor 日志：

```
kubectl -n tenant-b-runtime logs <os-supervisor-开头的某个pod>
```

报的是：这个 provider 的密钥属于 `vault` 驱动，而 `vault` 驱动现在没开。
→ 说明 OpenShell 的每个密钥记录上都写着"存在哪个驱动里"，换存储之前必须先把老密钥删掉。
（我有个老 provider `corp-ref` 因此删不掉了，因为它的驱动已经关了——这条我留在最后当遗留问题。）

然后我新建一个 provider，把 `vault://...` 当普通文本存进数据库：

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider profile import --file vaultprobe-profile.yaml
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-ref --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=vault://secret/myapp/token#value'
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox create --name off-literal --provider bridge-ref \
  --policy bridge-policy.yaml --from nvcr.io/nvidia/base/ubuntu:24.04 --no-tty --detach -- sleep 600
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox exec off-literal --no-tty -- sh -c \
  'echo "ENV=${BRIDGE_TOKEN:-<not-injected>}"; wget -qO- --header="Authorization: Bearer ${BRIDGE_TOKEN}" http://vault-echo.openshell.svc.cluster.local/'
```

看到的：

```
ENV=openshell:resolve:env:v8982912677038509705_BRIDGE_TOKEN
AUTH=[Bearer vault://secret/myapp/token#value]
```

两点都印证了：沙箱里的环境变量确实是假的占位符；而 `vault://...` 被原封不动当成密码发出去了。
**这就是"官方版本没有这个能力"的直接证据。**

（收尾：删掉这个沙箱和 provider。）

---

## 第二部分　在编译机上做插件镜像

### 7. 取源码

```
ssh root@192.168.5.190 'cd ~/build && git clone --depth 1 https://github.com/fourhu/openshell-credential-bridge.git'
```

拿到的是 `79235ba`，版本号 0.3.1。

### 8. 编译

编译机上没装 Go，所以直接用它的 Dockerfile（里面自带 golang:1.26 + SQLite）：

```
ssh root@192.168.5.190 'cd ~/build/openshell-credential-bridge && docker build --build-arg VERSION=0.3.1 --build-arg REVISION=79235ba -t 192.168.5.221:5000/openshell-credential-bridge:0.3.1 .'
```

成功，镜像 103MB。

### 9. 推到我自己的镜像仓库

我的镜像仓库是 HTTPS + 自签证书，所以先把证书放到编译机上，不然推不上去：

```
scp root@192.168.5.221:/root/ca.crt root@192.168.5.190:/etc/docker/certs.d/192.168.5.221:5000/ca.crt
ssh root@192.168.5.190 'docker push 192.168.5.221:5000/openshell-credential-bridge:0.3.1'
```

### 10. 让 K8s 节点先把镜像拉下来

```
ssh root@192.168.5.221 'ctr -n k8s.io images pull --hosts-dir /etc/containerd/certs.d 192.168.5.221:5000/openshell-credential-bridge:0.3.1'
```

两台都是 3 秒拉完。

### 11. 顺便确认它跟官方协议对得上（不用跑起来就能查）

它自带的接口定义文件跟官方当前版本一模一样：

```
diff cb/proto/credential_driver.proto <(git show origin/main:proto/credential_driver.proto)
```

结果 `IDENTICAL` → 虽然它的说明里写的是 v0.1.11，但接口没变，能对接。

---

## 第三部分　把它装到网关旁边

前提：这个插件跟网关是通过一个本机 socket 文件说话的，所以**必须和网关在同一个 Pod 里**。

### 12. 先建它需要的四样东西：一块盘、一把钥匙、Vault 的证书、它自己的配置

```
kubectl apply -f bridge-pvc.yaml
head -c 32 /dev/urandom > ~/secrets/openshell-bridge-kek.bin
kubectl -n openshell create secret generic openshell-bridge-kek --from-file=kek=$HOME/secrets/openshell-bridge-kek.bin
kubectl -n openshell get cm vault-ca -o 'jsonpath={.data.ca\.crt}' > vault-ca.crt
kubectl -n openshell create configmap credential-bridge-vault-ca --from-file=ca.crt=vault-ca.crt
kubectl -n openshell create configmap credential-bridge-config --from-file=credential-bridge.yaml=bridge-config.yaml
```

配置里三个地方要注意（见 `bridge-config.yaml`）：

- `allowedPrefixes` 只写了 `secret` 这个库下的 `myapp/`：这就是第一道门，只允许读这一片。
- `allowManaged: true` 必须打开。因为除了"引用 Vault 的密钥"，OpenShell 自己也会生成一些密钥
  （比如沙箱的 SSH 主机密钥）。这些没地方存，整个集群就跑不起来。开了以后它们存在插件自己的 SQLite 里。
- `cache.ttl: 0s`：测试期间把缓存关掉，每次都要真去读 Vault。生产上建议 60 秒。

顺便检查了 Vault 那边权限够不够（结论：够，不用改）：现有的 Vault 角色只允许 SA `openshell` 登录，
策略里已经有 `secret/data/myapp/*` 的读权限；插件还要的"查自己 token / 续期"这两项 Vault 默认策略里就有。

### 13. 先把它的数据库初始化一次（不初始化它拒绝启动）

```
kubectl apply -f bridge-init.yaml
kubectl -n openshell logs bridge-init
```

看到 `credential storage initialized`，然后把这个一次性 Pod 删掉。

### 14. 让网关改用这个插件（顺便看它有多严格）

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11-bridge.yaml
kubectl -n openshell logs openshell-0
```

网关直接起不来，报：连不上 `credential-bridge` 的 socket。
→ 它不会偷偷退回自带的数据库存储，宁可不开工。这是好事，但也说明插件必须先起来。

### 15. 把插件塞进网关的 Pod

```
kubectl -n openshell patch statefulset openshell --patch-file bridge-sidecar-patch.yaml
kubectl -n openshell delete pod openshell-0
```

（Pod 一直在重启的时候，StatefulSet 不会自动换新配置，所以手动删一次 Pod。）

这里踩了两个"文件权限"的坑，我都写在补丁文件的注释里了：

1. 直接把共享目录挂进去，插件报错 `socket directory must be private to gateway and driver`
   —— 它要求放 socket 的目录**不能对所有用户开放**。
2. 于是加了一个临时的小容器，把那个目录设成"插件的用户属主、网关的用户组、权限 2770"。
   因为插件会把自己创建的 socket 收紧成只有属主和同组可写，靠这个组设置，网关才连得上。

改完以后 Pod `2/2 Running`，插件日志：

```
{"msg":"vault HTTP request","operation":"auth","status":200,"result":"success"}
{"msg":"credential rpc","rpc":"GetCapabilities","code":"OK"}
```

→ 它用网关的服务账号令牌登录 Vault 成功，用的就是现成的 Vault 角色，没新建任何东西。

### 16. 第三个坑：证书名字对不上

一开始登录 Vault 失败：`tls_hostname_mismatch`。查证书：

```
kubectl -n vault-demo get secret vault-prefix-tls -o 'jsonpath={.data.tls\.crt}' | base64 -d | openssl x509 -noout -text
```

证书里只写了 `vault-prefix.vault-demo.svc` 这几个名字，我写成了 `vault-prefix.vault-demo.svc.cluster.local`。
改成证书里有的那个名字之后就通了。

（还有一点：插件的地址不允许带路径，所以企业版那种"路径前缀"写法它用不了。
我这里前面那层代理正好两种路径都转发，所以没影响。）

---

## 第四部分　正式验一验

### 17. 先在 Vault 里放一个已知的值

```
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv put secret/myapp/token value=bridge-v1'
```

### 18. 建 provider，填的不是密码，而是"密码在 Vault 的位置"

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-ref --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/token#value'
```

结果：`✓ Created provider bridge-ref`。插件日志只有一条"存"操作，**没有去读 Vault**——它只记位置，不搬值。

### 19. 起沙箱，看真值能不能带上

```
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox create --name bridge-test --provider bridge-ref \
  --policy bridge-policy.yaml --from nvcr.io/nvidia/base/ubuntu:24.04 --no-tty --detach -- sleep 900
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox exec bridge-test --no-tty -- sh -c \
  'echo "ENV=${BRIDGE_TOKEN:-<not-injected>}"; wget -qO- --header="Authorization: Bearer ${BRIDGE_TOKEN}" http://vault-echo.openshell.svc.cluster.local/'
```

结果：

```
ENV=openshell:resolve:env:v12313922916630447188_BRIDGE_TOKEN
AUTH=[Bearer bridge-v1]
```

沙箱里还是假字符串，但请求出去时带的是 **Vault 里的真值**。插件日志同时刻有一条"读"记录，说明真去 Vault 取了。
（另外，沙箱能正常起来，说明 OpenShell 自己生成的那些密钥走插件的 SQLite 也没问题。）

### 20. Vault 里改成新值，正在跑的沙箱不会自动跟上

```
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv put secret/myapp/token value=bridge-v2'
```

之后我每 15 秒请求一次，一共 10 次、150 秒，全都是旧值 `bridge-v1`，插件日志里也没有新的读记录。

为什么：在 OpenShell 看来这个凭据的值（那串"位置"文本）没变，它不知道 Vault 那头变了，
所以它把上次取到的真值一直缓存着用。插件那边关缓存没用，缓存不在它这里。
**结论：能不能拿到新值，取决于 OpenShell 什么时候重新去取，而不是 Vault 什么时候改的。**

### 21. 让它重新去取的办法：重新保存一次 provider

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider update bridge-ref \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/token#value' --wait --timeout 60
```

回执里写 `Installed: credentials=true ...`，沙箱里新进程的占位符换成了新的一串，请求带的是 `bridge-v2`，
插件日志出现新的读记录。

（还有一种做法是在 profile 里打开 `stable_placeholder: true`，官方 0.1.11 支持，这样占位符不变、
长驻进程不用重启。这次我没测。但不管怎样，都得先有上面那次"重新保存"。）

### 22. 只读白名单外的路径：在建 provider 这一步就被挡住

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-out --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/other/secret#value'
```

结果：`Vault reference is outside allowed prefixes`。
→ 不会退而求其次把这段文本当普通密码存下来。想读就是读不到，宁可报错。

### 23. 白名单内但 Vault 里没有这个键：也是报错，不给空值

```
openshell --gateway k8s-221 --workspace tenant-b-runtime provider update bridge-ref \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/missing#value' --wait --timeout 30
```

结果：创建这一步能过（因为存的时候不读 Vault），到下发给沙箱时失败：
插件返回 `NotFound`（Vault 404），命令行报告"就绪等待没完成"。改回正确的引用立刻恢复。

### 24. 删掉 provider，Vault 里的东西还在

```
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox delete bridge-test
openshell --gateway k8s-221 --workspace tenant-b-runtime provider delete bridge-ref
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv get -field=value secret/myapp/token'
```

还是 `bridge-v2`。→ 它真的只是"引用"，不搬数据也不删数据。

---

## 现在集群是什么样，怎么退回干净状态

- 网关已经是官方 0.1.11（chart 也是官方的），带这个插件（配置见 `values-official-0.1.11-bridge.yaml`），Pod `2/2 Running`。
- 想退回"官方 0.1.11、不带插件"：

```
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.11 -n openshell -f values-official-0.1.11.yaml
kubectl -n openshell delete pod openshell-0
```

- 一个要记住的点：插件不在 chart 里。升级后要确认它还在：`kubectl -n openshell get sts openshell -o 'jsonpath={.spec.template.spec.initContainers[*].name}'`
  如果少了就重新打 `bridge-sidecar-patch.yaml`。（12 月 4 日那次升 0.1.12-pre.2 时补丁没被冲掉，但不能指望每次都这样。）

## 没做的事 / 要注意的事

- 老 provider `corp-ref` 删不掉了：它的密钥记录属于已经关掉的 `vault` 驱动。要清就得先把那个驱动临时打开再删。
  这条正是官方文档那句话的现场版：**换存储之前先把受影响的密钥删掉。**
- 没验证：`stable_placeholder` 的效果、多副本（插件要求只能有一个活跃网关）、SQLite 和钥匙的备份恢复、
  换钥匙、Vault 挂掉再恢复、插件自带的监控指标。
- 那 32 字节的钥匙在 `~/secrets/openshell-bridge-kek.bin`，**没进 git**。它和那块盘要分开备份，两个都丢就等于所有托管密钥作废。
- 用到的文件都在这个目录里：两个 values（干净版 / 带插件版）、插件配置、Pod 补丁、建盘、初始化、
  测试用的 profile 和网络策略、以及升级前的状态备份 `snapshot/`。

---

# 补测（同一天下午）：升到最新版 0.1.12-pre.2 再跑一遍，顺便把“Vault 刷新能不能做”说清

## 先把“刷新（rotation）”这件事说明白

前面那句“Vault 里改了值，正在跑的沙箱不会自动换”，**不是**说刷新做不了。要分两件事看：

- **去取的那一刻，拿到的一定是 Vault 当前的值。** 实测：把插件自己的缓存关掉后，它每次被调用都真的去读 Vault。
- **什么时候才会被叫去取**：只在“这个沙箱该用哪一份凭据”发生变化时——新建沙箱、挂载 provider、任何一次 provider 写入。
  只改 Vault 不算“变化”。

这次我盯得更久：改完 Vault 后连续 6 分钟、每 30 秒请求一次，全是旧值；这 6 分钟里插件只被调用过 2 次，
而那 2 次都发生在建沙箱的时刻。

机制（源码里能看到）：supervisor 确实每十几秒问一次网关“有没有变化”，但网关只比对一个由 **provider 记录和
绑定关系**算出来的指纹（`provider_env_revision`），没变就把上一次的解析结果原样发回去。Vault 里的内容不在这个指纹里。

**要让 Vault 的轮换自动到达沙箱，两条正路：**

1. **让 OpenShell 认为“凭据换了一版”** —— 就是那条 `provider update`（实测执行完，下一个进程拿到的就是新值）。
   把它做成一个小外部更新器：定时读 Vault，发现值变了就跑一次 update，这就是自动化做法。
   再在 profile 里打开 `stable_placeholder: true`，连沙箱里的占位符都不用换，长驻进程无感。（stable_placeholder 本身这次没测。）
2. **让密钥走“现铸”的路。** 凭据如果配了 OAuth refresh 或 token grant，网关是在**每次铸造短时 token 时**才去存储里取刷新材料
   （官方文档原话：Secret material is resolved from the active credential driver only while the gateway mints a new short-lived token）。
   这条路上 Vault 里的材料轮换会在下一次铸造自动生效。我自己那个 `vault_reference` 分支（#6125）就是把 Vault 做成
   workspace secret 的只读解析器，走的正是这条路。（完整 OAuth 链路这次没搭，需要一个假 token 端点。）

一句话：**能不能自动跟上，取决于这个凭据在 OpenShell 里是“静态值”还是“会去铸造的东西”。**

## 补充实测：加一个 10 秒的监控循环，Vault 的更新到了沙箱

配的东西：

- profile `bridgeprobe-stable`（`profile-stable.yaml`）：与 `bridgeprobe` 完全一样，只多一行 `stable_placeholder: true`。
- provider `bridge-ref`，`BRIDGE_TOKEN=hcv:secret/data/myapp/token#value`。
- 沙箱 `rotate-test` 的主进程就是一个循环，每 10s 请求一次 `vault-echo`，把看到的值写进 `/tmp/chain.log`：

  ```sh
  while :; do
    wget -qO- --header="Authorization: Bearer ${BRIDGE_TOKEN}" \
      http://vault-echo.openshell.svc.cluster.local/ >> /tmp/chain.log 2>&1
    sleep 10
  done
  ```

- 监控循环 `rotation-watcher.sh`：每 10s 读一次 Vault 的值，与自己上一次的比，不同就跑
  `openshell provider update bridge-ref --credential 'BRIDGE_TOKEN=hcv:...' --wait --timeout 60`。

时间线（UTC）：

```text
13:52:18  vault kv put secret/myapp/token value=rot-2
13:52:24  watcher: vault value changed: rot-1 -> rot-2, pushing provider update
          Installed: credentials=true, policy=true, future process environment=true
          Wait: complete
13:52:32  /tmp/chain.log 里第一条 rot-2（同一个没重启的进程）
```

取证方法：最后一行写入时间 `13:56:12`，`grep -c` 得到 rot-1 共 10 行、rot-2 共 23 行，间隔 10s
→ 首条 rot-2 = 13:56:12 − 22×10s = **13:52:32**。

结论：

- 端到端 **14 秒**（监控间隔 10s + 请求间隔 10s）。
- `stable_placeholder: true` 有效：进程手里的占位符还是原来那串（进程不重启、环境变量不变），代理已经把它解析成新值。
- 脚本只是原型：只处理“值变了”，没处理“Vault 里没了”（读到空值就跳过）、多 provider、失败重试。
- 本次用到的 `rotate-test` / `bridge-ref` / `bridgeprobe-stable` 已删除。

## 升级怎么做（values 一个字没改）

版本是由命令行 `--version` 决定的，两个 values 文件跟版本无关，可以直接复用。

### 25. 升级前把网关的数据库搬到本地（想退回 0.1.11 时用）

```bash
kubectl apply -f db-backup.yaml
kubectl -n openshell cp openshell/db-backup:/data/gateway-db-backup.tgz snapshot/gateway-db-0.1.11-backup.tgz
kubectl -n openshell delete pod db-backup
```

`db-backup.yaml` 用的是插件那个镜像当工具箱（它带 shell 和 tar），挂上网关的数据盘把 `openshell.db` 连 WAL 一起打包。
注意备份容器要 `runAsUser: 0`，因为库文件是 uid 1000、权限 0600。

### 26. 升到 0.1.12-pre.2

```bash
helm upgrade openshell oci://quay.io/ai-openshell/charts/openshell --version 0.1.12-pre.2 -n openshell -f values-official-0.1.11-bridge.yaml
kubectl -n openshell patch statefulset openshell --patch-file bridge-sidecar-patch.yaml
kubectl -n openshell delete pod openshell-0
```

几点实测：

- 新 chart 的 values 跟 0.1.11 差别很小（只是把资源默认值挪走了），我那份 values 直接可用；
- 这次插件的补丁**没有被升级冲掉**（`patch` 报 no change），但还是要按上面那条“检查 initContainers 名字”的办法确认一遍；
- quay.io 下载慢（约 500KB/s），网关镜像起了 7 分钟才开始跑，这是我这边网络的问题，不是配置问题。

### 27. 最新版仍然没有“只读引用”能力

```bash
git fetch --depth=1 upstream refs/tags/v0.1.12-pre.2:refs/tags/v0.1.12-pre.2
for k in vault_reference reference_path_allowlist read_only credential_drivers; do git grep -c "$k" v0.1.12-pre.2 -- crates/openshell-server/src/config_file.rs; done
```

结果：`vault_reference` / `reference_path_allowlist` / `read_only` 都没有；`credential_drivers` 有。
→ 到 0.1.12-pre.2 为止，“只读引用外部 Vault”还是只能靠插件。

### 28. 复测（跟 0.1.11 完全一样）

```bash
kubectl -n vault-demo exec deploy/vault -- sh -c \
  'VAULT_TOKEN=root VAULT_ADDR=http://127.0.0.1:8200 vault kv put secret/myapp/token value=new-v1'
openshell --gateway k8s-221 --workspace tenant-b-runtime provider create --name bridge-ref --type bridgeprobe \
  --credential 'BRIDGE_TOKEN=hcv:secret/data/myapp/token#value'
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox create --name new-test --provider bridge-ref \
  --policy bridge-policy.yaml --from nvcr.io/nvidia/base/ubuntu:24.04 --no-tty --detach -- sleep 900
openshell --gateway k8s-221 --workspace tenant-b-runtime sandbox exec new-test --no-tty -- sh -c \
  'wget -qO- --header="Authorization: Bearer ${BRIDGE_TOKEN}" http://vault-echo.openshell.svc.cluster.local/'
```

实测：

| 步骤 | 0.1.11 | 0.1.12-pre.2 |
| --- | --- | --- |
| 建沙箱后请求 | `AUTH=[Bearer bridge-v1]`（真值） | `AUTH=[Bearer new-v1]`（真值） |
| 只改 Vault，等 6 分钟 | 旧值，插件未被调用 | 旧值，6 分钟内插件只被调 2 次（都在建沙箱） |
| `provider update` 后再请求 | 新值 | 新值（`AUTH=[Bearer new-v2]`） |
| 沙箱里的环境变量 | 占位符 | 占位符 |

## 现在集群停在哪儿

- 集群跑的是 **0.1.12-pre.2**（chart + 网关/supervisor 镜像都是这个版本），插件照常工作，Pod `2/2 Running`。
- **0.1.11 的一切都留在本地**：`snapshot/20261204T115701Z/`（当时的 values、STS、gateway.toml）和
  `snapshot/gateway-db-0.1.11-backup.tgz`（数据库含 WAL）。
- 真要退回 0.1.11：除了换回旧 chart/镜像，还要把那份 tgz 解回 `openshell-data-openshell-0` 这块盘——
  新版本已经写过库，只换镜像不保证能读旧数据；解回备份等于回到备份那一刻。
