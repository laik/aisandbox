# OpenShell Gateway：同时服务外部（公共 CA 证书）与内部 mTLS 证书

> 源码分析结论，基于 `laik/OpenShell` 仓库（分析时 HEAD ≈ v0.1.11+1）。
> 问题：gateway 能否同一个监听器同时给外部客户端（公共 CA / ACME 证书）和内部客户端（内部 CA mTLS）服务？

## 结论

**支持，且早已实现**：服务器端证书按 **TLS SNI 双证书**下发（`DualCertResolver`）。
该特性自 v0.1.5 之前就存在（首个引入 commit 在 `sdk/go/v0.1.3` tag），**v0.1.11 完整包含**，v0.1.11 → HEAD 无 TLS 相关改动。

**限制**：客户端证书验证（`client_ca_path` / `require_client_auth`）是**全局的**，不区分 SNI。
rustls 0.23 的 `ClientCertVerifier` 接口拿不到 SNI，无法按域名决定是否要求客户端证书。

## 机制

配置入口 `crates/openshell-core/src/config.rs` 的 `TlsConfig`：

```toml
[openshell.gateway.tls]
cert_path  = "..."   # 内部证书（chart CA / 私有 CA 签发）
key_path   = "..."
client_ca_path       = "..."            # 内部客户端 CA（可选）
require_client_auth  = false            # 见下方"推荐配置"

# 外部证书（ACME / 公共 CA），按 SNI 下发：
external_cert_path    = "/etc/openshell/certs/external.pem"
external_key_path     = "/etc/openshell/certs/external-key.pem"
external_server_names = ["gw.example.com"]   # 支持精确匹配和单层通配符 *.example.com
```

实现在 `crates/openshell-server/src/tls.rs`：

- `DualCertResolver`（实现 rustls `ResolvesServerCert`）：
  SNI 命中 `external_server_names` → 返回外部证书；其余连接（**含无 SNI**）→ 返回内部证书。
- `validate_external_cert_config`：cert/key 必须成对出现，names 不能为空，否则启动报错。
- 证书热加载：文件监听 + 1s 防抖 + 原子 swap，监听目录覆盖内部/外部证书与 CA 全部路径。
- `crates/openshell-server/src/lib.rs` 构建 `TlsAcceptor::from_files(...)` 时把 external 三字段传入。

客户端 mTLS 认证链（`crates/openshell-server/src/multiplex.rs`）：

- `build_server_config` 只建**一个** `WebPkiClientVerifier`，对所有连接生效：
  - `require_client_auth = true`：所有客户端都必须出示内部 CA 客户端证书 → 纯外部客户端连不上。
  - `require_client_auth = false`（rustls `allow_unauthenticated`）：客户端证书**可选**。
- `mtls_auth.enabled = true` 时，带证书的连接映射为用户主体（`IdentityProvider::Mtls`，证书 OU 映射角色，`OU=operator` + `operator_enabled` 为 operator 主体）。
- 无客户端证书的连接走 bearer token / OIDC 认证链（`build_authenticator_chain` + `AuthGrpcRouter`）。

## 推荐配置（外部公共证书 + 内部 mTLS 并存）

```toml
[openshell.gateway.tls]
client_ca_path       = "/etc/openshell/certs/client-ca.pem"
require_client_auth  = false        # 外部客户端无需客户端证书
external_cert_path   = "/etc/openshell/certs/external.pem"
external_key_path    = "/etc/openshell/certs/external-key.pem"
external_server_names = ["gw.example.com"]

[openshell.gateway.mtls_auth]
enabled = true                      # 内部客户端证书 → 用户主体
```

- 外部用户：SNI 命中 → 收到公共 CA 证书，无客户端证书，用 token/OIDC 认证。
- 内部用户：无 SNI / 内部域名 → 收到内部证书，带内部 CA 客户端证书，mTLS 认证。

K8s + Helm 更省事：设 `certManager.serverIssuerRef.name`，chart 自动用 cert-manager 签发的外部证书填上述字段
（见 `deploy/helm/openshell/templates/_toml.tpl`；本仓库 `certmanager.md` 已有内网域名场景的说明——内网域名签不了公共证书时该路线不适用，只能私有 CA）。

## 如果要求"外部连接完全不触碰内部客户端 CA"

现有配置做不到（客户端验证全局），两条改造路线：

1. 自定义 `ClientCertVerifier`——但 rustls 不把 SNI 传给 verifier，需要额外手段拿到连接上下文，改动较大。
2. **双监听器**：参照 metrics listener 模式（`lib.rs` 中 `metrics_tls` 独立 `TlsAcceptor` + 独立 reload worker），外部/内部各起一个监听器、各配各的证书与客户端 CA。改动可控，是更现实的方案。

## 版本支持速查

| 版本 | SNI 双证书 | 备注 |
|---|---|---|
| ≤ v0.1.3 之前 | ❌ | 未引入 |
| v0.1.5 ~ v0.1.11 | ✅ | `DualCertResolver` 均在；v0.1.11 → HEAD 无 TLS 改动 |

## 未验证项

- 未在 v0.1.11 上实际跑双证书握手（仅读该 tag 源码）。
- Helm chart 的 cert-manager 模板细节未逐行核对。
- 风险：`require_client_auth = false` 意味着内部 mTLS 是"可选"而非强制；若安全要求内部链路必须证书认证，此方案不满足，需走双监听器改造。