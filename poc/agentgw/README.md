# agentgateway × OpenShell × Keycloak：A2A / MCP 验证（2026-12-09）

验证目标：agent 跑在 OpenShell sandbox 里，经 OpenShell gateway 暴露，注册到
agentgateway；agentgateway 用集群里已有的 Keycloak（realm `aisanbox`）做 JWT 身份验证；
测通 A2A 与 MCP 两条链路。

## 架构

```mermaid
flowchart LR
    C["client<br/>(curl / A2A / MCP 客户端)"]

    subgraph kc["Keycloak · identity ns"]
        KC["realm: aisanbox<br/>NodePort :31443<br/>JWKS 集群内 :8080"]
    end

    subgraph vm01["vm01 · 192.168.5.221"]
        AGW["agentgateway v1.8.1 :3000<br/>jwtAuth strict<br/>issuer=aisanbox, aud=openshell-cli"]
    end

    subgraph cls["k8s-221 集群"]
        subgraph os["OpenShell gateway · openshell ns :31761"]
            SR["service routing<br/>按 Host 路由<br/>(*--a2ademo--*).openshell.localhost"]
        end
        subgraph sbx["sandbox a2ademo · default ns"]
            A2A["A2A echo agent<br/>:9999"]
            MCPS["MCP server (streamable HTTP)<br/>:8000/mcp"]
        end
    end

    C -- "1. password grant 拿 JWT" --> KC
    C -- "2. 请求 + Bearer JWT" --> AGW
    AGW -. "3. 验签 (JWKS)" .-> KC
    AGW -- "4a. /a2a/* (A2A 协议解析)" --> SR
    AGW -- "4b. /mcp (MCP 协议解析)" --> SR
    SR -- "9999" --> A2A
    SR -- "8000" --> MCPS
```

```
client (带 Keycloak JWT)
  → agentgateway v1.8.1 @ vm01:3000        jwtAuth strict, issuer/aud=openshell-cli
      ├─ /a2a/*  → https://default--a2ademo--a2a.openshell.localhost:31761
      └─ /mcp    → https://default--a2ademo--mcp.openshell.localhost:31761/mcp
                    （OpenShell gateway 按 Host 路由到 sandbox a2ademo 的 127.0.0.1:9999/8000）
```

- agentgateway：vm01 上的独立二进制（`/opt/agw/`，config.yaml 见本目录），
  没进 k8s——最少活动部件。
- Keycloak 验证：`issuer=https://openshell-vm.home.rapa:31443/realms/aisanbox`，
  `audiences=[openshell-cli]`；JWKS 走集群内明文
  `http://10.100.217.192:8080/...`（agentgateway 的 jwks.url 不支持自定义 CA，
  而 Keycloak 证书是私有 CA——shortcut：生产应给 agentgateway 挂 CA 或走 https+jwks 文件轮换）。
- OpenShell 侧：gateway 需 `enable_gateway_service_routing=true`（本次经 helm 打开，
  顺手把之前手工 patch 的 credential-bridge 配置固化进了 values，见 /tmp/os-values-flat.json 的思路）。
  sandbox 镜像 `192.168.5.221:5000/a2a-demo:4`（Dockerfile + 两个 server 在本目录）。

## 复现要点（踩过的坑）

1. sandbox 启动命令必须用 `openshell sandbox create ... -- <cmd>` 显式传；
   不传则只跑 `bash -l`，镜像 CMD 被忽略。
2. OpenShell runtime 对主进程拒绝读 `/opt/*`（EACCES，exec 进去却正常）→ 文件放 `/usr/local/share/`。
3. 节点 containerd 对 `192.168.5.221:5000` 配的是 https 但 registry 实际是 http →
   镜像直接 `ctr -n k8s.io images import` 进两个节点，tag `:N` + IfNotPresent 绕开 pull。
4. OpenShell 边界隔离：节点/cell 外直连 sandbox Pod IP 不通，必须走 gateway 的
   `<ws>--<sandbox>--<service>.openshell.localhost` Host 路由（vm01 /etc/hosts 指到 192.168.5.221）。
5. vm01 的 inotify per-user 实例数(128)曾被占满导致 agentgateway 起不来：
   `sysctl fs.inotify.max_user_instances=512`。
6. vm01 上已有 ate-system 的 atenet-router pod 内跑着另一个 agentgateway（容器内进程，
   宿主机 pkill 会误伤），别用宽泛的 pkill。
7. agentgateway 的 MCP target `host` 字段不能带端口（用 host+port+path 三字段）。
8. A2A route 带 path 前缀时，`/a2a/.well-known/agent-card.json` 会原样转发给后端 →
   测试 agent 在所有 GET 路径上都返回 card。

## 测试结果（均实测）

| 用例 | 结果 |
|---|---|
| 无 token / 伪造 token → agentgateway | 401（reason=JwtAuth） |
| alice 的 Keycloak token → A2A agent card | 200，card 里 url 被改写为网关地址 |
| alice token → A2A SendMessage | TASK_STATE_COMPLETED，echo 文本回传 |
| 网关日志身份 | `jwt.sub=alice, agentgateway.user=alice@aisanbox.example, group=os-user, a2a.method=SendMessage` |
| alice token → MCP initialize/tools/list/tools/call | 全部通过（session 由网关管理，echo/sandbox_info 两个 tool） |

## 复现命令

```bash
# token（alice/poc3pass，openshell-cli 是 public client，可 password grant）
TOK=$(curl -sk -X POST https://openshell-vm.home.rapa:31443/realms/aisanbox/protocol/openid-connect/token \
  -d grant_type=password\&client_id=openshell-cli\&username=alice\&password=poc3pass | jq -r .access_token)

# A2A
curl -H "authorization: Bearer $TOK" http://192.168.5.221:3000/a2a/.well-known/agent-card.json
curl -X POST http://192.168.5.221:3000/a2a -H "authorization: Bearer $TOK" \
  -H 'content-type: application/json' -H 'A2A-Version: 1.0' \
  -d '{"jsonrpc":"2.0","id":"1","method":"SendMessage","params":{"message":{"role":"ROLE_USER","messageId":"m1","parts":[{"text":"hi"}]}}}'

# MCP（initialize 拿 mcp-session-id，再 tools/list / tools/call）
curl -X POST http://192.168.5.221:3000/mcp -H "authorization: Bearer $TOK" \
  -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":"1","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}'
```

agentgateway 进程：vm01 `/opt/agw/run.sh`（nohup/setsid 起的，没做 systemd unit——shortcut）。