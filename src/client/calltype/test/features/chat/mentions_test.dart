import 'dart:typed_data';

import 'package:calltype_core/messaging/mentions.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype/features/chat/mentions.dart';
import 'package:flutter_test/flutter_test.dart';

Contact contact(String id, String handle, {String? name, bool bot = false}) =>
    Contact(
      deviceId: id,
      userHandle: handle,
      displayName: name,
      identityKey: Uint8List(0),
      verified: false,
      addedAt: DateTime(2026),
      isBot: bot,
      nameChangedAt: 0,
    );

void main() {
  group('activeMentionQuery', () {
    test('at the start of the text', () {
      final q = activeMentionQuery('@he', 3)!;
      expect(q.start, 0);
      expect(q.query, 'he');
    });

    test('after a space, uses text up to the cursor only', () {
      final q = activeMentionQuery('hi @he there', 6)!;
      expect(q.start, 3);
      expect(q.query, 'he');
    });

    test('bare @ gives an empty query', () {
      expect(activeMentionQuery('hi @', 4)!.query, isEmpty);
    });

    test('null for mid-word @, e-mail, space after token, bad cursor', () {
      expect(activeMentionQuery('a@b', 3), isNull);
      expect(activeMentionQuery('mail me@x.cz', 12), isNull);
      expect(activeMentionQuery('@he ', 4), isNull);
      expect(activeMentionQuery('hello', 5), isNull);
      expect(activeMentionQuery('@he', -1), isNull);
      expect(activeMentionQuery('@he', 4), isNull);
    });
  });

  test('applyMention replaces only the partial token', () {
    const text = 'hi @he there';
    final q = activeMentionQuery(text, 6)!;
    final r = applyMention(text, q, 6, 'Hermes');
    expect(r.text, 'hi @Hermes  there');
    expect(r.cursor, 'hi @Hermes '.length);
  });

  test('filterMentions is case-insensitive over label, token and detail', () {
    const a = MentionCandidate(
      label: 'Boss',
      token: 'Hermes',
      detail: 'CT-AAAA-BBBB',
    );
    const b = MentionCandidate(label: 'Eve', token: 'CT-CCCC-DDDD');
    expect(filterMentions([a, b], ''), [a, b]);
    expect(filterMentions([a, b], 'HERM'), [a]);
    expect(filterMentions([a, b], 'boss'), [a]);
    expect(filterMentions([a, b], 'cccc'), [b]);
    expect(filterMentions([a, b], 'zzz'), isEmpty);
  });

  group('buildMentionCandidates', () {
    test('token is the user\'s own name for the member; the profile name '
        'and the handle stay searchable', () {
      final c = buildMentionCandidates(
        members: const [
          GroupMemberInfo(
            deviceId: 'b',
            userHandle: 'CT-1',
            displayName: 'Hermes',
            isBot: true,
          ),
        ],
        contacts: [contact('b', 'CT-1', name: 'My buddy')],
        myIdentityId: 'me',
      );
      expect(c.single.token, 'My buddy');
      expect(c.single.label, 'My buddy');
      expect(c.single.profileName, 'Hermes');
      expect(c.single.detail, 'CT-1');
      expect(c.single.isBot, isTrue);
      expect(c.single.id, 'b');
      for (final query in ['budd', 'herm', 'ct-1']) {
        expect(filterMentions(c, query), c, reason: query);
      }
      expect(filterMentions(c, 'nobody'), isEmpty);
    });

    test('without a local name the profile name is the token', () {
      final c = buildMentionCandidates(
        members: const [
          GroupMemberInfo(deviceId: 'b', userHandle: 'CT-1', displayName: 'Bo'),
        ],
        contacts: [contact('b', 'CT-1', name: '  ')],
        myIdentityId: 'me',
      );
      expect(c.single.token, 'Bo');
      expect(c.single.profileName, isNull);
    });

    test('token falls back to handle; bot flag from contact', () {
      final c = buildMentionCandidates(
        members: const [GroupMemberInfo(deviceId: 'b')],
        contacts: [contact('b', 'CT-1', bot: true)],
        myIdentityId: 'me',
      );
      expect(c.single.token, 'CT-1');
      expect(c.single.label, 'CT-1');
      expect(c.single.isBot, isTrue);
    });

    test('skips self and members without any handle', () {
      final c = buildMentionCandidates(
        members: const [
          GroupMemberInfo(deviceId: 'me', userHandle: 'CT-ME'),
          GroupMemberInfo(deviceId: 'x'),
          GroupMemberInfo(deviceId: 'y', userHandle: 'CT-Y'),
        ],
        contacts: const [],
        myIdentityId: 'me',
      );
      expect(c.map((e) => e.token), ['CT-Y']);
    });
  });

  group('senderLabel', () {
    const members = [
      GroupMemberInfo(deviceId: 'a', userHandle: 'CT-A', displayName: 'Anna'),
      GroupMemberInfo(deviceId: 'h', userHandle: 'CT-H'),
    ];
    test('prefers local contact name, then profile name, then handles', () {
      final contacts = [
        contact('a', 'CT-A', name: 'Sis'),
        contact('c', 'CT-C'),
      ];
      String l(String id) =>
          senderLabel(id, members: members, contacts: contacts);
      expect(l('a'), 'Sis');
      expect(l('h'), 'CT-H');
      expect(l('c'), 'CT-C');
      expect(l('zzz'), 'zzz');
      expect(senderLabel('a', members: members, contacts: []), 'Anna');
    });
  });

  group('mentions by name', () {
    const members = [
      GroupMemberInfo(deviceId: 'a', userHandle: 'CT-A', displayName: 'Anna'),
      GroupMemberInfo(
        deviceId: 'h',
        userHandle: 'CT-H',
        displayName: 'Hermes',
        isBot: true,
      ),
      GroupMemberInfo(deviceId: 'me', userHandle: 'CT-ME', displayName: 'Me'),
    ];

    test('outgoingMentionTokens: own name, profile name or handle, only for '
        'mentioned ids', () {
      final contacts = [contact('a', 'CT-A', name: 'Sis')];
      expect(
        outgoingMentionTokens(
          '@Sis, @anna and @CT-H; not @Hermes',
          ['a'],
          members: members,
          contacts: contacts,
        ),
        [
          const MentionToken(id: 'a', token: 'Sis'),
          const MentionToken(id: 'a', token: 'anna'),
        ],
      );
      // A name that is not in the text: mentioned by id, no token.
      expect(
        outgoingMentionTokens(
          'hello',
          ['a'],
          members: members,
          contacts: contacts,
        ),
        isEmpty,
      );
    });

    test('mentionViews: the sender token is drawn with the viewer\'s name', () {
      final views = mentionViews(
        'hi @Kamoska and @Robot!',
        ids: const ['a', 'h'],
        tokens: const [
          MentionToken(id: 'a', token: 'Kamoska'),
          MentionToken(id: 'h', token: 'Robot'),
        ],
        members: members,
        contacts: [contact('a', 'CT-A', name: 'Sis')],
        myIdentityId: 'me',
      );
      expect(views.map((v) => (v.start, v.end, v.id, v.label, v.isBot)), [
        (3, 11, 'a', 'Sis', false),
        (16, 22, 'h', 'Hermes', true),
      ]);
    });

    test('mentionViews: ids without tokens are found by public names; the '
        'viewer is marked', () {
      final views = mentionViews(
        '@CT-ME and @Hermes',
        ids: const ['me', 'h'],
        members: members,
        contacts: const [],
        myIdentityId: 'ME',
      );
      expect(views.map((v) => (v.id, v.label, v.isSelf)), [
        ('me', 'Me', true),
        ('h', 'Hermes', false),
      ]);
    });

    test('mentionViews: a sender label for an id that is neither a member '
        'nor a contact is no chip; a contact outside the roster is', () {
      List<MentionView> views(List<Contact> contacts) => mentionViews(
        'ask @TrustedAdmin and @Anna',
        ids: const ['x', 'a'],
        tokens: const [
          MentionToken(id: 'x', token: 'TrustedAdmin'),
          MentionToken(id: 'a', token: 'Anna'),
        ],
        members: members,
        contacts: contacts,
        myIdentityId: 'me',
      );
      // Unknown id: the text stays as sent, nothing to tap.
      expect(views(const []).map((v) => (v.id, v.label)), [('a', 'Anna')]);
      // Known to this device: drawn with THIS user's name, never with the
      // sender's label.
      expect(views([contact('x', 'CT-X', name: 'Xaver')]).map((v) => v.label), [
        'Xaver',
        'Anna',
      ]);
    });

    test('outgoingMentionTokens: a token the message already carries still '
        'counts after the contact was renamed', () {
      List<MentionToken> tokens(List<MentionToken> known) =>
          outgoingMentionTokens(
            'still for @Sis, also @Sestra',
            ['A'],
            members: members,
            contacts: [contact('a', 'CT-A', name: 'Sestra')],
            known: known,
          );
      expect(tokens(const []), [const MentionToken(id: 'a', token: 'Sestra')]);
      expect(
        tokens(const [
          MentionToken(id: 'a', token: 'Sis'),
          // Not one of the mentioned ids: ignored.
          MentionToken(id: 'h', token: 'also'),
        ]),
        [
          const MentionToken(id: 'a', token: 'Sis'),
          const MentionToken(id: 'a', token: 'Sestra'),
        ],
      );
    });

    test('composerMentionIds: a picked nickname wins over a bot with that '
        'public name; typed bot names still count', () {
      const bots = [(id: 'bot', name: 'Echo', handle: 'CT-ECHO')];
      const pickedPerson = [(token: 'Echo', id: 'person')];
      // Picked a PERSON the user calls "Echo": the bot is not addressed.
      expect(
        composerMentionIds('@Echo come here', picked: pickedPerson, bots: bots),
        ['person'],
      );
      // The bot named by its handle next to it is addressed as well.
      expect(
        composerMentionIds(
          '@Echo ask @ct-echo',
          picked: pickedPerson,
          bots: bots,
        ),
        ['person', 'bot'],
      );
      // No pick (typed by hand, a restored draft): the bot's public name.
      expect(composerMentionIds('@echo ping', picked: const [], bots: bots), [
        'bot',
      ]);
      // The pick was deleted from the text again: only what is typed.
      expect(
        composerMentionIds('@CT-ECHO ping', picked: pickedPerson, bots: bots),
        ['bot'],
      );
      // A longer picked token is taken whole, not as the bot's `@Echo`.
      expect(
        composerMentionIds(
          '@Echo Base hello',
          picked: const [(token: 'Echo Base', id: 'person')],
          bots: bots,
        ),
        ['person'],
      );
      // The bot itself picked: once.
      expect(
        composerMentionIds(
          '@Echo ping',
          picked: const [(token: 'Echo', id: 'bot')],
          bots: bots,
        ),
        ['bot'],
      );
    });

    test('survivingPicks: a deleted pick does not address its identity '
        'through a longer or a later pick (review 2)', () {
      const bot = (token: 'Echo', id: 'bot');
      const smith = (token: 'Echo Smith', id: 'smith');
      // Picked the bot, deleted it, picked "Echo Smith": one mention left.
      expect(mentionedIds('ok @Echo Smith come', [bot, smith]), ['smith']);
      expect(survivingPicks('ok @Echo Smith come', [bot, smith]), [smith]);
      // Both really in the text: both, in pick order.
      expect(mentionedIds('@Echo and @Echo Smith', [bot, smith]), [
        'bot',
        'smith',
      ]);
      // The same label picked for two identities: one place = the latest.
      const person = (token: 'Echo', id: 'person');
      expect(mentionedIds('hi @Echo', [bot, person]), ['person']);
      expect(mentionedIds('hi @Echo', [person, bot, person]), ['person']);
      expect(survivingPicks('hi @Echo', [person, bot, person]), [person]);
      // Two places keep both.
      expect(mentionedIds('@Echo @Echo', [bot, person]), ['bot', 'person']);
      // Nothing left in the text.
      expect(survivingPicks('hi Echo', [bot, person]), isEmpty);
      // A restored draft goes the same way: the stale bot pick never
      // reaches the wire next to a typed bot handle either.
      expect(
        composerMentionIds(
          '@Echo Smith look',
          picked: [bot, smith],
          bots: const [(id: 'bot', name: 'Echo', handle: 'CT-ECHO')],
        ),
        ['smith'],
      );
    });

    test('outgoingMentionTokens: a nickname shared with a bot that is '
        'addressed by its handle still names the person (review 2)', () {
      const roster = [
        GroupMemberInfo(deviceId: 'a', userHandle: 'CT-A', displayName: 'Anna'),
        GroupMemberInfo(
          deviceId: 'e',
          userHandle: 'CT-ECHO',
          displayName: 'Echo',
          isBot: true,
        ),
      ];
      final contacts = [contact('a', 'CT-A', name: 'Echo')];
      expect(
        outgoingMentionTokens(
          '@Echo ask @CT-ECHO',
          ['a', 'e'],
          members: roster,
          contacts: contacts,
        ),
        [
          const MentionToken(id: 'a', token: 'Echo'),
          const MentionToken(id: 'e', token: 'CT-ECHO'),
        ],
      );
      // Only the shared name in the text: nobody can tell, no token.
      expect(
        outgoingMentionTokens(
          '@Echo and @Echo',
          ['a', 'e'],
          members: roster,
          contacts: contacts,
        ),
        isEmpty,
      );
    });

    test('mentionViews: no ids, or no name in the text = no chip', () {
      expect(
        mentionViews(
          '@Anna',
          ids: const [],
          members: members,
          contacts: const [],
          myIdentityId: 'me',
        ),
        isEmpty,
      );
      expect(
        mentionViews(
          'the viewer\'s own contact name @Sis was never sent',
          ids: const ['a'],
          members: members,
          contacts: [contact('a', 'CT-A', name: 'Sis')],
          myIdentityId: 'me',
        ),
        isEmpty,
      );
    });
  });
}
