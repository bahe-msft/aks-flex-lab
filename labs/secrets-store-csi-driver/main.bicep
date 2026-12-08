targetScope = 'resourceGroup'

param clusterName string
param nodeResourceGroup string
param kubernetesVersion string = '1.37.1'
param vmSize string = 'Standard_D4s_v6'
param authorizedIpRange string
param sshPublicKey string
param adminUsername string = 'aksadmin'
param operatorObjectId string
param vaultName string

var location = resourceGroup().location
var networkContributor = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4d97b98b-1d4f-4787-a291-c67834d212e7')
var clusterAdmin = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b')
var secretsOfficer = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7')
var secretsUser = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')

resource aksVnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'aks-vnet'
  location: location
  properties: {
    addressSpace: { addressPrefixes: ['10.91.0.0/16'] }
  }

  resource subnet 'subnets' = {
    name: 'aks-subnet'
    properties: { addressPrefix: '10.91.0.0/24' }
  }
}

resource controlPlane 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'aks-controlplane-id'
  location: location
}

resource subnetGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(aksVnet::subnet.id, controlPlane.id, networkContributor)
  scope: aksVnet::subnet
  properties: {
    principalId: controlPlane.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: networkContributor
  }
}

// Install the add-on later, after the workload identity binding succeeds.
resource aks 'Microsoft.ContainerService/managedClusters@2026-02-01' = {
  name: clusterName
  location: location
  sku: { name: 'Base', tier: 'Free' }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${controlPlane.id}': {} }
  }
  properties: {
    kubernetesVersion: kubernetesVersion
    dnsPrefix: clusterName
    nodeResourceGroup: nodeResourceGroup
    enableRBAC: true
    aadProfile: { managed: true, enableAzureRBAC: true }
    disableLocalAccounts: true
    apiServerAccessProfile: { authorizedIPRanges: [authorizedIpRange] }
    oidcIssuerProfile: { enabled: true }
    securityProfile: { workloadIdentity: { enabled: true } }
    agentPoolProfiles: [
      {
        name: 'system'
        count: 1
        vmSize: vmSize
        vnetSubnetID: aksVnet::subnet.id
        osDiskSizeGB: 32
        osDiskType: 'Managed'
        osType: 'Linux'
        osSKU: 'Ubuntu'
        mode: 'System'
        type: 'VirtualMachineScaleSets'
        orchestratorVersion: kubernetesVersion
      }
    ]
    linuxProfile: {
      adminUsername: adminUsername
      ssh: { publicKeys: [{ keyData: sshPublicKey }] }
    }
    networkProfile: {
      networkPlugin: 'none'
      podCidr: '10.93.0.0/16'
      serviceCidr: '10.94.0.0/16'
      dnsServiceIP: '10.94.0.10'
      outboundType: 'loadBalancer'
      loadBalancerSku: 'standard'
    }
  }
  dependsOn: [subnetGrant]
}

resource operatorGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(aks.id, operatorObjectId, clusterAdmin)
  scope: aks
  properties: {
    principalId: operatorObjectId
    principalType: 'User'
    roleDefinitionId: clusterAdmin
  }
}

resource workload 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'kv-mount-id'
  location: location
}

resource vault 'Microsoft.KeyVault/vaults@2024-11-01' = {
  name: vaultName
  location: location
  properties: {
    tenantId: tenant().tenantId
    sku: { family: 'A', name: 'standard' }
    enableRbacAuthorization: true
    accessPolicies: []
    softDeleteRetentionInDays: 7
  }
}

resource operatorVaultGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vault.id, operatorObjectId, secretsOfficer)
  scope: vault
  properties: {
    principalId: operatorObjectId
    principalType: 'User'
    roleDefinitionId: secretsOfficer
  }
}

resource workloadVaultGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vault.id, workload.id, secretsUser)
  scope: vault
  properties: {
    principalId: workload.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: secretsUser
  }
}

output clusterId string = aks.id
output managedIdentityId string = workload.id
output managedIdentityClientId string = workload.properties.clientId
output tenantId string = tenant().tenantId
output vaultId string = vault.id
output aksVnetId string = aksVnet.id
