#!/usr/bin/env bash
set -euo pipefail
umask 077
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

: "${SUBSCRIPTION_ID:?Set the target subscription ID}"
: "${LAB_SUFFIX:?Set a unique 6-12 character lowercase alphanumeric suffix}"
: "${OPERATOR_OBJECT_ID:?Set the Entra object ID of your signed-in user}"
: "${OPERATOR_CIDR:?Set your public IPv4 address followed by /32}"
[[ $LAB_SUFFIX =~ ^[a-z0-9]{6,12}$ && $OPERATOR_CIDR =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/32$ ]]
LOCATION=${LOCATION:-eastus2}
AKS_VERSION=${AKS_VERSION:-1.37.1}
VM_SIZE=${VM_SIZE:-Standard_D4s_v6}
RG=rg-aksflex-kv-$LAB_SUFFIX
NODE_RG=$RG-nodes
CLUSTER_NAME=aksflex-kv-$LAB_SUFFIX
FLEX_NODE_NAME=flex-$LAB_SUFFIX
POOL_NAME=flexpool
VAULT_NAME=kv-aksflex-$LAB_SUFFIX
LAB_DIR=$(mktemp -d)
export KUBECONFIG="$LAB_DIR/kubeconfig" AZURE_EXTENSION_USE_DYNAMIC_INSTALL=no
install -m 0600 /dev/null "$KUBECONFIG"

azs() { timeout 60s az "$@" --subscription "$SUBSCRIPTION_ID" --only-show-errors </dev/null; }
k() { timeout 75s kubectl --kubeconfig "$KUBECONFIG" --context "$CLUSTER_NAME" --request-timeout=65s "$@"; }
arm() { timeout 45s az rest --only-show-errors "$@" </dev/null; }
fail() { printf '%s\n' "$*" >&2; exit 1; }

wait_state() {
  local label=$1 deadline=$((SECONDS + $2)) state=Unknown
  shift 2
  while (( SECONDS < deadline )); do
    if ! state=$("$@" 2>&1); then
      if [[ $state != *'(ResourceNotFound)'* ]]; then
        fail "$state"
      fi
      state=NotVisible
    fi
    case "$state" in
      Succeeded) return 0 ;;
      Failed|Canceled|Cancelled) fail "$label: $state" ;;
    esac
    sleep 10
  done
  fail "$label did not reach Succeeded (last state: $state)"
}

aks_state() { azs aks show -g "$RG" -n "$CLUSTER_NAME" --query provisioningState -o tsv; }

# AKS can start a managed extension update between a state check and our write.
aks_write() {
  local result attempt
  for attempt in {1..4}; do
    wait_state 'AKS cluster' 600 aks_state
    if result=$("$@" 2>&1); then
      return 0
    fi
    if [[ $result != *OperationNotAllowed* || $result != *'in-progress'* ]]; then
      fail "$result"
    fi
    printf 'AKS rejected the write while another operation was in progress; waiting.\n'
    sleep 10
  done
  fail "$result"
}

