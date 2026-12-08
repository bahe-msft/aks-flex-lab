#!/usr/bin/env bash
set -euo pipefail
: "${AKS_ID:?}"
: "${POOL_NAME:?}"

if ! command -v systemd-nspawn >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq -o Acquire::Retries=0 -o Acquire::http::Timeout=15 update
  apt-get -qq -o DPkg::Lock::Timeout=30 install -y systemd-container
fi

version=v0.3.0
dir=/run/aks-flex-node-bootstrap
install -d -m 0700 "$dir"
curl -fsSL --max-time 25 "https://raw.githubusercontent.com/Azure/AKSFlexNode/$version/scripts/bootstrap.sh" -o "$dir/bootstrap.sh"
curl -fsSL --max-time 25 "https://github.com/Azure/AKSFlexNode/releases/download/$version/checksums.txt" -o "$dir/checksums.txt"
sha=$(awk '$2 == "aks-flex-node-linux-amd64.tar.gz" {print $1}' "$dir/checksums.txt")
[[ $sha =~ ^[0-9a-f]{64}$ ]]

# Run Command retains output; report stages and error categories only.
report="$dir/stages.txt"
for attempt in 1 2; do
  set +e
  bash "$dir/bootstrap.sh" --auth msi --fetch-bootstrap-data --cluster-resource-id "$AKS_ID" \
  --agent-pool-name "$POOL_NAME" --agent-version "$version" --agent-sha256 "$sha" \
  --bootstrap-oci-image ghcr.io/azure/agent-ubuntu2404:v20261031 2>&1 | awk '
    /downloading AKS Flex Node agent/ {print "Downloading agent"; fflush()}
    /fetching fresh bootstrap data from AKS RP/ {print "Fetching bootstrap data"; fflush()}
    /running preflight/ {print "Running preflight"; fflush()}
    /starting AKS Flex Node/ {print "Starting Flex node"; fflush()}
    /403|Forbidden|AuthorizationFailed|permission denied/ {seen["permission denied"]++}
    /401|Unauthorized/ {seen["unauthorized"]++}
    /404|ResourceNotFound/ {seen["not found"]++}
    /[Tt]imeout|deadline exceeded/ {seen["timeout"]++}
    END {for (x in seen) print x ":", seen[x]}' > "$report"
  rc=${PIPESTATUS[0]}
  set -e
  while IFS= read -r line; do printf '%s\n' "$line"; done < "$report"
  printf 'Flex bootstrap exit: %s\n' "$rc"
  # Retry only a timed-out preflight, never a failed node start.
  if (( rc == 1 && attempt == 1 )) && grep -qx 'Running preflight' "$report" &&
    grep -q '^timeout:' "$report" && ! grep -qx 'Starting Flex node' "$report"; then
    printf 'Flex preflight timed out before start; retrying once.\n'
    sleep 20
  else
    exit "$rc"
  fi
done
