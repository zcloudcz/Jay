/// `backup_state` key prefix marking a space channel this identity lost
/// access to (removed from a private channel, or the channel deleted).
///
/// Its own file so the search directory can read it without importing the
/// whole space service.
const lostChannelKeyPrefix = 'space-channel-lost:';

/// `backup_state` key prefix marking a space channel this identity manages
/// (group role `admin` in it), as of the last refresh of the space. Read
/// by the local canvas edit check; never authoritative.
const channelManagerKeyPrefix = 'space-channel-manager:';

/// `backup_state` key prefix of the keys this device already sent to an OWN
/// other device (id follows): the value is a JSON object `{scopeId: epoch}`
/// of the sends the hub accepted (`SpaceService.shareKeysWithOwnDevices`).
/// Local bookkeeping only: never exported, deleted with the space rows on
/// wipe and linking reset.
const ownKeysServedKeyPrefix = 'space-keys-served:';