rollout() {
  local ns=$1 object=$2 container=$3 pod
  k -n "$ns" get pods -o wide
  if ! k -n "$ns" wait --for=create "$object" --timeout=60s ||
    ! k -n "$ns" rollout status "$object" --timeout=60s; then
    k -n "$ns" get pods -o wide
    k -n "$ns" get events --field-selector type=Warning
    pod=$(k -n "$ns" get pods -o json | jq -r --arg ds "${object#*/}" '
      [.items[] | select(any(.metadata.ownerReferences[]?; .name == $ds))] | .[0].metadata.name // empty')
    if [[ -n $pod ]]; then
      log_categories "$ns" "$pod" "$container"
    fi
    fail "$object rollout stalled"
  fi
}

log_categories() {
  local ns=$1 pod=$2 container=$3 previous=()
  if k -n "$ns" get pod "$pod" -o json | jq -e --arg c "$container" \
    'any(.status.containerStatuses[]?; .name == $c and .restartCount > 0)' >/dev/null; then
    previous=(--previous)
  fi
  k -n "$ns" logs "$pod" -c "$container" "${previous[@]}" --tail=50 2>/dev/null | \
    awk 'match(tolower($0),/forbidden|unauthorized|not found|timeout|certificate|error|failed/) {print substr(tolower($0),RSTART,RLENGTH)}' | sort | uniq -c || true
}

[[ $(timeout 20s az account show --query id -o tsv </dev/null) == "$SUBSCRIPTION_ID" ]] \
  || fail 'The active Azure subscription does not match SUBSCRIPTION_ID.'
for group in "$RG" "$NODE_RG"; do
  exists=$(azs group exists -n "$group")
  [[ $exists == false ]] || fail "Resource group already exists: $group. This run created no Azure resources."
done
azs bicep build --file main.bicep --stdout > "$LAB_DIR/main.json"
ssh-keygen -q -t ed25519 -N '' -f "$LAB_DIR/lab-ssh"
azs group create -n "$RG" -l "$LOCATION" --tags lab=aksflex-keyvault run="$LAB_SUFFIX" -o none
printf 'Lab groups: %s %s\nCluster: %s\nVault: %s\nLocal lab files: %s\n' \
  "$RG" "$NODE_RG" "$CLUSTER_NAME" "$VAULT_NAME" "$LAB_DIR"
deploy_foundation() {
  azs deployment group create -g "$RG" -n foundation --template-file "$LAB_DIR/main.json" \
    --parameters clusterName="$CLUSTER_NAME" nodeResourceGroup="$NODE_RG" \
    kubernetesVersion="$AKS_VERSION" vmSize="$VM_SIZE" authorizedIpRange="$OPERATOR_CIDR" \
    sshPublicKey="$(<"$LAB_DIR/lab-ssh.pub")" operatorObjectId="$OPERATOR_OBJECT_ID" \
    vaultName="$VAULT_NAME" --no-wait -o none
}
foundation_state() { azs deployment group show -g "$RG" -n foundation --query properties.provisioningState -o tsv; }
deploy_foundation
if ! (wait_state 'Azure foundation' 1200 foundation_state); then
  # The identity can be created before ARM can read its principal for the grant.
  [[ $(foundation_state) == Failed ]] || fail 'Check the deployment state before retrying.'
  azs deployment operation group list -g "$RG" -n foundation -o json | jq -e '
    [.[] | .properties | select(.provisioningState == "Failed")] | length > 0 and all(.[];
      .provisioningOperation == "Read" and .targetResource.resourceType == "Microsoft.ManagedIdentity/userAssignedIdentities"
      and .statusMessage.error.code == "NotFound")' >/dev/null \
    || fail 'Foundation failed; inspect its deployment operations before retrying.'
  azs identity show -g "$RG" -n aks-controlplane-id --query principalId -o tsv >/dev/null
  azs identity show -g "$RG" -n kv-mount-id --query principalId -o tsv >/dev/null
  printf 'Managed identities are now visible; retrying the failed foundation deployment once.\n'
  deploy_foundation
  wait_state 'Azure foundation' 1200 foundation_state
fi
azs deployment group show -g "$RG" -n foundation --query properties.outputs -o json > "$LAB_DIR/outputs.json"
output() { jq -er --arg key "$1" '.[$key].value' "$LAB_DIR/outputs.json"; }
AKS_ID=$(output clusterId)
MI_ID=$(output managedIdentityId)
AKS_VNET_ID=$(output aksVnetId)
VAULT_ID=$(output vaultId)
printf 'Vault resource ID: %s\n' "$VAULT_ID"
azs aks get-credentials -g "$RG" -n "$CLUSTER_NAME" --file "$KUBECONFIG" \
  --context "$CLUSTER_NAME" --format exec --overwrite-existing

timeout 20s kubelogin convert-kubeconfig --kubeconfig "$KUBECONFIG" -l azurecli </dev/null
chmod 0600 "$KUBECONFIG"
azs aks show -g "$RG" -n "$CLUSTER_NAME" -o json | jq -e '
  .oidcIssuerProfile.enabled and .securityProfile.workloadIdentity.enabled
  and (.apiServerAccessProfile.enableVnetIntegration != true)
  and (.addonProfiles.azureKeyvaultSecretsProvider.enabled != true)' >/dev/null
existing_driver=$(k get csidriver secrets-store.csi.k8s.io --ignore-not-found -o name)
[[ -z $existing_driver ]] || fail 'The shared CSIDriver already exists; expected the add-on to be off.'

BINDING_URL="https://management.azure.com${AKS_ID}/identityBindings/kv-mount-binding?api-version=2026-09-01"
arm -m put -u "$BINDING_URL" --body "$(jq -cn --arg id "$MI_ID" '{properties:{managedIdentity:{resourceId:$id}}}')" -o none
wait_state 'AKS identity binding' 300 arm -m get -u "$BINDING_URL" --query properties.provisioningState -o tsv
printf 'Identity binding succeeded; enabling the managed Key Vault add-on.\n'
aks_write azs aks enable-addons -g "$RG" -n "$CLUSTER_NAME" --addons azure-keyvault-secrets-provider --no-wait -o none
wait_state 'Managed add-on enablement' 600 aks_state
k wait --for=create csidriver/secrets-store.csi.k8s.io --timeout=60s
k get csidriver secrets-store.csi.k8s.io -o json | jq -S '{uid:.metadata.uid,labels:.metadata.labels,spec}' > "$LAB_DIR/csidriver-before.json"
jq -e '.labels["kubernetes.azure.com/managedby"] == "aks" and (.spec |
  .podInfoOnMount == true and .attachRequired == false and (.volumeLifecycleModes | index("Ephemeral") != null)
  and any(.tokenRequests[]?; .audience == "api://AKSIdentityBinding"))' "$LAB_DIR/csidriver-before.json" >/dev/null \
  || fail 'Managed CSIDriver is missing identity binding or another required CSI field. Do not patch it.'
