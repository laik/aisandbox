# 05 · 用 OpenShell 发布 OpenCode Web 并分析上传的订单

**用户故事**　作为分析师，我希望上传一份订单 CSV，在浏览器中用内网模型汇总销售额，无需把模型密钥交给同事或放进项目文件。平台管理员负责开通服务。当前 POC 的网页入口仅允许映射为 `openshell-admin` 的账号，演示时由管理员操作。

**已有实例**　登录 [OpenCode Web](https://192.168.5.221:31880/) 即可使用。样例文件已上传，可以直接跳到[验收用例](#验收用例)。要换一份文件，先完成下方 CLI 登录，再执行第 4 步末尾的补传命令。请勿重复创建已有资源。

**新建实例**　在已部署 OCB 的当前集群按 1–5 执行。命令从 `aisandbox` 仓库根目录运行，使用同一个 Bash 终端。所需[配置和示例文件](opencode-web/)都在此仓库。

## 环境与登录

- Mac 上使用 OpenShell CLI 0.1.10、jq、Go、SSH。网关为 0.1.11。管理机 `root@192.168.5.190` 可通过 kubectl 读取公开 CA 和计算 guard 摘要。浏览器需信任集群 CA，并能将 `openshell-vm.home.rapa` 解析到 `192.168.5.221`。
- 集群已预载 `openshell-local/opencode-demo:v1`。已有 [OCB](../credential-bridge/verify-0.1.11-credential-bridge.md) 和 Vault KV v2 挂载点 `secret`。OCB 的 `vault.auth.roles.default` 指向 `openshell-default-opencode`，只需读取 `secret/data/default/opencode/llm`。该路径须在 OCB 允许列表内。
- 当前控制台已为 `default/opencode-web` 配置独立的 Keycloak 入口和 `openshell-web-guard` Secret。原生 expose 创建网关路由。浏览器入口、证书和回调地址由控制台部署提供，换名字或换集群时需同步配置。

首次注册会打开浏览器。使用独立的配置目录，避免切换原来的默认网关。

```bash
set -eo pipefail
d=poc/usage/opencode-web
export XDG_CONFIG_HOME="$HOME/.config/openshell-ocb"
gw=ocb-31161
dir="$XDG_CONFIG_HOME/openshell/gateways/$gw"
mkdir -p "$dir/mtls"
ssh root@192.168.5.190 'kubectl -n t-00000-os-gw get cm console-gateway-ca -o json' |
  jq -er '.data["ca.crt"]' > "$dir/mtls/ca.crt"
ssh root@192.168.5.190 'kubectl -n t-00000-os-gw get cm oidc-issuer-ca -o json' |
  jq -er '.data["ca.crt"]' > "$dir/issuer.crt"
export SSL_CERT_FILE="$dir/issuer.crt"
if [[ -f "$dir/metadata.json" ]]; then
  openshell gateway login "$gw"
else
  openshell gateway add https://openshell-vm.home.rapa:31161 --name "$gw" \
    --oidc-issuer https://openshell-vm.home.rapa:31443/realms/aisanbox \
    --oidc-client-id openshell-ocb-cli --oidc-audience openshell-cli
fi
export OPENSHELL_GATEWAY="$gw"
openshell --workspace default service list -o json
```

## 1. 在 Vault 创建模型凭据

使用已登录目标 Vault 的 CLI。以下命令从本机 OpenCode 的 local provider 读取密钥，通过标准输入写入，避免在终端打印密钥。不要打开 shell 跟踪。先核对端点与 [profile](opencode-web/profile.yaml) 一致。

```bash
set +x
llm=$(jq -ce '.provider.local.options |
  select(.baseURL == "http://192.168.5.190:8080/v1" and (.apiKey | type == "string" and length > 0)) |
  {api_key: .apiKey, base_url: .baseURL, model: "qwen4-35b-a3b"}' \
  "$HOME/.config/opencode/opencode.json")
printf '%s\n' "$llm" | vault kv put -mount=secret -cas=0 default/opencode/llm -
unset llm
vault kv metadata get -mount=secret default/opencode/llm
```

`-cas=0` 只允许首次写入。当前开发模式 Vault 重启会丢失数据和授权配置。推理 API 使用内网 HTTP，生产环境需使用 HTTPS 和持久化 Vault。

## 2. 导入 Profile 并创建 Provider

```bash
openshell --workspace default profile import -f "$d/profile.yaml"
openshell --workspace default provider create \
  --name opencode-llm --type strata-opencode \
  --credential 'OPENAI_API_KEY=hcv:secret/data/default/opencode/llm#api_key'
```

KV 命令使用逻辑路径，OCB 引用使用含 `data/` 的 KV v2 API 路径。[OpenCode 配置](opencode-web/opencode.json)只使用环境变量占位符。新建 Provider 后还需用真实模型请求验证授权。

## 3. 创建 Sandbox 时用 `--upload` 上传订单文件

[示例 CSV](opencode-web/orders-demo.csv) 包含 5 条模拟订单，其中一条已取消。目标路径末尾的斜杠表示保留原文件名。只上传可以供沙箱所有使用者读取的数据。

```bash
config=$(jq -ce . "$d/opencode.json")
openshell --workspace default sandbox create \
  --name opencode-web --from openshell-local/opencode-demo:v1 \
  --provider opencode-llm --policy "$d/policy.yaml" \
  --env HOME=/sandbox/home --env OPENCODE_DISABLE_MODELS_FETCH=true \
  --env OPENCODE_DISABLE_AUTOUPDATE=true --env "OPENCODE_CONFIG_CONTENT=$config" \
  --upload "$d/orders-demo.csv:/sandbox/" \
  --detach
openshell --workspace default sandbox get opencode-web -o json | jq .phase
```

等到 Ready 且显示 `Files uploaded` 后继续。OpenShell CLI 0.1.10 不允许 `create --upload` 与末尾的启动命令同时使用。下一步先核对文件，再启动 Web 服务。[策略](opencode-web/policy.yaml)允许写入工作目录和网页终端需要的 `/dev/pts`。

## 4. 校验文件并启动 OpenCode Web

```bash
openshell --workspace default sandbox exec opencode-web --no-tty -- \
  cat /sandbox/orders-demo.csv | diff - "$d/orders-demo.csv"
openshell --workspace default sandbox exec opencode-web --no-tty -- sh -ec '
  cd /sandbox
  test -r orders-demo.csv
  nohup /usr/local/bin/opencode web --pure --hostname 127.0.0.1 --port 4096 \
    </dev/null >/tmp/opencode-web.log 2>&1 &
  sleep 2
'
openshell --workspace default sandbox exec opencode-web --no-tty -- \
  curl -fsS --max-time 5 http://127.0.0.1:4096/global/health
```

`diff` 无输出且退出码为 0 表示内容一致，健康检查应返回 `"healthy":true`。若服务仍在启动，稍后仅重试健康检查。按此流程创建时 OpenCode 是后台进程，沙箱重启后需要重新执行启动命令。集群中原有的 `opencode-web` 使用主进程启动，已在运行，无需重复启动。

**可选补传**　仅当沙箱已存在且需要更新文件时执行。目标同名文件会被覆盖。

```bash
openshell --workspace default sandbox upload opencode-web "$d/orders-demo.csv" /sandbox/
```

## 5. 安装鉴权代理并发布服务

新沙箱首次运行时编译并上传 [guard](opencode-web/guard.go)。仅将 Secret 的 SHA-256 摘要发送到沙箱。已有代理在运行时跳到下面的服务查询。

```bash
digest=$(ssh root@192.168.5.190 'bash -eo pipefail -s' <<'REMOTE'
kubectl -n t-00000-os-gw get secret openshell-web-guard -o jsonpath='{.data.token}' |
  base64 -d | grep -Ex '[0-9a-f]{64}' | tr -d '\n' | sha256sum | cut -d' ' -f1
REMOTE
)
[[ "$digest" =~ ^[0-9a-f]{64}$ ]]
tmp=$(mktemp -d)
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags '-s -w' \
  -o "$tmp/web-guard" "$d/guard.go"
openshell --workspace default sandbox upload opencode-web "$tmp/web-guard" /sandbox/ --no-git-ignore
rm "$tmp/web-guard"
rmdir "$tmp"
openshell --workspace default sandbox exec opencode-web --no-tty -- sh -c "
  chmod 700 /sandbox/web-guard || exit 1
  nohup /sandbox/web-guard $digest </dev/null >/tmp/web-guard.log 2>&1 &
  sleep 1
  test \"\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:4097/)\" = 401"
openshell --workspace default service expose opencode-web 4097 \
  --authorization-mode bearer-passthrough
```

查询服务并确认目标为 `4097`，授权模式为 `bearer_passthrough`。

```bash
openshell --workspace default service list opencode-web -o json
```

浏览器通过 Keycloak 登录后，控制台经网关将专用 Bearer 发给 4097。guard 校验后移除凭据并转至 4096。**不要直接发布 4096**，否则会绕过这层登录。网关返回的 `.localhost` 地址用于 Host 路由，浏览器请打开下方入口。

## 验收用例

**UC-01 · 上传数据后进行分析**　打开 [OpenCode Web](https://192.168.5.221:31880/)，选择 Strata 的 `qwen4-35b-a3b`，新建对话并发送以下内容。

> 只使用 read 工具读取 /sandbox/orders-demo.csv。仅统计 status 为 paid 的订单，按区域汇总金额并按金额降序列出，最后给出已付款笔数和总金额。不要修改文件。

2026-12-17 在 `default/opencode-web` 实测，上传后的文件与本地一致。通过 Keycloak 入口调用 OpenCode 会话 API 得到以下结果，已取消的 A003 未计入。

| 区域 | 已付款金额（元） |
| --- | ---: |
| 华东 | 180 |
| 华北 | 90 |
| 华南 | 80 |
| **合计（4 笔）** | **350** |

**UC-02 · 检查访问控制**　用无登录状态的浏览器打开首页，应跳转至 Keycloak。以下请求模拟直接访问网关，未提供专用凭据应返回 `401`。

```bash
curl -sS --cacert "$dir/mtls/ca.crt" -o /dev/null -w '%{http_code}\n' \
  -H 'Host: default--opencode-web.openshell.localhost:8080' \
  https://openshell-vm.home.rapa:31161/global/health
```

**UC-03 · 核对网页终端**　登录后打开 Terminal，运行 `cat /sandbox/orders-demo.csv`，应看到表头和 5 条记录。

### 按需取消发布

以下操作会中断网页访问，保留 Sandbox、文件和 Vault 记录。恢复时只需重新执行第 5 步的 `service expose` 命令。

```bash
openshell --workspace default service delete opencode-web
```
