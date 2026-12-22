import 'dart:typed_data';

import 'package:calltype/features/chat/mentions.dart';
import 'package:calltype/shared/models/member_names.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const roster = [
    GroupMemberInfo(
      deviceId: 'PERSON',
      userHandle: 'CT-AAAA-0001',
      displayName: 'Published',
    ),
    GroupMemberInfo(
      deviceId: 'other',
      userHandle: 'CT-BBBB-0002',
      displayName: 'Noncontact',
    ),
    GroupMemberInfo(deviceId: 'me', userHandle: 'CT-CCCC-0003'),
  ];
  final contacts = [
    Contact(
      deviceId: 'person',
      userHandle: 'CT-AAAA-0001',
      displayName: 'Buddy',
      identityKey: Uint8List(0),
      verified: false,
      addedAt: DateTime.utc(2026),
      isBot: false,
      nameChangedAt: 0,
    ),
  ];

  test(
    'channel nickname prefix -> picked token -> identity and nickname chip',
    () {
      final candidates = buildMentionCandidates(
        members: roster,
        contacts: contacts,
        myIdentityId: 'ME',
      );
      final q = activeMentionQuery('@bud', 4)!;
      final candidate = filterMentions(candidates, q.query).single;
      final inserted = applyMention('@bud', q, 4, candidate.token);
      final ids = composerMentionIds(
        inserted.text,
        picked: [(id: candidate.id!, token: candidate.token)],
        members: candidates,
      );
      expect(ids, ['person']);
      final tokens = outgoingMentionTokens(
        inserted.text,
        ids,
        members: roster,
        contacts: contacts,
      );
      final views = mentionViews(
        inserted.text,
        ids: ids,
        tokens: tokens,
        members: roster,
        contacts: contacts,
        myIdentityId: 'me',
      );
      expect(views.single.id, 'person');
      expect(views.single.label, 'Buddy');
      expect(candidates.map((c) => c.id), ['person', 'other']);
    },
  );

  test('typed nicknames, profile names and CT codes resolve human members', () {
    final candidates = buildMentionCandidates(
      members: roster,
      contacts: contacts,
      myIdentityId: 'me',
    );
    for (final name in ['Buddy', 'Published', 'CT-AAAA-0001']) {
      expect(composerMentionIds('@$name', picked: [], members: candidates), [
        'person',
      ]);
    }
    expect(composerMentionIds('@Noncontact', picked: [], members: candidates), [
      'other',
    ]);
    expect(
      composerMentionIds('mail@Buddy', picked: [], members: candidates),
      isEmpty,
    );
  });

  test(
    'live resolver rename overrides stale contact snapshot without changing ids',
    () {
      final candidates = buildMentionCandidates(
        members: roster,
        contacts: contacts,
        myIdentityId: 'me',
        names: MemberNames({'person': 'New nickname'}),
      );
      expect(
        filterMentions(candidates, 'new nick').single.token,
        'New nickname',
      );
      expect(filterMentions(candidates, 'published').single.id, 'person');
    },
  );

  test(
    'picked nickname wins over a different member with that public name',
    () {
      const candidates = [
        MentionCandidate(id: 'person', label: 'Echo', token: 'Echo'),
        MentionCandidate(
          id: 'bot',
          label: 'Robot',
          token: 'Robot',
          profileName: 'Echo',
          isBot: true,
        ),
      ];
      expect(
        composerMentionIds(
          '@Echo',
          picked: [(id: 'person', token: 'Echo')],
          members: candidates,
        ),
        ['person'],
      );
    },
  );
}
