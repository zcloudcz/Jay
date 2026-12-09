// Push gateway (private push, docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md section 5).
//
// NOT deployed by any worker. The owner's ops agent deploys it into its OWN resource group, separate
// from the API server: own App Service plan, own secrets, no access to PostgreSQL or Blob Storage,
// no VNet integration with the API. That separation is the whole point of the gateway (it opens
// device tokens and must never be able to look up an identity).
//
// Unlike beta-appservice.bicep this template DOES own the app settings: the gateway is a new app
// whose settings exist only here, so a redeploy replaces them with the values passed in. Pass the
// secrets from a key store at deploy time; never commit them in a parameters file.
//
// Logging: keep App Service "Failed request tracing" and request body logging OFF. HTTP access logs
// only show the path /v1/push; the gateway itself logs kind, platform, result and latency only.
//
// Key generation (X25519, base64url without padding):
//   openssl genpkey -algorithm X25519 -out gw.pem
//   openssl pkey -in gw.pem -outform DER | tail -c 32 | base64 -w0 | tr '/+' '_-' | tr -d '='         # gatewayPrivateKey
//   openssl pkey -in gw.pem -pubout -outform DER | tail -c 32 | base64 -w0 | tr '/+' '_-' | tr -d '='  # API Push:Gateway:PublicKey
//   rm gw.pem
// The public key must also be pinned in the app build before any client seals to it.
targetScope = 'resourceGroup'

@description('Azure region.')
param location string = resourceGroup().location

@description('App Service plan of the gateway (never shared with the API server).')
param appServicePlanName string = 'asp-calltype-push-gateway'

@description('Web app name. Must be globally unique.')
param webAppName string = 'calltype-push-gateway'

@description('Plan SKU. B1 is enough: one push is one small outbound request.')
param skuName string = 'B1'

@description('.NET runtime version, matches CallType.PushGateway target framework.')
param dotnetVersion string = '10.0'

@description('Bearer key the API server sends (API setting Push:Gateway:ApiKey), at least 32 characters.')
@minLength(32)
@secure()
param gatewayApiKey string

@description('Current X25519 private key, base64url (Gateway:PrivateKey).')
@secure()
param gatewayPrivateKey string

@description('Previous X25519 private key during a rotation, empty otherwise (Gateway:PreviousPrivateKey).')
@secure()
param gatewayPreviousPrivateKey string = ''

@description('Allowed platform/app/env tuples (Gateway:Apps), e.g. apns/cz.zcloud.jay/prod.')
param allowedApps array = [
  'apns/cz.zcloud.jay/prod'
  'apns-voip/cz.zcloud.jay/prod'
  'fcm/cz.zcloud.jay/prod'
  'webpush/app.jaychat.app/prod'
]

@description('Host suffixes of the Web Push services (Gateway:WebPushHosts).')
param webPushHosts array = [
  'fcm.googleapis.com'
  'push.services.mozilla.com'
  'notify.windows.com'
  'push.apple.com'
]

@description('The whole Firebase service account JSON (Push:FcmServiceAccountJson). Empty = FCM off.')
@secure()
param fcmServiceAccountJson string = ''

@description('APNs auth key id (Push:Apns:KeyId). Empty = APNs off.')
param apnsKeyId string = ''

@description('Apple team id (Push:Apns:TeamId).')
param apnsTeamId string = 'DZR3FD9ZNT'

@description('PEM text of the APNs .p8 key (Push:Apns:PrivateKeyP8).')
@secure()
param apnsPrivateKeyP8 string = ''

@description('VAPID public key, base64url (Push:WebPush:PublicKey). Empty = Web Push off.')
param webPushPublicKey string = ''

@description('VAPID private key, base64url (Push:WebPush:PrivateKey).')
@secure()
param webPushPrivateKey string = ''

@description('VAPID contact (Push:WebPush:Subject).')
param webPushSubject string = 'mailto:martin@zcloud.cz'

@description('Tags.')
param tags object = {
  project: 'calltype'
  component: 'push-gateway'
}

var baseSettings = [
  {
    name: 'ASPNETCORE_ENVIRONMENT'
    value: 'Production'
  }
  {
    name: 'Gateway__ApiKey'
    value: gatewayApiKey
  }
  {
    name: 'Gateway__PrivateKey'
    value: gatewayPrivateKey
  }
  {
    name: 'Gateway__PreviousPrivateKey'
    value: gatewayPreviousPrivateKey
  }
  {
    name: 'Push__FcmServiceAccountJson'
    value: fcmServiceAccountJson
  }
  {
    name: 'Push__Apns__KeyId'
    value: apnsKeyId
  }
  {
    name: 'Push__Apns__TeamId'
    value: apnsTeamId
  }
  {
    name: 'Push__Apns__PrivateKeyP8'
    value: apnsPrivateKeyP8
  }
  {
    name: 'Push__WebPush__PublicKey'
    value: webPushPublicKey
  }
  {
    name: 'Push__WebPush__PrivateKey'
    value: webPushPrivateKey
  }
  {
    name: 'Push__WebPush__Subject'
    value: webPushSubject
  }
]

var appTupleSettings = [for (app, i) in allowedApps: {
  name: 'Gateway__Apps__${i}'
  value: app
}]

var hostSettings = [for (host, i) in webPushHosts: {
  name: 'Gateway__WebPushHosts__${i}'
  value: host
}]

resource plan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: appServicePlanName
  location: location
  tags: tags
  sku: {
    name: skuName
    capacity: 1
  }
  kind: 'linux'
  properties: {
    reserved: true
  }
}

resource gateway 'Microsoft.Web/sites@2023-12-01' = {
  name: webAppName
  location: location
  kind: 'app,linux'
  tags: tags
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    clientAffinityEnabled: false
    siteConfig: {
      linuxFxVersion: 'DOTNETCORE|${dotnetVersion}'
      minTlsVersion: '1.2'
      ftpsState: 'Disabled'
      alwaysOn: true
      http20Enabled: true
      webSocketsEnabled: false
      healthCheckPath: '/health'
      // No connection strings: the gateway has no database by design (AC-H8).
      appSettings: concat(baseSettings, appTupleSettings, hostSettings)
    }
  }
}

@description('Base URL for the API setting Push:Gateway:Url.')
output gatewayUrl string = 'https://${gateway.properties.defaultHostName}'
