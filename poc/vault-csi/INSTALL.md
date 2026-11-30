# Vault-CSI + OpenShell Gateway 安装明细（k8s-221）

> 目标：Vault KV → secrets-store-csi-driver + vault-csi-provider → 静态 CSI PV/PVC →
> OpenShell sandbox（路 A，纯原生 driver-config）。判定依据与坑见 `README.md`。
> 环境：vm01（192.168.5.221，control-plane）/ vm02（192.168.5.222），K8s v1.37.2，containerd 2.4.2。
> 本地 kubectl context `k8s-221`，helm 从 Mac 跑。本文步骤 2026-11-23 实跑通过（evidence 在同目录）。
>
> **当前集群状态（2026-11-26 核对）**：driver/provider/SPC/PV/PVC 都已装好，
> gateway `allowDriverConfig: true` 已开（openshell release rev 53）。
> 本文既是重装手册，也是现有环境的核对清单；已存在的步骤跳过即可。
> 注意：`secrets-store` helm release 目前是 **failed** 状态（rev 4，一次 `--reuse-values`
> upgrade 撞上 immutable CSIDriver 所致）——driver 本体运行正常，但下次 upgrade 前先处理（见 §3）。

---

## 0. 前置

```bash
# Mac 上
kubectl --context k8s-221 get nodes        # vm01 / vm02 都 Ready
helm --kube-context k8s-221 list -A        # openshell / gatekeeper / secrets-store
```

- 两节点从 docker.io / registry.k8s.io 拉镜像常被中间设备打断
  （`x509: certificate is valid for *.facebook.com` / `connection reset`）。
  **先做 §1 镜像预导入，再装 chart**，否则 DS 会卡在 ImagePullBackOff。
- Vault dev 已在 ns `vault-demo`（Deployment `vault`，root token `root`，
  svc `vault` ClusterIP 10.103.125.108:8200）。dev 模式内存存储：**Pod 重建后 KV 全丢，
  要重跑 §2.2 种子**。没有 Vault 时按 §2.1 装。

## 1. 镜像预导入（两个节点都要）

```bash
# Mac 上（crane 走本地网络拉，绕开节点上的中间设备）
mkdir -p /tmp/csi-images && cd /tmp/csi-images
crane pull registry.k8s.io/csi-secrets-store/driver:v1.6.2            driver.tar
crane pull registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.16.0 registrar.tar
crane pull registry.k8s.io/sig-storage/livenessprobe:v2.18.0          liveness.tar
crane pull hashicorp/vault-csi-provider:1.7.4                         provider.tar

for h in 192.168.5.221 192.168.5.222; do
  scp -O *.tar root@$h:/tmp/
  ssh root@$h 'for f in /tmp/*.tar; do ctr -n k8s.io images import "$f"; done'
done
```

注意 `ctr -n k8s.io`（kubelet 用的 namespace），导入后 `crictl images | grep -E 'driver|provider'` 核对。
chart 里 imagePullPolicy 默认 IfNotPresent，本地有就不会再去拉。

## 2. Vault（已有则跳到 2.2）

### 2.1 dev Vault（仅 POC；生产按 openshell4/production 约定）

```bash
kubectl create namespace vault-demo
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: vault, namespace: vault-demo}
spec:
  replicas: 1
  selector: {matchLabels: {app: vault}}
  template:
    metadata: {labels: {app: vault}}
    spec:
      containers:
        - name: vault
          image: hashicorp/vault:1.20.1
          args: ["server","-dev","-dev-root-token-id=root","-dev-listen-address=0.0.0.0:8200"]
          env: [{name: VAULT_DISABLE_MLOCK, value: "true"}]
          ports: [{containerPort: 8200, name: http}]
          readinessProbe: {httpGet: {path: /v1/sys/health, port: 8200}, initialDelaySeconds: 3}
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 400Mi}}
---
apiVersion: v1
kind: Service
metadata: {name: vault, namespace: vault-demo}
spec:
  selector: {app: vault}
  ports: [{name: http, port: 8200, targetPort: 8200}]
EOF
kubectl --context k8s-221 -n vault-demo wait --for=condition=Ready pod -l app=vault --timeout=120s
```

### 2.2 种子 KV（Vault Pod 每次重建后都要重跑）

```bash
kubectl --context k8s-221 -n vault-demo exec deploy/vault -- sh -c '
  export VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root
  vault kv put secret/csi/db url="postgres://demo-app:CSI-v1-DEMO@db.tenant-a.svc:5432/app"'
```

dev 模式自带 KV v2 挂在 `secret/`。provider 里路径要写 **`secret/data/csi/db`**（带 `data/`），
写 `secret/csi/db` 是 404。

## 3. secrets-store-csi-driver（helm）

```bash
helm repo add csi-secrets-store https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts
helm --kube-context k8s-221 install secrets-store csi-secrets-store/secrets-store-csi-driver \
  --version 1.6.2 -n secrets-store --create-namespace \
  --set enableSecretRotation=true \
  --set rotationPollInterval=30s
```

