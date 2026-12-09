# Old bot store fixture (Buzz regression "upgrade loses bots")

Written by the PREVIOUS runtime: `origin/master` at `475c79c` (drift schema 10, before the spaces project).
`old_store_test.dart` starts the current runtime on a copy and checks identity, ratchet session, group topic,
stored form and bridge state.

| File | Content |
| --- | --- |
| `bot.store` | the bot's encrypted store (key = `testStoreKey`, 32 zero bytes) |
| `bot.store.sqlite` | the bot's SQLite at schema 10 (sessions, topic, form, bridge state rows) |
| `alice.json`, `alice.sqlite` | the test user's keys and session (test-only keys, no real secret) |
| `meta.json` | ids the test needs (bot device id and handle, stored form) |

Regenerate (only on purpose, e.g. to pin a newer previous release):

```bash
git worktree add --detach /tmp/old <previous release commit>
cp make_old_store_test.dart fixture_user.dart /tmp/old/src/bots/calltype_bot/test/fixtures/old_store/
cd /tmp/old/src/client/calltype_core && dart pub get && dart run build_runner build --delete-conflicting-outputs
cd /tmp/old/src/bots/calltype_bot && dart pub get
OUT=/tmp/old-store dart test test/fixtures/old_store/make_old_store_test.dart
cp /tmp/old-store/{alice.json,alice.sqlite,bot.store,bot.store.sqlite,meta.json} <this dir>
```

In this checkout `make_old_store_test.dart` is skipped (`OUT` unset).