for crd in secretproviderclasses secretproviderclasspodstatuses; do
  k wait --for=create "crd/$crd.secrets-store.csi.x-k8s.io" --timeout=60s
  k get crd "$crd.secrets-store.csi.x-k8s.io" -o json | jq -e 'any(.spec.versions[]; .name == "v1" and .served)' >/dev/null
done

UNBOUNDED_RELEASE=https://github.com/Azure/unbounded/releases/download/v0.21.0
case $(uname -m) in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) fail 'The Unbounded CLI requires an amd64 or arm64 administration host.' ;;
esac
archive=kubectl-unbounded-linux-$arch.tar.gz
curl -fsSL --max-time 60 "$UNBOUNDED_RELEASE/$archive" -o "$LAB_DIR/$archive"
curl -fsSL --max-time 20 "$UNBOUNDED_RELEASE/checksums.txt" -o "$LAB_DIR/unbounded-checksums.txt"
(cd "$LAB_DIR" && awk -v archive="$archive" '$2 == archive {print}' unbounded-checksums.txt | sha256sum -c)
tar -xzf "$LAB_DIR/$archive" -C "$LAB_DIR" kubectl-unbounded
timeout 100s "$LAB_DIR/kubectl-unbounded" install --kubeconfig "$KUBECONFIG" --wait=false
rollout unbounded-system deploy/unbounded-operator controller
k wait --for=condition=Established crd/sites.unbounded-cloud.io crd/sitepeerings.net.unbounded-cloud.io --timeout=60s
k apply -f unbounded-sites.yaml
SYSTEM_NODE=$(k get nodes -l kubernetes.azure.com/nodepool-type=VirtualMachineScaleSets -o json | jq -er '.items | select(length == 1) | .[0].metadata.name')
k wait --for=condition=Ready "node/$SYSTEM_NODE" --timeout=60s
rollout kube-system ds/aks-secrets-store-csi-driver secrets-store
rollout kube-system ds/aks-secrets-store-provider-azure provider-azure-installer

ARM_POOL="https://management.azure.com${AKS_ID}/agentPools/${POOL_NAME}"
POOL_API=2026-05-02-preview
aks_write arm -m put -u "$ARM_POOL?api-version=$POOL_API" --body "$(jq -cn --arg version "$AKS_VERSION" \
  '{properties:{type:"FlexNodes",mode:"User",orchestratorVersion:$version,maxPods:250,upgradeSettings:{maxUnavailable:"1"}}}')" -o none
