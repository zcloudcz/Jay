/// `backup_state` key prefix marking a space channel this identity lost
/// access to (removed from a private channel, or the channel deleted).
///
/// Its own file so the search directory can read it without importing the
/// whole space service.
const lostChannelKeyPrefix = 'space-channel-lost:';
