# Mount a Vault field as a file in staging

**Where should the file appear?** Pick one row. Follow [steps 1–4 in the Helm installation guide](INSTALL.md), then open just the guide in that row.

| Goal | Where the file appears | Finish here |
| --- | --- | --- |
| My agent opens a certificate or configuration file by path | Inside the sandbox at `/etc/vault-secrets/service-token` | [A. Mount a sandbox file](sandbox-files.md) |
| My OpenShell provider uses an `hcv:` credential | Inside the Gateway Pod's OCB container only | [B. Read a mounted file through OCB](gateway-files.md) |

**Start here:** [Install CSI and verify a test file](INSTALL.md). Use the commands in the guide. The numbered manifests and login script in this folder are older lab examples and are unnecessary for staging.

After the test passes, follow [Certificates and agent configuration](vault-file-formats.md).

**Other setups.** See [Vault Agent files](https://github.com/AIAgentRuntime/openshell-credential-bridge/blob/90bedcd7fd5515cca2f371a35c4df559bb7cbec5/docs/advanced.md#mounted-credential-files) or the [workspace broker](https://github.com/AIAgentRuntime/openshell-credential-bridge/blob/90bedcd7fd5515cca2f371a35c4df559bb7cbec5/charts/openshell-credential-bridge/README.md) for per-workspace Vault roles without CSI. A provider credential, including a decoded PEM, never creates a sandbox file.

## Who does what?

| Person | Task |
| --- | --- |
| Workspace user | Choose the target, create the test sandbox or provider, then check the result. |
| Vault owner | Bind a read-only role to the consuming account, create the test field and rotate it once. |
| Cluster administrator | Check or install CSI, approve the volume and run the probe. |
| Gateway operator | Review Helm changes and verify provider reads over mTLS for route B. |

If your account only has read access, share the relevant steps with the owners. You do not need a Vault admin token.