wait_state 'Flex pool' 600 arm -m get -u "$ARM_POOL?api-version=$POOL_API" --query properties.provisioningState -o tsv

azs network vnet create -g "$RG" -n flex-vnet --address-prefixes 10.92.0.0/16 \
  --subnet-name flex-subnet --subnet-prefixes 10.92.0.0/24 -o none
FLEX_VNET_ID=$(azs network vnet show -g "$RG" -n flex-vnet --query id -o tsv)
azs network vnet peering create -g "$RG" --vnet-name aks-vnet -n to-flex --remote-vnet "$FLEX_VNET_ID" \
  --allow-vnet-access --allow-forwarded-traffic -o none
azs network vnet peering create -g "$RG" --vnet-name flex-vnet -n to-aks --remote-vnet "$AKS_VNET_ID" \
  --allow-vnet-access --allow-forwarded-traffic -o none
azs network public-ip create -g "$RG" -n flex-pip --sku Standard --allocation-method Static -o none
FLEX_IP=$(azs network public-ip show -g "$RG" -n flex-pip --query ipAddress -o tsv)
azs vm create -g "$RG" -n "$FLEX_NODE_NAME" --image Canonical:ubuntu-24_04-lts:server:latest --size "$VM_SIZE" \
  --vnet-name flex-vnet --subnet flex-subnet --public-ip-address flex-pip --nsg-rule NONE --assign-identity \
  --admin-username flexadmin --ssh-key-values "$LAB_DIR/lab-ssh.pub" --os-disk-size-gb 64 \
  --storage-sku StandardSSD_LRS --no-wait -o none
wait_state 'Flex VM' 600 azs vm show -g "$RG" -n "$FLEX_NODE_NAME" --query provisioningState -o tsv
FLEX_PRINCIPAL=$(azs vm show -g "$RG" -n "$FLEX_NODE_NAME" --query identity.principalId -o tsv)
azs role assignment create --scope "${AKS_ID}/agentPools/${POOL_NAME}" --assignee-object-id "$FLEX_PRINCIPAL" \
  --assignee-principal-type ServicePrincipal --role 8f139b0f-7eaf-460b-a9da-5b1246d9ed0d -o none
aks_write azs aks update -g "$RG" -n "$CLUSTER_NAME" --api-server-authorized-ip-ranges "$OPERATOR_CIDR,$FLEX_IP/32" --no-wait -o none
wait_state 'AKS API IP allowlist' 600 aks_state
azs aks show -g "$RG" -n "$CLUSTER_NAME" --query apiServerAccessProfile.authorizedIpRanges -o json | \
  jq -e --arg ip "$FLEX_IP/32" 'index($ip) != null' >/dev/null

{ printf 'export AKS_ID=%q POOL_NAME=%q\n' "$AKS_ID" "$POOL_NAME"; printf '%s\n' "$(<bootstrap-flex.sh)"; } > "$LAB_DIR/bootstrap.sh"
azs vm run-command create -g "$RG" --vm-name "$FLEX_NODE_NAME" -l "$LOCATION" \
  --run-command-name bootstrap-flex --script @"$LAB_DIR/bootstrap.sh" \
  --async-execution true --timeout-in-seconds 480 --no-wait -o none
vm_run_status() {
  azs vm run-command show -g "$RG" --vm-name "$FLEX_NODE_NAME" --run-command-name bootstrap-flex --expand instanceView "$@"
}
(wait_state 'Flex bootstrap' 540 vm_run_status --query instanceView.executionState -o tsv) || {
  vm_run_status --query 'instanceView.{state:executionState,exit:exitCode,output:output}' -o json
  fail 'Flex bootstrap did not complete.'
}
k wait --for=create "node/$FLEX_NODE_NAME" --timeout=60s
k wait --for=condition=Ready "node/$FLEX_NODE_NAME" --timeout=60s
k get node "$FLEX_NODE_NAME" -o json | jq -e '.metadata.labels |
  .["kubernetes.azure.com/nodepool-type"] == "FlexNodes" and .["kubernetes.io/os"] == "linux"
  and (has("kubernetes.azure.com/cluster") | not)' >/dev/null

