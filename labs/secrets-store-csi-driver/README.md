# Azure Key Vault Secrets Store CSI on AKS Flex Node

> [!IMPORTANT]
> **Status: Interim evaluation lab until the AKS-managed Key Vault add-on supports Flex nodes directly.** Keep the add-on on AKS-managed nodes and run the upstream driver and Azure provider on Linux Flex nodes only. This is not a managed Flex deployment or a release commitment.
>
> **Last validated:** 2026-12-08. AKS `1.37.1`, AKS Flex Node `v0.3.0`, Unbounded-Net `v0.21.0`, Ubuntu 24.04 amd64 host and worker rootfs `v20261031`. The managed driver `v1.5.7-6` and provider `v1.8.2-16` mounted a Key Vault secret on the system node; the self-managed driver `v1.6.2` and provider `v1.8.2` mounted the same secret on Flex. Both used AKS identity binding. Direct Entra egress was not tested.

This lab tests the coexistence configuration discussed at https://github.com/Azure/AKSFlexNode/issues/249#issuecomment-7422679051. The add-on owns the shared `CSIDriver` and CRDs; the Flex manifests install only node components and their RBAC.

## Prerequisites

- Follow the **Public AKS Cluster With Unbounded-Net And Cross-Region VNet-Peered Flex Node** lab for the no-CNI cluster, Flex pool, VNet peering, Unbounded sites and Ubuntu worker bootstrap: https://github.com/Azure/AKSFlexNode/blob/main/docs/labs/aks-public-cluster-unbounded-net-vnet-peering.md. The live test used the same peered topology in one region, East US 2.
- Use fresh, dedicated resource groups. You need the upstream lab permissions, permission to create an AKS identity binding and its federated credential, permission to create and grant Key Vault roles, and Kubernetes cluster-admin access. Identity-binding prerequisites: https://learn.microsoft.com/en-us/azure/aks/identity-bindings.
- Use an authenticated Azure CLI session and verify the target subscription before creating resources. Run the commands below from `labs/secrets-store-csi-driver` in Bash with `kubectl`, `jq`, `envsubst`, and `openssl`. Use a kubectl version compatible with the target AKS version.
- The Flex provider needs cluster DNS, access to the AKS API server token proxy, and HTTPS access to Key Vault. This lab uses a public API endpoint. AKS identity binding requires that API server VNet integration be off; it does not require a public endpoint.

## What changes from the upstream Flex lab?

| Layer | Change for Key Vault CSI coexistence |
| --- | --- |
| AKS cluster | Enable OIDC and workload identity, omit API server VNet integration, and **leave the Key Vault add-on off at cluster creation**. |
| Add-on installation | **Wait for the workload's AKS identity binding to succeed before enabling the add-on.** Check that its `CSIDriver` requests `api://AKSIdentityBinding`; do not patch it. |
| Flex nodes | Keep the upstream VNet-peered Unbounded-Net topology and do not add `kubernetes.azure.com/cluster`. Install only the Flex-scoped driver/provider DaemonSets, their service accounts, and distinct driver RBAC. Reuse the add-on's `CSIDriver` and CRDs. |
| Workload | Grant its service account `use-managed-identity` for the bound identity, grant that identity Key Vault secret read access, and set `useAzureTokenProxy: "true"`. |

## Automated setup

`main.bicep` creates the no-CNI AKS cluster, its subnet and identities, and the lab vault and RBAC. `deploy.sh` creates a fresh lab resource group, deploys the template, enforces binding-before-add-on ordering, and stops at the audience gate before provisioning the Flex VM if that audience is absent. It then sets up the peered Flex VM and Unbounded-Net, installs `flex-node.yaml`, and runs both mount probes. `bootstrap-flex.sh` runs on the VM through Azure Run Command; no inbound SSH rule is created.

