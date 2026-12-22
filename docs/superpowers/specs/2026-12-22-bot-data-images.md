# Bot data images and channel mentions, 1.10.0

M2: shared protocol data_images.dart extracts markdown or bare base64 image/*
URLs in outgoing bot replies, final edits and sendInstead. Maximum 8 images,
8 MiB each, 16 MiB total per answer, checked before allocating decoded bytes.
Images go through the ordinary _sendFile E2E path; small supported images are
inline file attachments. Preserve order, route, reply and thread. Temporary
private files stay within the bot store directory and are removed in finally.
Stable per-answer/image ids and encrypted-store receipts prevent repeated final
edits/retries from publishing duplicates. Interim edits show [image] and never
publish an attachment. Non-image data URLs and remote image links are unchanged.
Malformed, empty, unsupported-encoding or oversize images collapse to [image],
never raw base64. Final text stays a separate normal text message when nonempty.

Incoming ordinary text and text edits collapse old-bot data image URLs before
persistence. Saved messages retain bounded inline rendering. Unsupported data images,
quoted previews, editing and clipboard copies use the short fallback. No body format/encryption primitive changed.
Tests: data_images_test.dart, data_image_send_test.dart (real pairwise E2E),
data_image_inbox_test.dart. Future release needs BOT_BUNDLES=1 BOT_IMAGES=1;
no bundles/images were published and no bot services restarted here.

M1: buildMentionCandidates now uses MemberNames, supports a supplied live names
snapshot, compares ids case-insensitively and emits canonical ids. The pure
composerMentionIds accepts all channel/group candidates, resolving typed human
nicknames, profile names and handles as well as bots, with picked spans taking
precedence. Suggestions keep non-contact members. channel_mentions_test.dart
exercises prefix -> suggestion -> wire identity/token -> nickname chip model.
ChatScreen watches LiveMemberNames and passes the channel roster to MessageInput.
mention_flow_test.dart exercises picker selection through encrypted delivery,
recipient mention storage and a live nickname change on the rendered bubble.