k create namespace flex-keyvault-poc
k label namespace flex-keyvault-poc pod-security.kubernetes.io/enforce=privileged
k create -f flex-node.yaml
rollout flex-keyvault-poc ds/flex-keyvault-driver secrets-store
rollout flex-keyvault-poc ds/flex-keyvault-provider provider-azure-installer
k get csinode "$FLEX_NODE_NAME" -o json | jq -e 'any(.spec.drivers[]?; .name == "secrets-store.csi.k8s.io")' >/dev/null
k -n flex-keyvault-poc get pods -o json | jq -e --arg node "$FLEX_NODE_NAME" '
  .items | length == 2 and all(.[]; .spec.nodeName == $node)' >/dev/null
k -n kube-system get pods -o json | jq -e --arg node "$SYSTEM_NODE" '[.items[] |
  select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet" and
    (.name == "aks-secrets-store-csi-driver" or .name == "aks-secrets-store-provider-azure")))] |
  length == 2 and all(.[]; .spec.nodeName == $node and any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null

azs keyvault secret set --vault-name "$VAULT_NAME" --name csi-probe --value "$(openssl rand -hex 32)" -o none
MI_CLIENT_ID=$(output managedIdentityClientId)
TENANT_ID=$(output tenantId)
SYSTEM_HOSTNAME=$(k get node "$SYSTEM_NODE" -o json | jq -er '.metadata.labels["kubernetes.io/hostname"]')
FLEX_HOSTNAME=$(k get node "$FLEX_NODE_NAME" -o json | jq -er '.metadata.labels["kubernetes.io/hostname"]')
export MI_CLIENT_ID TENANT_ID VAULT_NAME SYSTEM_HOSTNAME FLEX_HOSTNAME
envsubst '${VAULT_NAME} ${MI_CLIENT_ID} ${TENANT_ID} ${SYSTEM_HOSTNAME} ${FLEX_HOSTNAME}' \
  < mount-probes.yaml.in > "$LAB_DIR/mount-probes.yaml"
k create -f "$LAB_DIR/mount-probes.yaml"
if ! k -n ib-probe wait --for=condition=Ready pod/mount-probe-system pod/mount-probe --timeout=60s; then
  k -n ib-probe get pods -o wide
  k -n ib-probe get events -o json | jq -r '.items[] | select(.type == "Warning") | [.involvedObject.name,.reason] | @tsv'
  for ns in flex-keyvault-poc kube-system; do
    while IFS= read -r pod; do
      log_categories "$ns" "$pod" provider-azure-installer
    done < <(k -n "$ns" get pods -o json | jq -r '.items[] |
      select(any(.metadata.ownerReferences[]?; .name == "flex-keyvault-provider" or .name == "aks-secrets-store-provider-azure")) | .metadata.name')
  done
  fail 'Mount probe did not become Ready; see Troubleshooting in README.md.'
fi
for pod in mount-probe-system mount-probe; do
  node=$SYSTEM_NODE
  [[ $pod == mount-probe-system ]] || node=$FLEX_NODE_NAME
  k -n ib-probe get pod "$pod" -o json | jq -e --arg node "$node" '.spec.nodeName == $node' >/dev/null
  k -n ib-probe get secretproviderclasspodstatus "$pod-ib-probe-mount-probe" -o json | jq -e '.status.mounted == true' >/dev/null
  k -n ib-probe exec "$pod" -- test -s /mnt/kv/probe
  printf '%s on %s: mounted=true; nonempty check passed\n' "$pod" "$node"
done
k get csidriver secrets-store.csi.k8s.io -o json | jq -S '{uid:.metadata.uid,labels:.metadata.labels,spec}' | diff -u "$LAB_DIR/csidriver-before.json" -
printf 'Coexistence verified. Follow the README cleanup instructions; resources are still live.\n'
