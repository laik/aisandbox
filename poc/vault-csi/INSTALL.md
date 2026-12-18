# Cluster setup (once)

Run from `poc/vault-csi` as a cluster administrator with Helm 3, kubectl and Mike Farah yq v4. This example uses an existing Vault server with a trusted TLS certificate.

```bash
kubectl get csidriver secrets-store.csi.k8s.io -o jsonpath='{.spec.volumeLifecycleModes}{"\n"}'
kubectl get daemonsets -A | grep -E 'secrets-store|vault-csi'
```

Skip each component already installed. If the driver lists only `Ephemeral`, ask the cluster owner about persistent volume support before continuing. Do not reinstall or delete a shared driver.

## Secrets Store CSI Driver

The [Helm post-renderer](persistent-mode) adds `Persistent` for OpenShell volume claims. Keep it for upgrades.

```bash
helm repo add csi-secrets-store https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts
helm install secrets-store csi-secrets-store/secrets-store-csi-driver \
  --version 1.6.2 -n secrets-store --create-namespace \
  --post-renderer ./persistent-mode --wait
```

## Vault CSI provider

Set your Vault URL in [provider.yaml](provider.yaml). This release installs only the provider.

```bash
helm repo add hashicorp https://helm.releases.hashicorp.com
helm install vault-csi hashicorp/vault --version 0.32.0 \
  -n secrets-store --create-namespace -f provider.yaml --wait
kubectl -n secrets-store get daemonsets
```

When READY matches DESIRED for both components, [mount the file](README.md#2-prepare-the-file-once-per-workspace).
