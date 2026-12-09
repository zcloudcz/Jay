-- Data fixture for drift schema version 3, written by
-- make_data.py from drift/drift_schema_v3.json. Do not edit.
INSERT INTO "contacts" (device_id, user_handle, display_name, identity_key, verified, added_at, is_bot) VALUES ('a11ce000-0000-4000-8000-000000000001', 'CT-ALIC-E001', 'Alice', X'0101010101010101010101010101010101010101010101010101010101010101', 1, 1793491200, 0);
INSERT INTO "contacts" (device_id, user_handle, display_name, identity_key, verified, added_at, is_bot) VALUES ('b0770000-0000-4000-8000-000000000002', 'CT-B0TT-Y002', 'Helper bot', X'0202020202020202020202020202020202020202020202020202020202020202', 0, 1793491260, 1);
INSERT INTO "conversations" (id, type, title, last_message_at, unread_count) VALUES ('a11ce000-0000-4000-8000-000000000001', 'direct', NULL, 1793491500, 1);
INSERT INTO "conversations" (id, type, title, last_message_at, unread_count, organization_id, organization_name) VALUES ('6a0f0000-0000-4000-8000-000000000003', 'group', 'Release team', 1793491800, 2, NULL, NULL);
INSERT INTO "messages" (id, conversation_id, sender_id, body, type, status, created_at, received_at) VALUES ('m-1', 'a11ce000-0000-4000-8000-000000000001', 'a11ce000-0000-4000-8000-000000000001', 'hello', 'text', 'delivered', 1793491500, 1793491501);
INSERT INTO "messages" (id, conversation_id, sender_id, body, type, status, created_at, received_at) VALUES ('m-2', '6a0f0000-0000-4000-8000-000000000003', '5e1f0000-0000-4000-8000-000000000004', 'ship it?', 'text', 'sent', 1793491600, NULL);
INSERT INTO "messages" (id, conversation_id, sender_id, body, type, status, created_at, received_at) VALUES ('m-3', '6a0f0000-0000-4000-8000-000000000003', 'b0770000-0000-4000-8000-000000000002', 'Build is green.', 'text', 'delivered', 1793491800, 1793491801);
INSERT INTO "messages" (id, conversation_id, sender_id, body, type, status, created_at, received_at) VALUES ('m-4', '6a0f0000-0000-4000-8000-000000000003', 'a11ce000-0000-4000-8000-000000000001', 'Thanks', 'text', 'delivered', 1793491900, 1793491901);
INSERT INTO "backup_state" (key, value) VALUES ('group-topic:6a0f0000-0000-4000-8000-000000000003', '{"topic":"Ship 1.1","version":5,"setBy":"5e1f0000-0000-4000-8000-000000000004"}');
INSERT INTO "backup_state" (key, value) VALUES ('participant_color:CT-B0TT-Y002', '3');
INSERT INTO "channels" (channel_id, handle, name, description, follower_count, role, is_following, unread_count) VALUES ('c4a00000-0000-4000-8000-000000000005', 'jay-news', 'Jay news', '', 10, NULL, 1, 0);