Use a signed-in Entra user with the permissions above, a working Azure CLI Bicep installation (`az bicep version`), `kubelogin`, `curl`, `tar`, `sha256sum`, `ssh-keygen`, and GNU `timeout` in addition to the lab tools. Complete the [upstream Flex preview prerequisites](https://github.com/Azure/AKSFlexNode/blob/main/docs/usage/getting-started.md#prerequisites) before running the script; it does not register subscription-wide features. Use a fresh suffix: it is used in the resource group, cluster, VM and globally unique vault name. `LOCATION`, `AKS_VERSION`, and `VM_SIZE` default to `eastus2`, `1.37.1`, and `Standard_D4s_v6`.

```bash
export SUBSCRIPTION_ID="<active-subscription-id>"
export LAB_SUFFIX="<unique-6-to-12-lowercase-alphanumeric-suffix>"
export OPERATOR_OBJECT_ID="<signed-in-user-object-id>"
export OPERATOR_CIDR="<your-public-ipv4>/32"
bash deploy.sh
```

The script prints the generated names and the directory containing a dedicated kubeconfig. On success it reports `mounted=true` and a nonempty-file check on both nodes. It leaves resources running on success or failure so you can inspect them. Do not rerun against the same resource groups; use [Clean up](#clean-up) when finished.

The Bicep deployment and scripted mount checks were verified on a fresh AKS `1.37.1` cluster. The validation run resumed at the foundation step after ARM briefly could not read the newly created control-plane identity; the script now retries that specific deployment failure once.

## Manual setup

### 1. Create the test cluster and Flex topology

Follow the upstream lab's resource group and network setup. Set `AKS_VERSION=1.37.1` after its variable block, if offered in your region. In **Create A Public No-CNI AKS Cluster**, add these arguments to `az aks create`:

```bash
--enable-oidc-issuer --enable-workload-identity
```

Leave the managed Key Vault add-on **off** and do not enable API server VNet integration. Before fetching credentials, set a dedicated kubeconfig in this shell; keep it set throughout the upstream and CSI steps. If using Entra authentication instead of the upstream lab's admin kubeconfig, fetch user credentials and use your authorized Kubernetes admin identity.

```bash
LAB_DIR=$(mktemp -d)
export KUBECONFIG="$LAB_DIR/kubeconfig"
install -m 0600 /dev/null "$KUBECONFIG"
```

Follow the upstream **Install Unbounded-Net** and **Create Sites And Mesh Peering** sections so the system node becomes Ready. Defer the Flex pool, VM, and bootstrap steps until after the audience check in step 2.

The commands below use the upstream variables `SUBSCRIPTION_ID`, `AKS_RG`, `AKS_REGION`, `CLUSTER_NAME`, `VM_RG`, and `FLEX_NODE_NAME`. Verify the subscription and context before proceeding:

```bash
az account show --query '{subscription:id,name:name}' -o table
kubectl config current-context
kubectl get nodes -L kubernetes.azure.com/nodepool-type,kubernetes.azure.com/cluster
```

### 2. Create an identity binding, then enable the managed add-on

```bash
MI_NAME=kv-mount-id
BINDING_NAME=kv-mount-binding
MI_ID=$(az identity create -g "$AKS_RG" -n "$MI_NAME" -l "$AKS_REGION" --query id -o tsv)
az aks identity-binding create -g "$AKS_RG" --cluster-name "$CLUSTER_NAME" \
  -n "$BINDING_NAME" --managed-identity-resource-id "$MI_ID"
az aks identity-binding show -g "$AKS_RG" --cluster-name "$CLUSTER_NAME" \
  -n "$BINDING_NAME" --query provisioningState -o tsv
```

If your Azure CLI build lacks a working `identity-binding` command, use the ARM API instead, as in the live test:

```bash
AKS_ID=$(az aks show -g "$AKS_RG" -n "$CLUSTER_NAME" --query id -o tsv)
BINDING_URL="https://management.azure.com${AKS_ID}/identityBindings/${BINDING_NAME}?api-version=2026-09-01"
az rest --method put --url "$BINDING_URL" \
  --body "$(jq -cn --arg id "$MI_ID" '{properties:{managedIdentity:{resourceId:$id}}}')" \
  --query properties.provisioningState -o tsv
az rest --method get --url "$BINDING_URL" --query properties.provisioningState -o tsv
```

Proceed only when the binding reports `Succeeded`. If it is still `Creating`, rerun the corresponding `show` or `get` check.

```bash
az aks enable-addons -g "$AKS_RG" -n "$CLUSTER_NAME" \
  --addons azure-keyvault-secrets-provider
kubectl -n kube-system get pods -o wide
kubectl -n kube-system rollout status ds/aks-secrets-store-csi-driver --timeout=60s
kubectl -n kube-system rollout status ds/aks-secrets-store-provider-azure --timeout=60s

kubectl get csidriver secrets-store.csi.k8s.io -o json > "$LAB_DIR/csidriver-before.json"
jq -e '.spec | .podInfoOnMount == true and .attachRequired == false
  and (.volumeLifecycleModes | index("Ephemeral") != null)
  and any(.tokenRequests[]?; .audience == "api://AKSIdentityBinding")' \
  "$LAB_DIR/csidriver-before.json"
for crd in secretproviderclasses secretproviderclasspodstatuses; do
  kubectl get crd "$crd.secrets-store.csi.x-k8s.io" -o json | \
    jq -e 'any(.spec.versions[]; .name == "v1" and .served)'
done
```

**Stop if the shared driver does not request `api://AKSIdentityBinding`.** In the passing run, AKS created the object with both `api://AKSIdentityBinding` and `api://AzureADTokenExchange`. In an earlier run with the add-on enabled at cluster creation and no existing binding, it requested only `api://AzureADTokenExchange`. The binding-first, add-on-second sequence passed; we did not isolate which condition caused the difference or test adding a binding to an already-enabled add-on. Do not patch or adopt the shared object.

### 3. Join Flex and install the node plugins

Complete the upstream lab's Flex pool, Ubuntu VM, and bootstrap steps. Set `FLEX_NODE_NAME` to the registered Kubernetes node name and verify that the Linux Flex node is Ready. Do not add `kubernetes.azure.com/cluster` to Flex: it would make other AKS-managed DaemonSets eligible there.

[`flex-node.yaml`](flex-node.yaml) contains two DaemonSets, two service accounts, and distinctly named driver RBAC. These fields explain how the Flex components coexist with the add-on:

| Manifest field | What it does |
| --- | --- |
| Both DaemonSets: `nodeSelector` with `kubernetes.io/os: linux` and `kubernetes.azure.com/nodepool-type: FlexNodes` | Kubernetes places one of each plugin on every matching Flex node, including new joins. Neither selector pins a pool name or hostname; the affinity excludes virtual kubelets. |
| Driver: `--provider-volume`; provider: `provider-vol.hostPath` | Both point to `/var/run/secrets-store-csi-providers` on the same worker so the driver can call `azure.sock`. |
| Driver: privileged container and `mountPropagation: Bidirectional` at `/var/lib/kubelet/pods` | Makes the CSI mount visible to the Flex kubelet. Only the node-plugin namespace needs privileged Pod Security admission. |
| Provider: `hostNetwork: true` and `dnsPolicy: ClusterFirstWithHostNet` | Keeps cluster DNS resolution available to the host-networked provider for the AKS token proxy. |
| Driver: `ClusterRole` and `ClusterRoleBinding` named `flex-keyvault-driver` | Gives the Flex driver its API permissions without taking over the add-on's RBAC. |

```bash
kubectl create namespace flex-keyvault-poc
kubectl label namespace flex-keyvault-poc pod-security.kubernetes.io/enforce=privileged
kubectl create -f flex-node.yaml
kubectl -n flex-keyvault-poc get pods -o wide
kubectl -n flex-keyvault-poc rollout status ds/flex-keyvault-driver --timeout=60s
kubectl -n flex-keyvault-poc rollout status ds/flex-keyvault-provider --timeout=60s
kubectl get csinode "$FLEX_NODE_NAME" -o json | \
  jq -e 'any(.spec.drivers[]?; .name == "secrets-store.csi.k8s.io")'
kubectl -n flex-keyvault-poc get pods -o wide
kubectl -n kube-system get pods -o json | jq -r '.items[] |
  select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet" and
    (.name == "aks-secrets-store-csi-driver" or .name == "aks-secrets-store-provider-azure"))) |
  [.metadata.name, .spec.nodeName, .status.phase] | @tsv'
```

Require both self-managed pods on Flex and both managed pods on the system node. If a rollout stalls, inspect the namespace's pods, events, and responsible container logs (`--previous` if restarted) before retrying. Do not log tokens or secret contents.

Unlike a stock driver Helm installation, this manifest does not render the shared `CSIDriver`, CRDs, or CRD hooks. `helm --skip-crds` alone does not avoid the `CSIDriver` ownership conflict.

### 4. Mount a dummy secret on both nodes

Set `VAULT_NAME` to a globally unique name for this lab and `OPERATOR_OBJECT_ID` to the Entra object ID of your signed-in user. The user gets permission to write the dummy secret; the dedicated bound identity only gets permission to read secrets from this vault.

```bash
export VAULT_NAME="<unique-lab-vault-name>"
OPERATOR_OBJECT_ID="<signed-in-user-object-id>"
VAULT_ID=$(az keyvault create -g "$AKS_RG" -n "$VAULT_NAME" -l "$AKS_REGION" \
  --enable-rbac-authorization true --retention-days 7 --query id -o tsv)
MI_PRINCIPAL_ID=$(az identity show --ids "$MI_ID" --query principalId -o tsv)
az role assignment create --scope "$VAULT_ID" --assignee-object-id "$OPERATOR_OBJECT_ID" \
  --assignee-principal-type User --role 'Key Vault Secrets Officer' -o none
az role assignment create --scope "$VAULT_ID" --assignee-object-id "$MI_PRINCIPAL_ID" \
  --assignee-principal-type ServicePrincipal --role 'Key Vault Secrets User' -o none
az keyvault secret set --vault-name "$VAULT_NAME" --name csi-probe \
  --value "$(openssl rand -hex 32)" -o none
```

If the write is forbidden immediately after the grants, check the role scope and allow Azure RBAC to propagate. Do not run the secret command with shell tracing.

```bash
export MI_CLIENT_ID=$(az identity show --ids "$MI_ID" --query clientId -o tsv)
export TENANT_ID=$(az identity show --ids "$MI_ID" --query tenantId -o tsv)
SYSTEM_HOSTNAME=$(kubectl get nodes -l kubernetes.azure.com/nodepool-type=VirtualMachineScaleSets \
  -o json | jq -er '.items | if length == 1 then .[0].metadata.labels["kubernetes.io/hostname"]
    else error("Expected exactly one system node") end')
FLEX_HOSTNAME=$(kubectl get node "$FLEX_NODE_NAME" \
  -o jsonpath='{.metadata.labels.kubernetes\.io/hostname}')
export SYSTEM_HOSTNAME FLEX_HOSTNAME

envsubst '${VAULT_NAME} ${MI_CLIENT_ID} ${TENANT_ID} ${SYSTEM_HOSTNAME} ${FLEX_HOSTNAME}' \
  < mount-probes.yaml.in > "$LAB_DIR/mount-probes.yaml"
kubectl create -f "$LAB_DIR/mount-probes.yaml"
kubectl -n ib-probe wait --for=condition=Ready pod/mount-probe-system pod/mount-probe --timeout=60s
kubectl -n ib-probe get pods -o wide
for pod in mount-probe-system mount-probe; do
  kubectl -n ib-probe get secretproviderclasspodstatus "$pod-ib-probe-mount-probe" \
    -o json | jq -e '.status.mounted == true'
  kubectl -n ib-probe exec "$pod" -- test -s /mnt/kv/probe
done
kubectl get csidriver secrets-store.csi.k8s.io -o json | jq -S '{uid:.metadata.uid,spec}' \
  > "$LAB_DIR/csidriver-after.json"
jq -S '{uid:.metadata.uid,spec}' "$LAB_DIR/csidriver-before.json" | \
  diff -u - "$LAB_DIR/csidriver-after.json"
```

Expect `mounted=true` and a successful nonempty-file check on both nodes, with the shared driver UID and spec unchanged. In [`mount-probes.yaml.in`](mount-probes.yaml.in), `use-managed-identity` in `cid.wi.aks.azure.com` authorizes the workload service account for the UAMI client ID. `useAzureTokenProxy: "true"` makes the provider use the binding token from kubelet; that token's audience comes from the shared `CSIDriver` checked in step 2. Neither pod uses a workload identity label or projected token. The probe hostnames select nodes for this test only; the DaemonSets are not pinned to them. Do not read the mounted file into your terminal.

## Inspect the deployed cluster

Run these checks after setup and before cleanup. For the scripted setup, set `LAB_DIR` to the directory printed by `deploy.sh`; the script's kubeconfig setting does not carry over to your shell. Confirm the context is the lab cluster before continuing.

```bash
export KUBECONFIG="${LAB_DIR:?Set LAB_DIR to the lab directory}/kubeconfig"
kubectl config current-context
kubectl get nodes -L kubernetes.azure.com/nodepool-type,kubernetes.azure.com/cluster

kubectl -n kube-system get pods -o json | jq -r '.items[] |
  select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet" and
    (.name == "aks-secrets-store-csi-driver" or .name == "aks-secrets-store-provider-azure"))) |
  [.metadata.name, .spec.nodeName, .status.phase] | @tsv'
kubectl -n flex-keyvault-poc get pods -o wide
```

Both nodes should be `Ready`. The managed driver and provider run on the system node; the self-managed pair runs on the `FlexNodes` node, which has no `kubernetes.azure.com/cluster` label.

```bash
kubectl get csidriver secrets-store.csi.k8s.io -o json | jq '{
  managedBy: .metadata.labels["kubernetes.azure.com/managedby"],
  audiences: [.spec.tokenRequests[]?.audience]}'
kubectl get csinodes -o json | jq -r '.items[] |
  [.metadata.name, any(.spec.drivers[]?; .name == "secrets-store.csi.k8s.io")] | @tsv'

kubectl -n ib-probe get secretproviderclass mount-probe -o json | jq '{
  provider: .spec.provider, useAzureTokenProxy: .spec.parameters.useAzureTokenProxy}'
kubectl -n ib-probe get pods -o wide
kubectl -n ib-probe get secretproviderclasspodstatuses -o json | jq -r '.items[] |
  [.status.podName, .status.secretProviderClassName, .status.mounted] | @tsv'
```

| Check | Expected |
| --- | --- |
| Shared `CSIDriver` | `managedBy: aks`; audiences include `api://AKSIdentityBinding` and `api://AzureADTokenExchange`. |
| CSI registration | `true` for both nodes. |
| `SecretProviderClass` | `provider: azure`, `useAzureTokenProxy: "true"`. |
| Probe placement and mount status | `mount-probe-system` on the system node and `mount-probe` on Flex; both report `mounted=true`. |

The probes exit after 20 minutes. While they're running, check that each mount is still nonempty without displaying the secret:

```bash
for pod in mount-probe-system mount-probe; do
  kubectl -n ib-probe exec "$pod" -- test -s /mnt/kv/probe && printf '%s: nonempty\n' "$pod"
done
```

### Output from the live AKS 1.37.1 run

The four CSI pods were `Running` on their intended nodes. These are the captured `kubectl get pods -o wide` rows with only the relevant columns shown:

```text
NAME                                     READY   STATUS    NODE
aks-secrets-store-csi-driver-78psj        3/3     Running   aks-system-38590810-vmss000000
aks-secrets-store-provider-azure-gwk2f    1/1     Running   aks-system-38590810-vmss000000
flex-keyvault-driver-gqcxs                3/3     Running   flex-a7c94e
flex-keyvault-provider-srzmw              1/1     Running   flex-a7c94e
```

The shared `CSIDriver` was still AKS-managed and requested both audiences:

```json
{
  "managedBy": "aks",
  "audiences": [
    "api://AKSIdentityBinding",
    "api://AzureADTokenExchange"
  ]
}
```

The deploy script reported both mounts without printing secret contents:

```text
mount-probe-system on aks-system-38590810-vmss000000: mounted=true; nonempty check passed
mount-probe on flex-a7c94e: mounted=true; nonempty check passed
```

## Troubleshooting

If the script stops at the shared audience gate, inspect `csidriver-before.json` in its printed local lab directory. If a mount stalls, check pod state and warning events in `ib-probe`, then check the driver and provider pods for that node. The automated checks report only the mount status and error categories; do not print mounted file contents or enable verbose token logging.

## Clean up

### Scripted setup

If the script rejected an existing resource group, it created no Azure resources. **Do not delete that group.** For a run that created resources, use the same `SUBSCRIPTION_ID` and `LAB_SUFFIX`, and set `LAB_DIR` to the printed local directory. The group tags below must match the run before deletion. If the script never fetched credentials, the kubeconfig is empty and the pod deletion is skipped.

```bash
(
  set -euo pipefail
  : "${SUBSCRIPTION_ID:?Set the lab subscription}"
  : "${LAB_SUFFIX:?Set the suffix from this run}"
  : "${LAB_DIR:?Set the printed lab directory}"
  AKS_RG="rg-aksflex-kv-$LAB_SUFFIX"
  CLUSTER_NAME="aksflex-kv-$LAB_SUFFIX"
  az group show --subscription "$SUBSCRIPTION_ID" -n "$AKS_RG" -o json | \
    jq -e --arg run "$LAB_SUFFIX" '.tags.lab == "aksflex-keyvault" and .tags.run == $run' >/dev/null || {
      echo 'Lab ownership check failed; nothing deleted.' >&2
      exit 1
    }
  if [[ -s "$LAB_DIR/kubeconfig" ]]; then
    kubectl --kubeconfig "$LAB_DIR/kubeconfig" --context "$CLUSTER_NAME" \
      -n ib-probe delete pod mount-probe-system mount-probe --ignore-not-found --timeout=60s
  fi
  az group delete --subscription "$SUBSCRIPTION_ID" -n "$AKS_RG" --yes --no-wait
)
az group exists --subscription "$SUBSCRIPTION_ID" -n "rg-aksflex-kv-$LAB_SUFFIX"
az group exists --subscription "$SUBSCRIPTION_ID" -n "rg-aksflex-kv-$LAB_SUFFIX-nodes"
```

Use the printed vault name and `AKS_REGION=${LOCATION:-eastus2}` for the vault cleanup below.

### Manual setup

Keep the values from the upstream lab. Verify the active subscription and that the groups belong to your run. Delete the probe pods while the node plugins still run, then delete the test resource groups. Capture the AKS node resource group name before deleting the cluster:

```bash
NODE_RG=$(az aks show -g "$AKS_RG" -n "$CLUSTER_NAME" --query nodeResourceGroup -o tsv)
kubectl -n ib-probe delete pod mount-probe-system mount-probe --ignore-not-found --timeout=60s
az group delete -n "$AKS_RG" --yes --no-wait
if [[ "$VM_RG" != "$AKS_RG" ]]; then
  az group delete -n "$VM_RG" --yes --no-wait
fi
az group exists -n "$AKS_RG"
az group exists -n "$VM_RG"
az group exists -n "$NODE_RG"
```

Wait for all group checks to return `false`. The lab vault is soft-deleted; after verifying the name and original resource ID in `az keyvault list-deleted`, purge **only the lab vault** with `az keyvault purge -n "$VAULT_NAME" -l "$AKS_REGION"` if permitted and purge protection is off. Remove the local `LAB_DIR` when done.