- `enableSecretRotation=true` + `rotationPollInterval=30s` → 不重启沙箱轮转（实测 ~25s 传播）。
- ns `secrets-store` 需要 privileged PSA（`10-provider.yaml` 里带 Namespace 定义；
  若 helm 先建了 ns，补标签：
  `kubectl label ns secrets-store pod-security.kubernetes.io/enforce=privileged --overwrite`）。
- **现有 release 是 failed 状态**：重装/升级前先
  `helm --kube-context k8s-221 uninstall secrets-store -n secrets-store`
  （CRD 和手工建的 CSIDriver 不会被删，DS 会重建，沙箱挂载短暂中断）。
  升级时**不要指望 helm 改 CSIDriver**——它 immutable，chart 渲染出不同 spec 会让整个 release 失败（已踩）。

## 4. CSIDriver 补 `Persistent`（路 A 的硬前置）

chart 只声明 `Ephemeral`；kubelet 挂静态 PV 时报
`volume mode "Persistent" not supported by driver`。`volumeLifecycleModes` immutable，
patch 会被拒，只能删了重建：

```bash
kubectl --context k8s-221 delete csidriver secrets-store.csi.k8s.io
kubectl --context k8s-221 apply -f - <<'EOF'
apiVersion: storage.k8s.io/v1
kind: CSIDriver
metadata: {name: secrets-store.csi.k8s.io}
spec:
  attachRequired: false
  podInfoOnMount: true
  requiresRepublish: true          # 轮转重挂必需；手工建时 chart 不会替你补
  volumeLifecycleModes: [Ephemeral, Persistent]
EOF
```

删建之间节点上已有挂载不受影响（CSIDriver 对象只在 attach/mount 决策时读）。
要固化就把 CSIDriver 从 release 里拆出来由平台自管（README §6.3）。

## 5. vault-csi-provider（DaemonSet，不是 sidecar）

```bash
kubectl --context k8s-221 apply -f 10-provider.yaml
kubectl --context k8s-221 -n secrets-store rollout status ds/vault-csi-provider
```

要点（都在 yaml 注释里）：
- socket 必须叫 **`vault.sock`**（driver v1.6.2 只认 `<provider>.sock`；`provider-vault.sock` → `provider not found`）。
- `hostNetwork: true` + `tolerations: [{operator: Exists}]`（vm01 是 NoSchedule control-plane，
  不加 toleration 就只有 vm02 有 provider，沙箱调度到 vm01 就挂不上）。
- 身份：POC 用 `VAULT_TOKEN=root` 放在 provider 自己（DS 环境里），**沙箱内零凭据**。
  生产换 provider 侧 AppRole/K8s auth + 每租户 role。
- HMAC RBAC（Role/RoleBinding 在同一 yaml）：缺了会
  `Error generating HMAC key … Mounted secrets will not be assigned a version`，轮转版本号没了。
- **hostNetwork 的 DNS 坑**：默认 dnsPolicy 下 provider 解析不了集群 svc 名，
  所以 SPC 的 `vaultAddress` 用 ClusterIP（§6）。想用 `vault.vault-demo.svc` 域名，
  给 DS 加 `dnsPolicy: ClusterFirstWithHostNet`（未实测，ClusterIP 是已验证路径；
  代价是 Vault svc 重建换 IP 后要改 SPC）。

## 6. SPC + 静态 PV + 带批准标签的 PVC

```bash
kubectl --context k8s-221 apply -f 30-vault-pvc.yaml
kubectl --context k8s-221 -n tenant-a-runtime get pvc vault-csi-pvc   # Bound
```

- `30-vault-pvc.yaml` 里 `vaultAddress: http://10.103.125.108:8200` 是 Vault svc 的 ClusterIP，
  重装 Vault 后核对：`kubectl -n vault-demo get svc vault`。
- PVC 两个标签是 **gateway resource admission 亲自查的**（不是只靠 Gatekeeper）：
  `openshell.ai/sandbox-attachable=true` + `openshell.ai/sandbox-attachable-workspace=tenant-a-runtime`。
  换 workspace 就换第二个标签值。PV 是集群级对象，不需要标签。
- 静态绑定三件套：PV `storageClassName: ""` + `claimRef` 钉死 PVC；PVC `volumeName` 钉死 PV；
  `volumeHandle` 全集群唯一。PV reclaimPolicy=Retain，清场要单独删 PV。
- 同文件里的 `csi-pvc-ctl` Pod 是普通 Pod 正向对照（C0b），可先跑它确认 CSI 链路本身健康，
  再进沙箱——失败时能把"CSI 坏了"和"OpenShell 拒了"分开。

## 7. 配置 OpenShell gateway

### 7.1 开 `allow_driver_config`（默认 false；当前已开，核对即可）

```bash
helm --kube-context k8s-221 get values openshell -n openshell | grep -A2 allowDriverConfig
# 期望：allowDriverConfig: true
```

没有则：

