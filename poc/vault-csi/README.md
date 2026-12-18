# Mount one Vault file in an OpenShell sandbox

Read the Vault KV v2 field `token` from `secret/data/team-a/service` as **`/etc/vault-secrets/service-token`**. Run the commands from `poc/vault-csi`.

## 1. Install once per cluster

**Already installed? Skip to step 2.** The cluster needs both the Secrets Store CSI Driver with `Persistent` support and the Vault CSI provider. [Install missing components with Helm](INSTALL.md).

## 2. Prepare the file once per workspace

Ask your Vault owner to grant the sandbox Pod's service account in its runtime namespace read access to the test document through Kubernetes auth. You need no Vault admin token. The Gateway must allow driver configuration (`server.drivers.kubernetes.allowDriverConfig=true`).

Have the platform administrator edit [mount.yaml](mount.yaml) and run the commands below. Replace `https://vault.example.com`, `team-a-reader`, the secret path and field. Check the auth mount and audience with the Vault owner. Replace `team-a` with the runtime namespace in the namespace fields and use a unique PV name and handle. The workspace label must match the OpenShell workspace name.

```bash
kubectl create -f mount.yaml
kubectl -n team-a get pvc vault-files
```

Wait for `Bound`. This creates the Vault field mapping and a read-only volume claim. The claim uses `ReadWriteOnce`. Stop the previous sandbox before reusing it on another node.

## 3. Create a sandbox and check the file

Sign in to your Gateway. Replace `team-a` with your workspace name. [driver.json](driver.json) mounts the claim in the agent container.

```bash
openshell --workspace team-a sandbox create --name vault-demo \
  --from nvcr.io/nvidia/base/ubuntu:24.04 --detach \
  --driver-config-json "$(cat driver.json)"
```

Once the sandbox is running, check the file without printing its contents.

```bash
openshell --workspace team-a sandbox exec -n vault-demo -- \
  sh -ec 'f=/etc/vault-secrets/service-token; test -r "$f"; test -s "$f"; test ! -w "$f"; echo PASS'
```

`PASS` means the agent can read a nonempty file and cannot write to it. For the next sandbox, repeat only step 3 with a new name.
