#!/usr/bin/env python3
"""Writes data_v<N>.sql for every drift_schema_v<N>.json in drift/.

One logical data set (contacts with a bot, a direct chat, a group the bot
writes in, its topic, messages, and the later per-version extras) is reduced
to the columns and tables each schema version has. Run from this directory
after adding a schema dump:

    python3 make_data.py

WHY generated: the rows must be the SAME people, conversations and messages
at every version, so a migration test can assert that each one survives
unchanged; hand-written files per version drift apart.
"""

import glob
import json
import os
import re

ALICE = "a11ce000-0000-4000-8000-000000000001"
BOT = "b0770000-0000-4000-8000-000000000002"
SELF = "5e1f0000-0000-4000-8000-000000000004"
GROUP = "6a0f0000-0000-4000-8000-000000000003"
CHANNEL = "c4a00000-0000-4000-8000-000000000005"
T0 = 1793491200  # 2026-11-01T00:00:00Z, seconds (drift's int DateTime)

# Table -> rows. Columns a version lacks are dropped; tables it lacks are
# skipped. Every NOT NULL column without a default of the OLDEST schema that
# has the table is set here.
DATA = {
    "contacts": [
        {"device_id": ALICE, "user_handle": "CT-ALIC-E001",
         "display_name": "Alice", "identity_key": "X'" + "01" * 32 + "'",
         "verified": 1, "added_at": T0, "is_bot": 0,
         "name_changed_at": 0},
        # The bot (Buzz bug "upgrade silently loses agents"): before v2 there
        # is no is_bot column, it is an ordinary contact there.
        {"device_id": BOT, "user_handle": "CT-B0TT-Y002",
         "display_name": "Helper bot", "identity_key": "X'" + "02" * 32 + "'",
         "verified": 0, "added_at": T0 + 60, "is_bot": 1,
         "name_changed_at": 0},
    ],
    "conversations": [
        {"id": ALICE, "type": "direct", "title": None,
         "last_message_at": T0 + 300, "unread_count": 1},
        {"id": GROUP, "type": "group", "title": "Release team",
         "last_message_at": T0 + 600, "unread_count": 2,
         "organization_id": None, "organization_name": None},
    ],
    "messages": [
        {"id": "m-1", "conversation_id": ALICE, "sender_id": ALICE,
         "body": "hello", "type": "text", "status": "delivered",
         "created_at": T0 + 300, "received_at": T0 + 301},
        {"id": "m-2", "conversation_id": GROUP, "sender_id": SELF,
         "body": "ship it?", "type": "text", "status": "sent",
         "created_at": T0 + 400, "received_at": None},
        {"id": "m-3", "conversation_id": GROUP, "sender_id": BOT,
         "body": "Build is green.", "type": "text", "status": "delivered",
         "created_at": T0 + 600, "received_at": T0 + 601,
         "reply_to_id": "m-2", "reply_sender_id": SELF,
         "reply_preview": "ship it?", "forwarded": 0, "deleted": 0,
         "edited_at": None,
         "actions_json": '[{"id":"deploy","label":"Deploy"}]'},
        {"id": "m-4", "conversation_id": GROUP, "sender_id": ALICE,
         "body": "Thanks", "type": "text", "status": "delivered",
         "created_at": T0 + 700, "received_at": T0 + 701},
    ],
    "backup_state": [
        # Group topic (spec 2026-11-13) and a participant colour: both live in
        # the key-value table, which every version has.
        {"key": "group-topic:" + GROUP,
         "value": json.dumps({"topic": "Ship 1.1", "version": 5,
                              "setBy": SELF}, separators=(",", ":"))},
        {"key": "participant_color:CT-B0TT-Y002", "value": "3"},
    ],
    "channels": [
        {"channel_id": CHANNEL, "handle": "jay-news", "name": "Jay news",
         "description": "", "follower_count": 10, "role": None,
         "is_following": 1, "unread_count": 0, "status": "active"},
    ],
    "message_reactions": [
        {"message_id": "m-3", "reactor_id": ALICE,
         "conversation_id": GROUP, "emoji": "\U0001F44D",
         "reacted_at": (T0 + 650) * 1000},
    ],
    "message_pins": [
        {"conversation_id": GROUP, "message_id": "m-3", "pinned": 1,
         "pinned_by": ALICE, "changed_at": (T0 + 660) * 1000},
    ],
}


def literal(value):
    if value is None:
        return "NULL"
    if isinstance(value, int):
        return str(value)
    if value.startswith("X'"):
        return value
    return "'" + value.replace("'", "''") + "'"


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    for path in sorted(glob.glob(os.path.join(here, "drift", "drift_schema_v*.json"))):
        version = int(re.search(r"_v(\d+)\.json$", path).group(1))
        schema = json.load(open(path))
        tables = {
            e["data"]["name"]: {c["name"] for c in e["data"]["columns"]}
            for e in schema["entities"] if e["type"] == "table"
        }
        lines = [
            f"-- Data fixture for drift schema version {version}, written by",
            "-- make_data.py from drift/drift_schema_v%d.json. Do not edit." % version,
        ]
        for table, rows in DATA.items():
            if table not in tables:
                continue
            for row in rows:
                cols = [c for c in row if c in tables[table]]
                lines.append(
                    f"INSERT INTO \"{table}\" ({', '.join(cols)}) VALUES "
                    f"({', '.join(literal(row[c]) for c in cols)});")
        with open(os.path.join(here, f"data_v{version}.sql"), "w",
                  encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        print(f"data_v{version}.sql")


if __name__ == "__main__":
    main()