```bash
helm --kube-context k8s-221 get values openshell -n openshell -o yaml > /tmp/cur.yaml
printf 'server:\n  drivers:\n    kubernetes:\n      allowDriverConfig: true\n' > /tmp/dc.yaml
helm --kube-context k8s-221 upgrade openshell oci://ghcr.io/nvidia/openshell/helm-chart \
  --version 0.1.7 -n openshell -f /tmp/cur.yaml -f /tmp/dc.yaml
```

**helm upgrade 后必查 mTLS 证书链**（本集群踩过的 CA split-brain）：
`openshell-client-tls` 的客户端证书 AKI 必须等于 `openshell-server-tls` **ca.crt** 的 SKI；
不等就 force reissue Certificate `openshell-client` 并刷新 CLI mtls 目录。
信任锚分发用 `openshell-ca-tls` 的 **tls.crt**（不是它的 ca.crt key，那是旧 CA）。

### 7.2 这个开关的边界

- gateway 级（不是 per-workspace/per-user）：开了之后所有 workspace 都能用 driver-config，
  但能挂哪些 PVC 仍由批准标签 + workspace 匹配管（`resource_admission.rs`）。
- driver-config 卷闭集只有 `persistent_volume_claim`（+ emptyDir/downwardAPI/gateway 私有 Secret）；
  写 `csi`/`configMap`/`secret` 直接 `unknown field` 拒。
- 用户自己的数据盘走**同一个开关同一个数组**：平台建 PVC 打同款标签，
  driver-config `volumes` 里加第二个条目即可，与密钥 PVC 共存。

### 7.3 CLI 登录（Keycloak token TTL 30 min，跑一半会过期）

```bash
bash 00-login.sh os-tadmin        # 非交互刷新；profile 须已 openshell gateway add
openshell -g os-tadmin whoami
```

## 8. 端到端验证

```bash
WS=tenant-a-runtime
DC='{"kubernetes":{"volumes":[{"name":"vault","persistent_volume_claim":{"claim_name":"vault-csi-pvc","read_only":true}}],"containers":{"agent":{"volume_mounts":[{"name":"vault","mount_path":"/etc/vault-secrets","read_only":true}]}}}}'

openshell -g os-tadmin --workspace $WS sandbox create --name vcsi-install-check \
  --from nvcr.io/nvidia/base/ubuntu:24.04 --cpu 50m --memory 64Mi \
  --detach --restart-policy never --driver-config-json "$DC"

openshell -g os-tadmin --workspace $WS sandbox exec vcsi-install-check -- cat /etc/vault-secrets/database-url
# 期望：postgres://demo-app:CSI-v1-DEMO@...

# 轮转（不重启沙箱，~25s 内新值）
kubectl --context k8s-221 -n vault-demo exec deploy/vault -- sh -c '
  export VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root
  vault kv put secret/csi/db url="postgres://demo-app:CSI-v2-ROTATED@db.tenant-a.svc:5432/app"'
sleep 30
openshell -g os-tadmin --workspace $WS sandbox exec vcsi-install-check -- cat /etc/vault-secrets/database-url
# 期望：CSI-v2-ROTATED

# 沙箱内零凭据
openshell -g os-tadmin --workspace $WS sandbox exec vcsi-install-check -- sh -c 'env | grep -ic vault'   # 0
```

- 挂 `/etc/...` 在 policy 基线内，不用改 policy；挂基线外路径（如 `/vault/secrets`）
  必须 **create 时** `--policy 60-policy-vault-path.yaml`，或 `policy set` + `stop`/`start`（热更新不开路径）。
- 挂载用目录，**不要 subPath**（轮转是 `..data` 原子换链，subPath 钉旧 inode）。
- 清场：`sandbox delete vcsi-install-check`；全清见 README §4 末尾。

## 9. 故障速查

| 症状 | 原因 | 修法 |
| --- | --- | --- |
| `provider not found` | socket 名不是 `vault.sock` | §5 |
| `volume mode "Persistent" not supported` | CSIDriver 只有 Ephemeral | §4 删重建 |
| 挂上但文件 404 / 空 | secretPath 少 `data/`；或 Vault Pod 重建后 KV 丢了 | §2.2 |
| `Error generating HMAC key` | provider 缺 secrets RBAC | §5（10-provider.yaml 自带） |
| 沙箱建不出：`unsupported external resource attachment` | PVC 缺批准标签 / workspace 不匹配；或 CR 里出现 csi 卷 | §6 / 路 B 用 Pod 级 Assign |
| `sandbox driver config is disabled` | gateway 没开 allowDriverConfig | §7.1 |
| 某节点上的沙箱挂不上 | 该节点没 provider（toleration）或镜像没导入 | §1 / §5 |
| helm upgrade 后 CLI `unknown ca` | 客户端证书还是旧 CA 签的 | §7.1 证书核对 |
| `Permission denied`（文件在但读不了） | sandbox policy 路径没放行 | create 时 --policy，或 set+stop/start |
| exec 报 token 过期 | Keycloak 30 min TTL | `bash 00-login.sh` |