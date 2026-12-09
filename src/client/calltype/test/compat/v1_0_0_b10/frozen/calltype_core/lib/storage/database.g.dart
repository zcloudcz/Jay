// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'database.dart';

// ignore_for_file: type=lint
class $ContactsTable extends Contacts with TableInfo<$ContactsTable, Contact> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $ContactsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _deviceIdMeta = const VerificationMeta(
    'deviceId',
  );
  @override
  late final GeneratedColumn<String> deviceId = GeneratedColumn<String>(
    'device_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _userHandleMeta = const VerificationMeta(
    'userHandle',
  );
  @override
  late final GeneratedColumn<String> userHandle = GeneratedColumn<String>(
    'user_handle',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _displayNameMeta = const VerificationMeta(
    'displayName',
  );
  @override
  late final GeneratedColumn<String> displayName = GeneratedColumn<String>(
    'display_name',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _identityKeyMeta = const VerificationMeta(
    'identityKey',
  );
  @override
  late final GeneratedColumn<Uint8List> identityKey =
      GeneratedColumn<Uint8List>(
        'identity_key',
        aliasedName,
        false,
        type: DriftSqlType.blob,
        requiredDuringInsert: true,
      );
  static const VerificationMeta _verifiedMeta = const VerificationMeta(
    'verified',
  );
  @override
  late final GeneratedColumn<bool> verified = GeneratedColumn<bool>(
    'verified',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("verified" IN (0, 1))',
    ),
    defaultValue: const Constant(false),
  );
  static const VerificationMeta _addedAtMeta = const VerificationMeta(
    'addedAt',
  );
  @override
  late final GeneratedColumn<DateTime> addedAt = GeneratedColumn<DateTime>(
    'added_at',
    aliasedName,
    false,
    type: DriftSqlType.dateTime,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _isBotMeta = const VerificationMeta('isBot');
  @override
  late final GeneratedColumn<bool> isBot = GeneratedColumn<bool>(
    'is_bot',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("is_bot" IN (0, 1))',
    ),
    defaultValue: const Constant(false),
  );
  static const VerificationMeta _nameChangedAtMeta = const VerificationMeta(
    'nameChangedAt',
  );
  @override
  late final GeneratedColumn<int> nameChangedAt = GeneratedColumn<int>(
    'name_changed_at',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: false,
    defaultValue: const Constant(0),
  );
  @override
  List<GeneratedColumn> get $columns => [
    deviceId,
    userHandle,
    displayName,
    identityKey,
    verified,
    addedAt,
    isBot,
    nameChangedAt,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'contacts';
  @override
  VerificationContext validateIntegrity(
    Insertable<Contact> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('device_id')) {
      context.handle(
        _deviceIdMeta,
        deviceId.isAcceptableOrUnknown(data['device_id']!, _deviceIdMeta),
      );
    } else if (isInserting) {
      context.missing(_deviceIdMeta);
    }
    if (data.containsKey('user_handle')) {
      context.handle(
        _userHandleMeta,
        userHandle.isAcceptableOrUnknown(data['user_handle']!, _userHandleMeta),
      );
    } else if (isInserting) {
      context.missing(_userHandleMeta);
    }
    if (data.containsKey('display_name')) {
      context.handle(
        _displayNameMeta,
        displayName.isAcceptableOrUnknown(
          data['display_name']!,
          _displayNameMeta,
        ),
      );
    }
    if (data.containsKey('identity_key')) {
      context.handle(
        _identityKeyMeta,
        identityKey.isAcceptableOrUnknown(
          data['identity_key']!,
          _identityKeyMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_identityKeyMeta);
    }
    if (data.containsKey('verified')) {
      context.handle(
        _verifiedMeta,
        verified.isAcceptableOrUnknown(data['verified']!, _verifiedMeta),
      );
    }
    if (data.containsKey('added_at')) {
      context.handle(
        _addedAtMeta,
        addedAt.isAcceptableOrUnknown(data['added_at']!, _addedAtMeta),
      );
    } else if (isInserting) {
      context.missing(_addedAtMeta);
    }
    if (data.containsKey('is_bot')) {
      context.handle(
        _isBotMeta,
        isBot.isAcceptableOrUnknown(data['is_bot']!, _isBotMeta),
      );
    }
    if (data.containsKey('name_changed_at')) {
      context.handle(
        _nameChangedAtMeta,
        nameChangedAt.isAcceptableOrUnknown(
          data['name_changed_at']!,
          _nameChangedAtMeta,
        ),
      );
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {deviceId};
  @override
  Contact map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return Contact(
      deviceId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}device_id'],
      )!,
      userHandle: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}user_handle'],
      )!,
      displayName: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}display_name'],
      ),
      identityKey: attachedDatabase.typeMapping.read(
        DriftSqlType.blob,
        data['${effectivePrefix}identity_key'],
      )!,
      verified: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}verified'],
      )!,
      addedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}added_at'],
      )!,
      isBot: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}is_bot'],
      )!,
      nameChangedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}name_changed_at'],
      )!,
    );
  }

  @override
  $ContactsTable createAlias(String alias) {
    return $ContactsTable(attachedDatabase, alias);
  }
}

class Contact extends DataClass implements Insertable<Contact> {
  /// Remote device UUID — primary identity in anonymous mode.
  final String deviceId;

  /// Human-readable handle (e.g. CT-A1B2-C3D4) for display.
  final String userHandle;

  /// Optional friendly name set by the local user.
  final String? displayName;

  /// Signal Protocol identity public key (raw bytes).
  final Uint8List identityKey;

  /// Whether the identity key has been verified out-of-band
  /// (e.g. via QR code safety number comparison).
  final bool verified;

  /// When this contact was first added locally.
  final DateTime addedAt;

  /// Self-declared by the remote device at registration (server `isBot`).
  /// NOT a verification — it only drives the "BOT" badge, the third-party
  /// notice and hiding of call buttons (bots cannot take calls).
  final bool isBot;

  /// When [displayName] was last set by the user on any own device, in ms
  /// since epoch on that device's clock; 0 = never (a profile suggestion or
  /// an old row). Contact sync between own devices is last writer wins by
  /// this value (spec 2026-11-08-contact-sync).
  final int nameChangedAt;
  const Contact({
    required this.deviceId,
    required this.userHandle,
    this.displayName,
    required this.identityKey,
    required this.verified,
    required this.addedAt,
    required this.isBot,
    required this.nameChangedAt,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['device_id'] = Variable<String>(deviceId);
    map['user_handle'] = Variable<String>(userHandle);
    if (!nullToAbsent || displayName != null) {
      map['display_name'] = Variable<String>(displayName);
    }
    map['identity_key'] = Variable<Uint8List>(identityKey);
    map['verified'] = Variable<bool>(verified);
    map['added_at'] = Variable<DateTime>(addedAt);
    map['is_bot'] = Variable<bool>(isBot);
    map['name_changed_at'] = Variable<int>(nameChangedAt);
    return map;
  }

  ContactsCompanion toCompanion(bool nullToAbsent) {
    return ContactsCompanion(
      deviceId: Value(deviceId),
      userHandle: Value(userHandle),
      displayName: displayName == null && nullToAbsent
          ? const Value.absent()
          : Value(displayName),
      identityKey: Value(identityKey),
      verified: Value(verified),
      addedAt: Value(addedAt),
      isBot: Value(isBot),
      nameChangedAt: Value(nameChangedAt),
    );
  }

  factory Contact.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return Contact(
      deviceId: serializer.fromJson<String>(json['deviceId']),
      userHandle: serializer.fromJson<String>(json['userHandle']),
      displayName: serializer.fromJson<String?>(json['displayName']),
      identityKey: serializer.fromJson<Uint8List>(json['identityKey']),
      verified: serializer.fromJson<bool>(json['verified']),
      addedAt: serializer.fromJson<DateTime>(json['addedAt']),
      isBot: serializer.fromJson<bool>(json['isBot']),
      nameChangedAt: serializer.fromJson<int>(json['nameChangedAt']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'deviceId': serializer.toJson<String>(deviceId),
      'userHandle': serializer.toJson<String>(userHandle),
      'displayName': serializer.toJson<String?>(displayName),
      'identityKey': serializer.toJson<Uint8List>(identityKey),
      'verified': serializer.toJson<bool>(verified),
      'addedAt': serializer.toJson<DateTime>(addedAt),
      'isBot': serializer.toJson<bool>(isBot),
      'nameChangedAt': serializer.toJson<int>(nameChangedAt),
    };
  }

  Contact copyWith({
    String? deviceId,
    String? userHandle,
    Value<String?> displayName = const Value.absent(),
    Uint8List? identityKey,
    bool? verified,
    DateTime? addedAt,
    bool? isBot,
    int? nameChangedAt,
  }) => Contact(
    deviceId: deviceId ?? this.deviceId,
    userHandle: userHandle ?? this.userHandle,
    displayName: displayName.present ? displayName.value : this.displayName,
    identityKey: identityKey ?? this.identityKey,
    verified: verified ?? this.verified,
    addedAt: addedAt ?? this.addedAt,
    isBot: isBot ?? this.isBot,
    nameChangedAt: nameChangedAt ?? this.nameChangedAt,
  );
  Contact copyWithCompanion(ContactsCompanion data) {
    return Contact(
      deviceId: data.deviceId.present ? data.deviceId.value : this.deviceId,
      userHandle: data.userHandle.present
          ? data.userHandle.value
          : this.userHandle,
      displayName: data.displayName.present
          ? data.displayName.value
          : this.displayName,
      identityKey: data.identityKey.present
          ? data.identityKey.value
          : this.identityKey,
      verified: data.verified.present ? data.verified.value : this.verified,
      addedAt: data.addedAt.present ? data.addedAt.value : this.addedAt,
      isBot: data.isBot.present ? data.isBot.value : this.isBot,
      nameChangedAt: data.nameChangedAt.present
          ? data.nameChangedAt.value
          : this.nameChangedAt,
    );
  }

  @override
  String toString() {
    return (StringBuffer('Contact(')
          ..write('deviceId: $deviceId, ')
          ..write('userHandle: $userHandle, ')
          ..write('displayName: $displayName, ')
          ..write('identityKey: $identityKey, ')
          ..write('verified: $verified, ')
          ..write('addedAt: $addedAt, ')
          ..write('isBot: $isBot, ')
          ..write('nameChangedAt: $nameChangedAt')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(
    deviceId,
    userHandle,
    displayName,
    $driftBlobEquality.hash(identityKey),
    verified,
    addedAt,
    isBot,
    nameChangedAt,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Contact &&
          other.deviceId == this.deviceId &&
          other.userHandle == this.userHandle &&
          other.displayName == this.displayName &&
          $driftBlobEquality.equals(other.identityKey, this.identityKey) &&
          other.verified == this.verified &&
          other.addedAt == this.addedAt &&
          other.isBot == this.isBot &&
          other.nameChangedAt == this.nameChangedAt);
}

class ContactsCompanion extends UpdateCompanion<Contact> {
  final Value<String> deviceId;
  final Value<String> userHandle;
  final Value<String?> displayName;
  final Value<Uint8List> identityKey;
  final Value<bool> verified;
  final Value<DateTime> addedAt;
  final Value<bool> isBot;
  final Value<int> nameChangedAt;
  final Value<int> rowid;
  const ContactsCompanion({
    this.deviceId = const Value.absent(),
    this.userHandle = const Value.absent(),
    this.displayName = const Value.absent(),
    this.identityKey = const Value.absent(),
    this.verified = const Value.absent(),
    this.addedAt = const Value.absent(),
    this.isBot = const Value.absent(),
    this.nameChangedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  ContactsCompanion.insert({
    required String deviceId,
    required String userHandle,
    this.displayName = const Value.absent(),
    required Uint8List identityKey,
    this.verified = const Value.absent(),
    required DateTime addedAt,
    this.isBot = const Value.absent(),
    this.nameChangedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  }) : deviceId = Value(deviceId),
       userHandle = Value(userHandle),
       identityKey = Value(identityKey),
       addedAt = Value(addedAt);
  static Insertable<Contact> custom({
    Expression<String>? deviceId,
    Expression<String>? userHandle,
    Expression<String>? displayName,
    Expression<Uint8List>? identityKey,
    Expression<bool>? verified,
    Expression<DateTime>? addedAt,
    Expression<bool>? isBot,
    Expression<int>? nameChangedAt,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (deviceId != null) 'device_id': deviceId,
      if (userHandle != null) 'user_handle': userHandle,
      if (displayName != null) 'display_name': displayName,
      if (identityKey != null) 'identity_key': identityKey,
      if (verified != null) 'verified': verified,
      if (addedAt != null) 'added_at': addedAt,
      if (isBot != null) 'is_bot': isBot,
      if (nameChangedAt != null) 'name_changed_at': nameChangedAt,
      if (rowid != null) 'rowid': rowid,
    });
  }

  ContactsCompanion copyWith({
    Value<String>? deviceId,
    Value<String>? userHandle,
    Value<String?>? displayName,
    Value<Uint8List>? identityKey,
    Value<bool>? verified,
    Value<DateTime>? addedAt,
    Value<bool>? isBot,
    Value<int>? nameChangedAt,
    Value<int>? rowid,
  }) {
    return ContactsCompanion(
      deviceId: deviceId ?? this.deviceId,
      userHandle: userHandle ?? this.userHandle,
      displayName: displayName ?? this.displayName,
      identityKey: identityKey ?? this.identityKey,
      verified: verified ?? this.verified,
      addedAt: addedAt ?? this.addedAt,
      isBot: isBot ?? this.isBot,
      nameChangedAt: nameChangedAt ?? this.nameChangedAt,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (deviceId.present) {
      map['device_id'] = Variable<String>(deviceId.value);
    }
    if (userHandle.present) {
      map['user_handle'] = Variable<String>(userHandle.value);
    }
    if (displayName.present) {
      map['display_name'] = Variable<String>(displayName.value);
    }
    if (identityKey.present) {
      map['identity_key'] = Variable<Uint8List>(identityKey.value);
    }
    if (verified.present) {
      map['verified'] = Variable<bool>(verified.value);
    }
    if (addedAt.present) {
      map['added_at'] = Variable<DateTime>(addedAt.value);
    }
    if (isBot.present) {
      map['is_bot'] = Variable<bool>(isBot.value);
    }
    if (nameChangedAt.present) {
      map['name_changed_at'] = Variable<int>(nameChangedAt.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('ContactsCompanion(')
          ..write('deviceId: $deviceId, ')
          ..write('userHandle: $userHandle, ')
          ..write('displayName: $displayName, ')
          ..write('identityKey: $identityKey, ')
          ..write('verified: $verified, ')
          ..write('addedAt: $addedAt, ')
          ..write('isBot: $isBot, ')
          ..write('nameChangedAt: $nameChangedAt, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $ConversationsTable extends Conversations
    with TableInfo<$ConversationsTable, Conversation> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $ConversationsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _idMeta = const VerificationMeta('id');
  @override
  late final GeneratedColumn<String> id = GeneratedColumn<String>(
    'id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _typeMeta = const VerificationMeta('type');
  @override
  late final GeneratedColumn<String> type = GeneratedColumn<String>(
    'type',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _titleMeta = const VerificationMeta('title');
  @override
  late final GeneratedColumn<String> title = GeneratedColumn<String>(
    'title',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _lastMessageAtMeta = const VerificationMeta(
    'lastMessageAt',
  );
  @override
  late final GeneratedColumn<DateTime> lastMessageAt =
      GeneratedColumn<DateTime>(
        'last_message_at',
        aliasedName,
        true,
        type: DriftSqlType.dateTime,
        requiredDuringInsert: false,
      );
  static const VerificationMeta _unreadCountMeta = const VerificationMeta(
    'unreadCount',
  );
  @override
  late final GeneratedColumn<int> unreadCount = GeneratedColumn<int>(
    'unread_count',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: false,
    defaultValue: const Constant(0),
  );
  static const VerificationMeta _organizationIdMeta = const VerificationMeta(
    'organizationId',
  );
  @override
  late final GeneratedColumn<String> organizationId = GeneratedColumn<String>(
    'organization_id',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _organizationNameMeta = const VerificationMeta(
    'organizationName',
  );
  @override
  late final GeneratedColumn<String> organizationName = GeneratedColumn<String>(
    'organization_name',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  @override
  List<GeneratedColumn> get $columns => [
    id,
    type,
    title,
    lastMessageAt,
    unreadCount,
    organizationId,
    organizationName,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'conversations';
  @override
  VerificationContext validateIntegrity(
    Insertable<Conversation> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('id')) {
      context.handle(_idMeta, id.isAcceptableOrUnknown(data['id']!, _idMeta));
    } else if (isInserting) {
      context.missing(_idMeta);
    }
    if (data.containsKey('type')) {
      context.handle(
        _typeMeta,
        type.isAcceptableOrUnknown(data['type']!, _typeMeta),
      );
    } else if (isInserting) {
      context.missing(_typeMeta);
    }
    if (data.containsKey('title')) {
      context.handle(
        _titleMeta,
        title.isAcceptableOrUnknown(data['title']!, _titleMeta),
      );
    }
    if (data.containsKey('last_message_at')) {
      context.handle(
        _lastMessageAtMeta,
        lastMessageAt.isAcceptableOrUnknown(
          data['last_message_at']!,
          _lastMessageAtMeta,
        ),
      );
    }
    if (data.containsKey('unread_count')) {
      context.handle(
        _unreadCountMeta,
        unreadCount.isAcceptableOrUnknown(
          data['unread_count']!,
          _unreadCountMeta,
        ),
      );
    }
    if (data.containsKey('organization_id')) {
      context.handle(
        _organizationIdMeta,
        organizationId.isAcceptableOrUnknown(
          data['organization_id']!,
          _organizationIdMeta,
        ),
      );
    }
    if (data.containsKey('organization_name')) {
      context.handle(
        _organizationNameMeta,
        organizationName.isAcceptableOrUnknown(
          data['organization_name']!,
          _organizationNameMeta,
        ),
      );
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {id};
  @override
  Conversation map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return Conversation(
      id: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}id'],
      )!,
      type: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}type'],
      )!,
      title: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}title'],
      ),
      lastMessageAt: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}last_message_at'],
      ),
      unreadCount: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}unread_count'],
      )!,
      organizationId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}organization_id'],
      ),
      organizationName: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}organization_name'],
      ),
    );
  }

  @override
  $ConversationsTable createAlias(String alias) {
    return $ConversationsTable(attachedDatabase, alias);
  }
}

class Conversation extends DataClass implements Insertable<Conversation> {
  /// Locally generated UUID.
  final String id;

  /// 'direct' or 'group' — determines rendering and encryption strategy
  /// (pairwise Double Ratchet vs. Sender Keys).
  final String type;

  /// Display title — null for direct chats (derived from contact name),
  /// user-defined for groups.
  final String? title;

  /// Timestamp of the most recent message, used for sorting the chat list.
  final DateTime? lastMessageAt;

  /// Badge count — reset to 0 when the user opens the conversation.
  final int unreadCount;

  /// Business mode (Jay): set once when a group is created under an
  /// organization, or backfilled after fetching `GET /groups/{id}` the first
  /// time an existing business conversation is opened. Null = anonymous —
  /// cached locally rather than re-fetched per row so the chat list can show
  /// the archive badge without an API call per conversation (KB1/E05).
  final String? organizationId;

  /// Display name of the organization, cached alongside [organizationId] for
  /// the banner/badge — avoids a second lookup just to show a label.
  final String? organizationName;
  const Conversation({
    required this.id,
    required this.type,
    this.title,
    this.lastMessageAt,
    required this.unreadCount,
    this.organizationId,
    this.organizationName,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['id'] = Variable<String>(id);
    map['type'] = Variable<String>(type);
    if (!nullToAbsent || title != null) {
      map['title'] = Variable<String>(title);
    }
    if (!nullToAbsent || lastMessageAt != null) {
      map['last_message_at'] = Variable<DateTime>(lastMessageAt);
    }
    map['unread_count'] = Variable<int>(unreadCount);
    if (!nullToAbsent || organizationId != null) {
      map['organization_id'] = Variable<String>(organizationId);
    }
    if (!nullToAbsent || organizationName != null) {
      map['organization_name'] = Variable<String>(organizationName);
    }
    return map;
  }

  ConversationsCompanion toCompanion(bool nullToAbsent) {
    return ConversationsCompanion(
      id: Value(id),
      type: Value(type),
      title: title == null && nullToAbsent
          ? const Value.absent()
          : Value(title),
      lastMessageAt: lastMessageAt == null && nullToAbsent
          ? const Value.absent()
          : Value(lastMessageAt),
      unreadCount: Value(unreadCount),
      organizationId: organizationId == null && nullToAbsent
          ? const Value.absent()
          : Value(organizationId),
      organizationName: organizationName == null && nullToAbsent
          ? const Value.absent()
          : Value(organizationName),
    );
  }

  factory Conversation.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return Conversation(
      id: serializer.fromJson<String>(json['id']),
      type: serializer.fromJson<String>(json['type']),
      title: serializer.fromJson<String?>(json['title']),
      lastMessageAt: serializer.fromJson<DateTime?>(json['lastMessageAt']),
      unreadCount: serializer.fromJson<int>(json['unreadCount']),
      organizationId: serializer.fromJson<String?>(json['organizationId']),
      organizationName: serializer.fromJson<String?>(json['organizationName']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'id': serializer.toJson<String>(id),
      'type': serializer.toJson<String>(type),
      'title': serializer.toJson<String?>(title),
      'lastMessageAt': serializer.toJson<DateTime?>(lastMessageAt),
      'unreadCount': serializer.toJson<int>(unreadCount),
      'organizationId': serializer.toJson<String?>(organizationId),
      'organizationName': serializer.toJson<String?>(organizationName),
    };
  }

  Conversation copyWith({
    String? id,
    String? type,
    Value<String?> title = const Value.absent(),
    Value<DateTime?> lastMessageAt = const Value.absent(),
    int? unreadCount,
    Value<String?> organizationId = const Value.absent(),
    Value<String?> organizationName = const Value.absent(),
  }) => Conversation(
    id: id ?? this.id,
    type: type ?? this.type,
    title: title.present ? title.value : this.title,
    lastMessageAt: lastMessageAt.present
        ? lastMessageAt.value
        : this.lastMessageAt,
    unreadCount: unreadCount ?? this.unreadCount,
    organizationId: organizationId.present
        ? organizationId.value
        : this.organizationId,
    organizationName: organizationName.present
        ? organizationName.value
        : this.organizationName,
  );
  Conversation copyWithCompanion(ConversationsCompanion data) {
    return Conversation(
      id: data.id.present ? data.id.value : this.id,
      type: data.type.present ? data.type.value : this.type,
      title: data.title.present ? data.title.value : this.title,
      lastMessageAt: data.lastMessageAt.present
          ? data.lastMessageAt.value
          : this.lastMessageAt,
      unreadCount: data.unreadCount.present
          ? data.unreadCount.value
          : this.unreadCount,
      organizationId: data.organizationId.present
          ? data.organizationId.value
          : this.organizationId,
      organizationName: data.organizationName.present
          ? data.organizationName.value
          : this.organizationName,
    );
  }

  @override
  String toString() {
    return (StringBuffer('Conversation(')
          ..write('id: $id, ')
          ..write('type: $type, ')
          ..write('title: $title, ')
          ..write('lastMessageAt: $lastMessageAt, ')
          ..write('unreadCount: $unreadCount, ')
          ..write('organizationId: $organizationId, ')
          ..write('organizationName: $organizationName')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(
    id,
    type,
    title,
    lastMessageAt,
    unreadCount,
    organizationId,
    organizationName,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Conversation &&
          other.id == this.id &&
          other.type == this.type &&
          other.title == this.title &&
          other.lastMessageAt == this.lastMessageAt &&
          other.unreadCount == this.unreadCount &&
          other.organizationId == this.organizationId &&
          other.organizationName == this.organizationName);
}

class ConversationsCompanion extends UpdateCompanion<Conversation> {
  final Value<String> id;
  final Value<String> type;
  final Value<String?> title;
  final Value<DateTime?> lastMessageAt;
  final Value<int> unreadCount;
  final Value<String?> organizationId;
  final Value<String?> organizationName;
  final Value<int> rowid;
  const ConversationsCompanion({
    this.id = const Value.absent(),
    this.type = const Value.absent(),
    this.title = const Value.absent(),
    this.lastMessageAt = const Value.absent(),
    this.unreadCount = const Value.absent(),
    this.organizationId = const Value.absent(),
    this.organizationName = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  ConversationsCompanion.insert({
    required String id,
    required String type,
    this.title = const Value.absent(),
    this.lastMessageAt = const Value.absent(),
    this.unreadCount = const Value.absent(),
    this.organizationId = const Value.absent(),
    this.organizationName = const Value.absent(),
    this.rowid = const Value.absent(),
  }) : id = Value(id),
       type = Value(type);
  static Insertable<Conversation> custom({
    Expression<String>? id,
    Expression<String>? type,
    Expression<String>? title,
    Expression<DateTime>? lastMessageAt,
    Expression<int>? unreadCount,
    Expression<String>? organizationId,
    Expression<String>? organizationName,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (id != null) 'id': id,
      if (type != null) 'type': type,
      if (title != null) 'title': title,
      if (lastMessageAt != null) 'last_message_at': lastMessageAt,
      if (unreadCount != null) 'unread_count': unreadCount,
      if (organizationId != null) 'organization_id': organizationId,
      if (organizationName != null) 'organization_name': organizationName,
      if (rowid != null) 'rowid': rowid,
    });
  }

  ConversationsCompanion copyWith({
    Value<String>? id,
    Value<String>? type,
    Value<String?>? title,
    Value<DateTime?>? lastMessageAt,
    Value<int>? unreadCount,
    Value<String?>? organizationId,
    Value<String?>? organizationName,
    Value<int>? rowid,
  }) {
    return ConversationsCompanion(
      id: id ?? this.id,
      type: type ?? this.type,
      title: title ?? this.title,
      lastMessageAt: lastMessageAt ?? this.lastMessageAt,
      unreadCount: unreadCount ?? this.unreadCount,
      organizationId: organizationId ?? this.organizationId,
      organizationName: organizationName ?? this.organizationName,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (id.present) {
      map['id'] = Variable<String>(id.value);
    }
    if (type.present) {
      map['type'] = Variable<String>(type.value);
    }
    if (title.present) {
      map['title'] = Variable<String>(title.value);
    }
    if (lastMessageAt.present) {
      map['last_message_at'] = Variable<DateTime>(lastMessageAt.value);
    }
    if (unreadCount.present) {
      map['unread_count'] = Variable<int>(unreadCount.value);
    }
    if (organizationId.present) {
      map['organization_id'] = Variable<String>(organizationId.value);
    }
    if (organizationName.present) {
      map['organization_name'] = Variable<String>(organizationName.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('ConversationsCompanion(')
          ..write('id: $id, ')
          ..write('type: $type, ')
          ..write('title: $title, ')
          ..write('lastMessageAt: $lastMessageAt, ')
          ..write('unreadCount: $unreadCount, ')
          ..write('organizationId: $organizationId, ')
          ..write('organizationName: $organizationName, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $MessagesTable extends Messages with TableInfo<$MessagesTable, Message> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $MessagesTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _idMeta = const VerificationMeta('id');
  @override
  late final GeneratedColumn<String> id = GeneratedColumn<String>(
    'id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _conversationIdMeta = const VerificationMeta(
    'conversationId',
  );
  @override
  late final GeneratedColumn<String> conversationId = GeneratedColumn<String>(
    'conversation_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _senderIdMeta = const VerificationMeta(
    'senderId',
  );
  @override
  late final GeneratedColumn<String> senderId = GeneratedColumn<String>(
    'sender_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _bodyMeta = const VerificationMeta('body');
  @override
  late final GeneratedColumn<String> body = GeneratedColumn<String>(
    'body',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _typeMeta = const VerificationMeta('type');
  @override
  late final GeneratedColumn<String> type = GeneratedColumn<String>(
    'type',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant('text'),
  );
  static const VerificationMeta _attachmentPathMeta = const VerificationMeta(
    'attachmentPath',
  );
  @override
  late final GeneratedColumn<String> attachmentPath = GeneratedColumn<String>(
    'attachment_path',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _statusMeta = const VerificationMeta('status');
  @override
  late final GeneratedColumn<String> status = GeneratedColumn<String>(
    'status',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant('sent'),
  );
  static const VerificationMeta _createdAtMeta = const VerificationMeta(
    'createdAt',
  );
  @override
  late final GeneratedColumn<DateTime> createdAt = GeneratedColumn<DateTime>(
    'created_at',
    aliasedName,
    false,
    type: DriftSqlType.dateTime,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _receivedAtMeta = const VerificationMeta(
    'receivedAt',
  );
  @override
  late final GeneratedColumn<DateTime> receivedAt = GeneratedColumn<DateTime>(
    'received_at',
    aliasedName,
    true,
    type: DriftSqlType.dateTime,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _replyToIdMeta = const VerificationMeta(
    'replyToId',
  );
  @override
  late final GeneratedColumn<String> replyToId = GeneratedColumn<String>(
    'reply_to_id',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _replySenderIdMeta = const VerificationMeta(
    'replySenderId',
  );
  @override
  late final GeneratedColumn<String> replySenderId = GeneratedColumn<String>(
    'reply_sender_id',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _replyPreviewMeta = const VerificationMeta(
    'replyPreview',
  );
  @override
  late final GeneratedColumn<String> replyPreview = GeneratedColumn<String>(
    'reply_preview',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _forwardedMeta = const VerificationMeta(
    'forwarded',
  );
  @override
  late final GeneratedColumn<bool> forwarded = GeneratedColumn<bool>(
    'forwarded',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("forwarded" IN (0, 1))',
    ),
    defaultValue: const Constant(false),
  );
  static const VerificationMeta _deletedMeta = const VerificationMeta(
    'deleted',
  );
  @override
  late final GeneratedColumn<bool> deleted = GeneratedColumn<bool>(
    'deleted',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("deleted" IN (0, 1))',
    ),
    defaultValue: const Constant(false),
  );
  static const VerificationMeta _editedAtMeta = const VerificationMeta(
    'editedAt',
  );
  @override
  late final GeneratedColumn<DateTime> editedAt = GeneratedColumn<DateTime>(
    'edited_at',
    aliasedName,
    true,
    type: DriftSqlType.dateTime,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _actionsJsonMeta = const VerificationMeta(
    'actionsJson',
  );
  @override
  late final GeneratedColumn<String> actionsJson = GeneratedColumn<String>(
    'actions_json',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  @override
  List<GeneratedColumn> get $columns => [
    id,
    conversationId,
    senderId,
    body,
    type,
    attachmentPath,
    status,
    createdAt,
    receivedAt,
    replyToId,
    replySenderId,
    replyPreview,
    forwarded,
    deleted,
    editedAt,
    actionsJson,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'messages';
  @override
  VerificationContext validateIntegrity(
    Insertable<Message> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('id')) {
      context.handle(_idMeta, id.isAcceptableOrUnknown(data['id']!, _idMeta));
    } else if (isInserting) {
      context.missing(_idMeta);
    }
    if (data.containsKey('conversation_id')) {
      context.handle(
        _conversationIdMeta,
        conversationId.isAcceptableOrUnknown(
          data['conversation_id']!,
          _conversationIdMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_conversationIdMeta);
    }
    if (data.containsKey('sender_id')) {
      context.handle(
        _senderIdMeta,
        senderId.isAcceptableOrUnknown(data['sender_id']!, _senderIdMeta),
      );
    } else if (isInserting) {
      context.missing(_senderIdMeta);
    }
    if (data.containsKey('body')) {
      context.handle(
        _bodyMeta,
        body.isAcceptableOrUnknown(data['body']!, _bodyMeta),
      );
    }
    if (data.containsKey('type')) {
      context.handle(
        _typeMeta,
        type.isAcceptableOrUnknown(data['type']!, _typeMeta),
      );
    }
    if (data.containsKey('attachment_path')) {
      context.handle(
        _attachmentPathMeta,
        attachmentPath.isAcceptableOrUnknown(
          data['attachment_path']!,
          _attachmentPathMeta,
        ),
      );
    }
    if (data.containsKey('status')) {
      context.handle(
        _statusMeta,
        status.isAcceptableOrUnknown(data['status']!, _statusMeta),
      );
    }
    if (data.containsKey('created_at')) {
      context.handle(
        _createdAtMeta,
        createdAt.isAcceptableOrUnknown(data['created_at']!, _createdAtMeta),
      );
    } else if (isInserting) {
      context.missing(_createdAtMeta);
    }
    if (data.containsKey('received_at')) {
      context.handle(
        _receivedAtMeta,
        receivedAt.isAcceptableOrUnknown(data['received_at']!, _receivedAtMeta),
      );
    }
    if (data.containsKey('reply_to_id')) {
      context.handle(
        _replyToIdMeta,
        replyToId.isAcceptableOrUnknown(data['reply_to_id']!, _replyToIdMeta),
      );
    }
    if (data.containsKey('reply_sender_id')) {
      context.handle(
        _replySenderIdMeta,
        replySenderId.isAcceptableOrUnknown(
          data['reply_sender_id']!,
          _replySenderIdMeta,
        ),
      );
    }
    if (data.containsKey('reply_preview')) {
      context.handle(
        _replyPreviewMeta,
        replyPreview.isAcceptableOrUnknown(
          data['reply_preview']!,
          _replyPreviewMeta,
        ),
      );
    }
    if (data.containsKey('forwarded')) {
      context.handle(
        _forwardedMeta,
        forwarded.isAcceptableOrUnknown(data['forwarded']!, _forwardedMeta),
      );
    }
    if (data.containsKey('deleted')) {
      context.handle(
        _deletedMeta,
        deleted.isAcceptableOrUnknown(data['deleted']!, _deletedMeta),
      );
    }
    if (data.containsKey('edited_at')) {
      context.handle(
        _editedAtMeta,
        editedAt.isAcceptableOrUnknown(data['edited_at']!, _editedAtMeta),
      );
    }
    if (data.containsKey('actions_json')) {
      context.handle(
        _actionsJsonMeta,
        actionsJson.isAcceptableOrUnknown(
          data['actions_json']!,
          _actionsJsonMeta,
        ),
      );
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {id};
  @override
  Message map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return Message(
      id: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}id'],
      )!,
      conversationId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}conversation_id'],
      )!,
      senderId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}sender_id'],
      )!,
      body: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}body'],
      ),
      type: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}type'],
      )!,
      attachmentPath: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}attachment_path'],
      ),
      status: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}status'],
      )!,
      createdAt: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}created_at'],
      )!,
      receivedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}received_at'],
      ),
      replyToId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}reply_to_id'],
      ),
      replySenderId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}reply_sender_id'],
      ),
      replyPreview: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}reply_preview'],
      ),
      forwarded: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}forwarded'],
      )!,
      deleted: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}deleted'],
      )!,
      editedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}edited_at'],
      ),
      actionsJson: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}actions_json'],
      ),
    );
  }

  @override
  $MessagesTable createAlias(String alias) {
    return $MessagesTable(attachedDatabase, alias);
  }
}

class Message extends DataClass implements Insertable<Message> {
  /// Globally unique message ID (UUID, generated by sender).
  final String id;

  /// Foreign key to [Conversations.id].
  final String conversationId;

  /// Device ID of the sender (may be self for outgoing messages).
  final String senderId;

  /// Decrypted message body. Null for non-text message types
  /// (e.g. image-only, file attachment).
  final String? body;

  /// Message content type: 'text', 'image', 'file', 'audio', 'video'.
  /// Defaults to 'text'. Determines how the UI renders the message bubble.
  final String type;

  /// Local file path for downloaded/sent attachments. Null for text-only.
  final String? attachmentPath;

  /// Delivery status: 'sending', 'sent', 'delivered', 'read', 'failed'.
  /// Drives the check-mark indicator in the chat UI.
  final String status;

  /// When the message was created by the sender.
  final DateTime createdAt;

  /// When we received it locally — null for outgoing messages.
  final DateTime? receivedAt;

  /// Reply: id of the quoted message. The quote is a COPY ([replyPreview])
  /// because the receiver may never have had, or may have deleted, the
  /// original. Like in WhatsApp the sender controls the quote text.
  final String? replyToId;

  /// Device id of the quoted message's author (to label the quote).
  final String? replySenderId;

  /// Quoted text (max 140 chars) or the attachment file name.
  final String? replyPreview;

  /// True when the message was forwarded from another conversation.
  final bool forwarded;

  /// Tombstone of "deleted for everyone": body and attachment are wiped, the
  /// row stays so the chat shows "This message was deleted".
  final bool deleted;

  /// Sender's `createdAt` of the newest applied `type: edit`; null = never
  /// edited. Stored (not just a flag) because edits may arrive out of order:
  /// only an edit newer than this one is applied, so the last edit wins.
  final DateTime? editedAt;

  /// Buttons of a bot message: JSON list of `MessageButton`
  /// (`messaging/agent_payload.dart`), null for none. JSON in one column
  /// rather than a table: at most 8 tiny entries, always read and replaced
  /// as a whole (an edit swaps the full set).
  final String? actionsJson;
  const Message({
    required this.id,
    required this.conversationId,
    required this.senderId,
    this.body,
    required this.type,
    this.attachmentPath,
    required this.status,
    required this.createdAt,
    this.receivedAt,
    this.replyToId,
    this.replySenderId,
    this.replyPreview,
    required this.forwarded,
    required this.deleted,
    this.editedAt,
    this.actionsJson,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['id'] = Variable<String>(id);
    map['conversation_id'] = Variable<String>(conversationId);
    map['sender_id'] = Variable<String>(senderId);
    if (!nullToAbsent || body != null) {
      map['body'] = Variable<String>(body);
    }
    map['type'] = Variable<String>(type);
    if (!nullToAbsent || attachmentPath != null) {
      map['attachment_path'] = Variable<String>(attachmentPath);
    }
    map['status'] = Variable<String>(status);
    map['created_at'] = Variable<DateTime>(createdAt);
    if (!nullToAbsent || receivedAt != null) {
      map['received_at'] = Variable<DateTime>(receivedAt);
    }
    if (!nullToAbsent || replyToId != null) {
      map['reply_to_id'] = Variable<String>(replyToId);
    }
    if (!nullToAbsent || replySenderId != null) {
      map['reply_sender_id'] = Variable<String>(replySenderId);
    }
    if (!nullToAbsent || replyPreview != null) {
      map['reply_preview'] = Variable<String>(replyPreview);
    }
    map['forwarded'] = Variable<bool>(forwarded);
    map['deleted'] = Variable<bool>(deleted);
    if (!nullToAbsent || editedAt != null) {
      map['edited_at'] = Variable<DateTime>(editedAt);
    }
    if (!nullToAbsent || actionsJson != null) {
      map['actions_json'] = Variable<String>(actionsJson);
    }
    return map;
  }

  MessagesCompanion toCompanion(bool nullToAbsent) {
    return MessagesCompanion(
      id: Value(id),
      conversationId: Value(conversationId),
      senderId: Value(senderId),
      body: body == null && nullToAbsent ? const Value.absent() : Value(body),
      type: Value(type),
      attachmentPath: attachmentPath == null && nullToAbsent
          ? const Value.absent()
          : Value(attachmentPath),
      status: Value(status),
      createdAt: Value(createdAt),
      receivedAt: receivedAt == null && nullToAbsent
          ? const Value.absent()
          : Value(receivedAt),
      replyToId: replyToId == null && nullToAbsent
          ? const Value.absent()
          : Value(replyToId),
      replySenderId: replySenderId == null && nullToAbsent
          ? const Value.absent()
          : Value(replySenderId),
      replyPreview: replyPreview == null && nullToAbsent
          ? const Value.absent()
          : Value(replyPreview),
      forwarded: Value(forwarded),
      deleted: Value(deleted),
      editedAt: editedAt == null && nullToAbsent
          ? const Value.absent()
          : Value(editedAt),
      actionsJson: actionsJson == null && nullToAbsent
          ? const Value.absent()
          : Value(actionsJson),
    );
  }

  factory Message.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return Message(
      id: serializer.fromJson<String>(json['id']),
      conversationId: serializer.fromJson<String>(json['conversationId']),
      senderId: serializer.fromJson<String>(json['senderId']),
      body: serializer.fromJson<String?>(json['body']),
      type: serializer.fromJson<String>(json['type']),
      attachmentPath: serializer.fromJson<String?>(json['attachmentPath']),
      status: serializer.fromJson<String>(json['status']),
      createdAt: serializer.fromJson<DateTime>(json['createdAt']),
      receivedAt: serializer.fromJson<DateTime?>(json['receivedAt']),
      replyToId: serializer.fromJson<String?>(json['replyToId']),
      replySenderId: serializer.fromJson<String?>(json['replySenderId']),
      replyPreview: serializer.fromJson<String?>(json['replyPreview']),
      forwarded: serializer.fromJson<bool>(json['forwarded']),
      deleted: serializer.fromJson<bool>(json['deleted']),
      editedAt: serializer.fromJson<DateTime?>(json['editedAt']),
      actionsJson: serializer.fromJson<String?>(json['actionsJson']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'id': serializer.toJson<String>(id),
      'conversationId': serializer.toJson<String>(conversationId),
      'senderId': serializer.toJson<String>(senderId),
      'body': serializer.toJson<String?>(body),
      'type': serializer.toJson<String>(type),
      'attachmentPath': serializer.toJson<String?>(attachmentPath),
      'status': serializer.toJson<String>(status),
      'createdAt': serializer.toJson<DateTime>(createdAt),
      'receivedAt': serializer.toJson<DateTime?>(receivedAt),
      'replyToId': serializer.toJson<String?>(replyToId),
      'replySenderId': serializer.toJson<String?>(replySenderId),
      'replyPreview': serializer.toJson<String?>(replyPreview),
      'forwarded': serializer.toJson<bool>(forwarded),
      'deleted': serializer.toJson<bool>(deleted),
      'editedAt': serializer.toJson<DateTime?>(editedAt),
      'actionsJson': serializer.toJson<String?>(actionsJson),
    };
  }

  Message copyWith({
    String? id,
    String? conversationId,
    String? senderId,
    Value<String?> body = const Value.absent(),
    String? type,
    Value<String?> attachmentPath = const Value.absent(),
    String? status,
    DateTime? createdAt,
    Value<DateTime?> receivedAt = const Value.absent(),
    Value<String?> replyToId = const Value.absent(),
    Value<String?> replySenderId = const Value.absent(),
    Value<String?> replyPreview = const Value.absent(),
    bool? forwarded,
    bool? deleted,
    Value<DateTime?> editedAt = const Value.absent(),
    Value<String?> actionsJson = const Value.absent(),
  }) => Message(
    id: id ?? this.id,
    conversationId: conversationId ?? this.conversationId,
    senderId: senderId ?? this.senderId,
    body: body.present ? body.value : this.body,
    type: type ?? this.type,
    attachmentPath: attachmentPath.present
        ? attachmentPath.value
        : this.attachmentPath,
    status: status ?? this.status,
    createdAt: createdAt ?? this.createdAt,
    receivedAt: receivedAt.present ? receivedAt.value : this.receivedAt,
    replyToId: replyToId.present ? replyToId.value : this.replyToId,
    replySenderId: replySenderId.present
        ? replySenderId.value
        : this.replySenderId,
    replyPreview: replyPreview.present ? replyPreview.value : this.replyPreview,
    forwarded: forwarded ?? this.forwarded,
    deleted: deleted ?? this.deleted,
    editedAt: editedAt.present ? editedAt.value : this.editedAt,
    actionsJson: actionsJson.present ? actionsJson.value : this.actionsJson,
  );
  Message copyWithCompanion(MessagesCompanion data) {
    return Message(
      id: data.id.present ? data.id.value : this.id,
      conversationId: data.conversationId.present
          ? data.conversationId.value
          : this.conversationId,
      senderId: data.senderId.present ? data.senderId.value : this.senderId,
      body: data.body.present ? data.body.value : this.body,
      type: data.type.present ? data.type.value : this.type,
      attachmentPath: data.attachmentPath.present
          ? data.attachmentPath.value
          : this.attachmentPath,
      status: data.status.present ? data.status.value : this.status,
      createdAt: data.createdAt.present ? data.createdAt.value : this.createdAt,
      receivedAt: data.receivedAt.present
          ? data.receivedAt.value
          : this.receivedAt,
      replyToId: data.replyToId.present ? data.replyToId.value : this.replyToId,
      replySenderId: data.replySenderId.present
          ? data.replySenderId.value
          : this.replySenderId,
      replyPreview: data.replyPreview.present
          ? data.replyPreview.value
          : this.replyPreview,
      forwarded: data.forwarded.present ? data.forwarded.value : this.forwarded,
      deleted: data.deleted.present ? data.deleted.value : this.deleted,
      editedAt: data.editedAt.present ? data.editedAt.value : this.editedAt,
      actionsJson: data.actionsJson.present
          ? data.actionsJson.value
          : this.actionsJson,
    );
  }

  @override
  String toString() {
    return (StringBuffer('Message(')
          ..write('id: $id, ')
          ..write('conversationId: $conversationId, ')
          ..write('senderId: $senderId, ')
          ..write('body: $body, ')
          ..write('type: $type, ')
          ..write('attachmentPath: $attachmentPath, ')
          ..write('status: $status, ')
          ..write('createdAt: $createdAt, ')
          ..write('receivedAt: $receivedAt, ')
          ..write('replyToId: $replyToId, ')
          ..write('replySenderId: $replySenderId, ')
          ..write('replyPreview: $replyPreview, ')
          ..write('forwarded: $forwarded, ')
          ..write('deleted: $deleted, ')
          ..write('editedAt: $editedAt, ')
          ..write('actionsJson: $actionsJson')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(
    id,
    conversationId,
    senderId,
    body,
    type,
    attachmentPath,
    status,
    createdAt,
    receivedAt,
    replyToId,
    replySenderId,
    replyPreview,
    forwarded,
    deleted,
    editedAt,
    actionsJson,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Message &&
          other.id == this.id &&
          other.conversationId == this.conversationId &&
          other.senderId == this.senderId &&
          other.body == this.body &&
          other.type == this.type &&
          other.attachmentPath == this.attachmentPath &&
          other.status == this.status &&
          other.createdAt == this.createdAt &&
          other.receivedAt == this.receivedAt &&
          other.replyToId == this.replyToId &&
          other.replySenderId == this.replySenderId &&
          other.replyPreview == this.replyPreview &&
          other.forwarded == this.forwarded &&
          other.deleted == this.deleted &&
          other.editedAt == this.editedAt &&
          other.actionsJson == this.actionsJson);
}

class MessagesCompanion extends UpdateCompanion<Message> {
  final Value<String> id;
  final Value<String> conversationId;
  final Value<String> senderId;
  final Value<String?> body;
  final Value<String> type;
  final Value<String?> attachmentPath;
  final Value<String> status;
  final Value<DateTime> createdAt;
  final Value<DateTime?> receivedAt;
  final Value<String?> replyToId;
  final Value<String?> replySenderId;
  final Value<String?> replyPreview;
  final Value<bool> forwarded;
  final Value<bool> deleted;
  final Value<DateTime?> editedAt;
  final Value<String?> actionsJson;
  final Value<int> rowid;
  const MessagesCompanion({
    this.id = const Value.absent(),
    this.conversationId = const Value.absent(),
    this.senderId = const Value.absent(),
    this.body = const Value.absent(),
    this.type = const Value.absent(),
    this.attachmentPath = const Value.absent(),
    this.status = const Value.absent(),
    this.createdAt = const Value.absent(),
    this.receivedAt = const Value.absent(),
    this.replyToId = const Value.absent(),
    this.replySenderId = const Value.absent(),
    this.replyPreview = const Value.absent(),
    this.forwarded = const Value.absent(),
    this.deleted = const Value.absent(),
    this.editedAt = const Value.absent(),
    this.actionsJson = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  MessagesCompanion.insert({
    required String id,
    required String conversationId,
    required String senderId,
    this.body = const Value.absent(),
    this.type = const Value.absent(),
    this.attachmentPath = const Value.absent(),
    this.status = const Value.absent(),
    required DateTime createdAt,
    this.receivedAt = const Value.absent(),
    this.replyToId = const Value.absent(),
    this.replySenderId = const Value.absent(),
    this.replyPreview = const Value.absent(),
    this.forwarded = const Value.absent(),
    this.deleted = const Value.absent(),
    this.editedAt = const Value.absent(),
    this.actionsJson = const Value.absent(),
    this.rowid = const Value.absent(),
  }) : id = Value(id),
       conversationId = Value(conversationId),
       senderId = Value(senderId),
       createdAt = Value(createdAt);
  static Insertable<Message> custom({
    Expression<String>? id,
    Expression<String>? conversationId,
    Expression<String>? senderId,
    Expression<String>? body,
    Expression<String>? type,
    Expression<String>? attachmentPath,
    Expression<String>? status,
    Expression<DateTime>? createdAt,
    Expression<DateTime>? receivedAt,
    Expression<String>? replyToId,
    Expression<String>? replySenderId,
    Expression<String>? replyPreview,
    Expression<bool>? forwarded,
    Expression<bool>? deleted,
    Expression<DateTime>? editedAt,
    Expression<String>? actionsJson,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (id != null) 'id': id,
      if (conversationId != null) 'conversation_id': conversationId,
      if (senderId != null) 'sender_id': senderId,
      if (body != null) 'body': body,
      if (type != null) 'type': type,
      if (attachmentPath != null) 'attachment_path': attachmentPath,
      if (status != null) 'status': status,
      if (createdAt != null) 'created_at': createdAt,
      if (receivedAt != null) 'received_at': receivedAt,
      if (replyToId != null) 'reply_to_id': replyToId,
      if (replySenderId != null) 'reply_sender_id': replySenderId,
      if (replyPreview != null) 'reply_preview': replyPreview,
      if (forwarded != null) 'forwarded': forwarded,
      if (deleted != null) 'deleted': deleted,
      if (editedAt != null) 'edited_at': editedAt,
      if (actionsJson != null) 'actions_json': actionsJson,
      if (rowid != null) 'rowid': rowid,
    });
  }

  MessagesCompanion copyWith({
    Value<String>? id,
    Value<String>? conversationId,
    Value<String>? senderId,
    Value<String?>? body,
    Value<String>? type,
    Value<String?>? attachmentPath,
    Value<String>? status,
    Value<DateTime>? createdAt,
    Value<DateTime?>? receivedAt,
    Value<String?>? replyToId,
    Value<String?>? replySenderId,
    Value<String?>? replyPreview,
    Value<bool>? forwarded,
    Value<bool>? deleted,
    Value<DateTime?>? editedAt,
    Value<String?>? actionsJson,
    Value<int>? rowid,
  }) {
    return MessagesCompanion(
      id: id ?? this.id,
      conversationId: conversationId ?? this.conversationId,
      senderId: senderId ?? this.senderId,
      body: body ?? this.body,
      type: type ?? this.type,
      attachmentPath: attachmentPath ?? this.attachmentPath,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
      receivedAt: receivedAt ?? this.receivedAt,
      replyToId: replyToId ?? this.replyToId,
      replySenderId: replySenderId ?? this.replySenderId,
      replyPreview: replyPreview ?? this.replyPreview,
      forwarded: forwarded ?? this.forwarded,
      deleted: deleted ?? this.deleted,
      editedAt: editedAt ?? this.editedAt,
      actionsJson: actionsJson ?? this.actionsJson,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (id.present) {
      map['id'] = Variable<String>(id.value);
    }
    if (conversationId.present) {
      map['conversation_id'] = Variable<String>(conversationId.value);
    }
    if (senderId.present) {
      map['sender_id'] = Variable<String>(senderId.value);
    }
    if (body.present) {
      map['body'] = Variable<String>(body.value);
    }
    if (type.present) {
      map['type'] = Variable<String>(type.value);
    }
    if (attachmentPath.present) {
      map['attachment_path'] = Variable<String>(attachmentPath.value);
    }
    if (status.present) {
      map['status'] = Variable<String>(status.value);
    }
    if (createdAt.present) {
      map['created_at'] = Variable<DateTime>(createdAt.value);
    }
    if (receivedAt.present) {
      map['received_at'] = Variable<DateTime>(receivedAt.value);
    }
    if (replyToId.present) {
      map['reply_to_id'] = Variable<String>(replyToId.value);
    }
    if (replySenderId.present) {
      map['reply_sender_id'] = Variable<String>(replySenderId.value);
    }
    if (replyPreview.present) {
      map['reply_preview'] = Variable<String>(replyPreview.value);
    }
    if (forwarded.present) {
      map['forwarded'] = Variable<bool>(forwarded.value);
    }
    if (deleted.present) {
      map['deleted'] = Variable<bool>(deleted.value);
    }
    if (editedAt.present) {
      map['edited_at'] = Variable<DateTime>(editedAt.value);
    }
    if (actionsJson.present) {
      map['actions_json'] = Variable<String>(actionsJson.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('MessagesCompanion(')
          ..write('id: $id, ')
          ..write('conversationId: $conversationId, ')
          ..write('senderId: $senderId, ')
          ..write('body: $body, ')
          ..write('type: $type, ')
          ..write('attachmentPath: $attachmentPath, ')
          ..write('status: $status, ')
          ..write('createdAt: $createdAt, ')
          ..write('receivedAt: $receivedAt, ')
          ..write('replyToId: $replyToId, ')
          ..write('replySenderId: $replySenderId, ')
          ..write('replyPreview: $replyPreview, ')
          ..write('forwarded: $forwarded, ')
          ..write('deleted: $deleted, ')
          ..write('editedAt: $editedAt, ')
          ..write('actionsJson: $actionsJson, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $SignalSessionsTable extends SignalSessions
    with TableInfo<$SignalSessionsTable, SignalSession> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $SignalSessionsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _addressMeta = const VerificationMeta(
    'address',
  );
  @override
  late final GeneratedColumn<String> address = GeneratedColumn<String>(
    'address',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _sessionDataMeta = const VerificationMeta(
    'sessionData',
  );
  @override
  late final GeneratedColumn<Uint8List> sessionData =
      GeneratedColumn<Uint8List>(
        'session_data',
        aliasedName,
        false,
        type: DriftSqlType.blob,
        requiredDuringInsert: true,
      );
  @override
  List<GeneratedColumn> get $columns => [address, sessionData];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'signal_sessions';
  @override
  VerificationContext validateIntegrity(
    Insertable<SignalSession> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('address')) {
      context.handle(
        _addressMeta,
        address.isAcceptableOrUnknown(data['address']!, _addressMeta),
      );
    } else if (isInserting) {
      context.missing(_addressMeta);
    }
    if (data.containsKey('session_data')) {
      context.handle(
        _sessionDataMeta,
        sessionData.isAcceptableOrUnknown(
          data['session_data']!,
          _sessionDataMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_sessionDataMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {address};
  @override
  SignalSession map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return SignalSession(
      address: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}address'],
      )!,
      sessionData: attachedDatabase.typeMapping.read(
        DriftSqlType.blob,
        data['${effectivePrefix}session_data'],
      )!,
    );
  }

  @override
  $SignalSessionsTable createAlias(String alias) {
    return $SignalSessionsTable(attachedDatabase, alias);
  }
}

class SignalSession extends DataClass implements Insertable<SignalSession> {
  /// Signal Protocol address string (typically "deviceId.deviceIndex").
  final String address;

  /// Serialized session state from libsignal.
  final Uint8List sessionData;
  const SignalSession({required this.address, required this.sessionData});
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['address'] = Variable<String>(address);
    map['session_data'] = Variable<Uint8List>(sessionData);
    return map;
  }

  SignalSessionsCompanion toCompanion(bool nullToAbsent) {
    return SignalSessionsCompanion(
      address: Value(address),
      sessionData: Value(sessionData),
    );
  }

  factory SignalSession.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return SignalSession(
      address: serializer.fromJson<String>(json['address']),
      sessionData: serializer.fromJson<Uint8List>(json['sessionData']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'address': serializer.toJson<String>(address),
      'sessionData': serializer.toJson<Uint8List>(sessionData),
    };
  }

  SignalSession copyWith({String? address, Uint8List? sessionData}) =>
      SignalSession(
        address: address ?? this.address,
        sessionData: sessionData ?? this.sessionData,
      );
  SignalSession copyWithCompanion(SignalSessionsCompanion data) {
    return SignalSession(
      address: data.address.present ? data.address.value : this.address,
      sessionData: data.sessionData.present
          ? data.sessionData.value
          : this.sessionData,
    );
  }

  @override
  String toString() {
    return (StringBuffer('SignalSession(')
          ..write('address: $address, ')
          ..write('sessionData: $sessionData')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode =>
      Object.hash(address, $driftBlobEquality.hash(sessionData));
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SignalSession &&
          other.address == this.address &&
          $driftBlobEquality.equals(other.sessionData, this.sessionData));
}

class SignalSessionsCompanion extends UpdateCompanion<SignalSession> {
  final Value<String> address;
  final Value<Uint8List> sessionData;
  final Value<int> rowid;
  const SignalSessionsCompanion({
    this.address = const Value.absent(),
    this.sessionData = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  SignalSessionsCompanion.insert({
    required String address,
    required Uint8List sessionData,
    this.rowid = const Value.absent(),
  }) : address = Value(address),
       sessionData = Value(sessionData);
  static Insertable<SignalSession> custom({
    Expression<String>? address,
    Expression<Uint8List>? sessionData,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (address != null) 'address': address,
      if (sessionData != null) 'session_data': sessionData,
      if (rowid != null) 'rowid': rowid,
    });
  }

  SignalSessionsCompanion copyWith({
    Value<String>? address,
    Value<Uint8List>? sessionData,
    Value<int>? rowid,
  }) {
    return SignalSessionsCompanion(
      address: address ?? this.address,
      sessionData: sessionData ?? this.sessionData,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (address.present) {
      map['address'] = Variable<String>(address.value);
    }
    if (sessionData.present) {
      map['session_data'] = Variable<Uint8List>(sessionData.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('SignalSessionsCompanion(')
          ..write('address: $address, ')
          ..write('sessionData: $sessionData, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $BackupStateTable extends BackupState
    with TableInfo<$BackupStateTable, BackupStateData> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $BackupStateTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _keyMeta = const VerificationMeta('key');
  @override
  late final GeneratedColumn<String> key = GeneratedColumn<String>(
    'key',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _valueMeta = const VerificationMeta('value');
  @override
  late final GeneratedColumn<String> value = GeneratedColumn<String>(
    'value',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [key, value];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'backup_state';
  @override
  VerificationContext validateIntegrity(
    Insertable<BackupStateData> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('key')) {
      context.handle(
        _keyMeta,
        key.isAcceptableOrUnknown(data['key']!, _keyMeta),
      );
    } else if (isInserting) {
      context.missing(_keyMeta);
    }
    if (data.containsKey('value')) {
      context.handle(
        _valueMeta,
        value.isAcceptableOrUnknown(data['value']!, _valueMeta),
      );
    } else if (isInserting) {
      context.missing(_valueMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {key};
  @override
  BackupStateData map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return BackupStateData(
      key: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}key'],
      )!,
      value: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}value'],
      )!,
    );
  }

  @override
  $BackupStateTable createAlias(String alias) {
    return $BackupStateTable(attachedDatabase, alias);
  }
}

class BackupStateData extends DataClass implements Insertable<BackupStateData> {
  final String key;
  final String value;
  const BackupStateData({required this.key, required this.value});
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['key'] = Variable<String>(key);
    map['value'] = Variable<String>(value);
    return map;
  }

  BackupStateCompanion toCompanion(bool nullToAbsent) {
    return BackupStateCompanion(key: Value(key), value: Value(value));
  }

  factory BackupStateData.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return BackupStateData(
      key: serializer.fromJson<String>(json['key']),
      value: serializer.fromJson<String>(json['value']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'key': serializer.toJson<String>(key),
      'value': serializer.toJson<String>(value),
    };
  }

  BackupStateData copyWith({String? key, String? value}) =>
      BackupStateData(key: key ?? this.key, value: value ?? this.value);
  BackupStateData copyWithCompanion(BackupStateCompanion data) {
    return BackupStateData(
      key: data.key.present ? data.key.value : this.key,
      value: data.value.present ? data.value.value : this.value,
    );
  }

  @override
  String toString() {
    return (StringBuffer('BackupStateData(')
          ..write('key: $key, ')
          ..write('value: $value')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(key, value);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BackupStateData &&
          other.key == this.key &&
          other.value == this.value);
}

class BackupStateCompanion extends UpdateCompanion<BackupStateData> {
  final Value<String> key;
  final Value<String> value;
  final Value<int> rowid;
  const BackupStateCompanion({
    this.key = const Value.absent(),
    this.value = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  BackupStateCompanion.insert({
    required String key,
    required String value,
    this.rowid = const Value.absent(),
  }) : key = Value(key),
       value = Value(value);
  static Insertable<BackupStateData> custom({
    Expression<String>? key,
    Expression<String>? value,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (key != null) 'key': key,
      if (value != null) 'value': value,
      if (rowid != null) 'rowid': rowid,
    });
  }

  BackupStateCompanion copyWith({
    Value<String>? key,
    Value<String>? value,
    Value<int>? rowid,
  }) {
    return BackupStateCompanion(
      key: key ?? this.key,
      value: value ?? this.value,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (key.present) {
      map['key'] = Variable<String>(key.value);
    }
    if (value.present) {
      map['value'] = Variable<String>(value.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('BackupStateCompanion(')
          ..write('key: $key, ')
          ..write('value: $value, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $ChannelsTable extends Channels with TableInfo<$ChannelsTable, Channel> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $ChannelsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _channelIdMeta = const VerificationMeta(
    'channelId',
  );
  @override
  late final GeneratedColumn<String> channelId = GeneratedColumn<String>(
    'channel_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _handleMeta = const VerificationMeta('handle');
  @override
  late final GeneratedColumn<String> handle = GeneratedColumn<String>(
    'handle',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _nameMeta = const VerificationMeta('name');
  @override
  late final GeneratedColumn<String> name = GeneratedColumn<String>(
    'name',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _descriptionMeta = const VerificationMeta(
    'description',
  );
  @override
  late final GeneratedColumn<String> description = GeneratedColumn<String>(
    'description',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant(''),
  );
  static const VerificationMeta _followerCountMeta = const VerificationMeta(
    'followerCount',
  );
  @override
  late final GeneratedColumn<int> followerCount = GeneratedColumn<int>(
    'follower_count',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: false,
    defaultValue: const Constant(0),
  );
  static const VerificationMeta _roleMeta = const VerificationMeta('role');
  @override
  late final GeneratedColumn<String> role = GeneratedColumn<String>(
    'role',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _isFollowingMeta = const VerificationMeta(
    'isFollowing',
  );
  @override
  late final GeneratedColumn<bool> isFollowing = GeneratedColumn<bool>(
    'is_following',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("is_following" IN (0, 1))',
    ),
    defaultValue: const Constant(true),
  );
  static const VerificationMeta _unreadCountMeta = const VerificationMeta(
    'unreadCount',
  );
  @override
  late final GeneratedColumn<int> unreadCount = GeneratedColumn<int>(
    'unread_count',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: false,
    defaultValue: const Constant(0),
  );
  static const VerificationMeta _statusMeta = const VerificationMeta('status');
  @override
  late final GeneratedColumn<String> status = GeneratedColumn<String>(
    'status',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant('active'),
  );
  static const VerificationMeta _suspendedUntilMeta = const VerificationMeta(
    'suspendedUntil',
  );
  @override
  late final GeneratedColumn<DateTime> suspendedUntil =
      GeneratedColumn<DateTime>(
        'suspended_until',
        aliasedName,
        true,
        type: DriftSqlType.dateTime,
        requiredDuringInsert: false,
      );
  @override
  List<GeneratedColumn> get $columns => [
    channelId,
    handle,
    name,
    description,
    followerCount,
    role,
    isFollowing,
    unreadCount,
    status,
    suspendedUntil,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'channels';
  @override
  VerificationContext validateIntegrity(
    Insertable<Channel> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('channel_id')) {
      context.handle(
        _channelIdMeta,
        channelId.isAcceptableOrUnknown(data['channel_id']!, _channelIdMeta),
      );
    } else if (isInserting) {
      context.missing(_channelIdMeta);
    }
    if (data.containsKey('handle')) {
      context.handle(
        _handleMeta,
        handle.isAcceptableOrUnknown(data['handle']!, _handleMeta),
      );
    } else if (isInserting) {
      context.missing(_handleMeta);
    }
    if (data.containsKey('name')) {
      context.handle(
        _nameMeta,
        name.isAcceptableOrUnknown(data['name']!, _nameMeta),
      );
    } else if (isInserting) {
      context.missing(_nameMeta);
    }
    if (data.containsKey('description')) {
      context.handle(
        _descriptionMeta,
        description.isAcceptableOrUnknown(
          data['description']!,
          _descriptionMeta,
        ),
      );
    }
    if (data.containsKey('follower_count')) {
      context.handle(
        _followerCountMeta,
        followerCount.isAcceptableOrUnknown(
          data['follower_count']!,
          _followerCountMeta,
        ),
      );
    }
    if (data.containsKey('role')) {
      context.handle(
        _roleMeta,
        role.isAcceptableOrUnknown(data['role']!, _roleMeta),
      );
    }
    if (data.containsKey('is_following')) {
      context.handle(
        _isFollowingMeta,
        isFollowing.isAcceptableOrUnknown(
          data['is_following']!,
          _isFollowingMeta,
        ),
      );
    }
    if (data.containsKey('unread_count')) {
      context.handle(
        _unreadCountMeta,
        unreadCount.isAcceptableOrUnknown(
          data['unread_count']!,
          _unreadCountMeta,
        ),
      );
    }
    if (data.containsKey('status')) {
      context.handle(
        _statusMeta,
        status.isAcceptableOrUnknown(data['status']!, _statusMeta),
      );
    }
    if (data.containsKey('suspended_until')) {
      context.handle(
        _suspendedUntilMeta,
        suspendedUntil.isAcceptableOrUnknown(
          data['suspended_until']!,
          _suspendedUntilMeta,
        ),
      );
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {channelId};
  @override
  Channel map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return Channel(
      channelId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}channel_id'],
      )!,
      handle: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}handle'],
      )!,
      name: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}name'],
      )!,
      description: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}description'],
      )!,
      followerCount: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}follower_count'],
      )!,
      role: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}role'],
      ),
      isFollowing: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}is_following'],
      )!,
      unreadCount: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}unread_count'],
      )!,
      status: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}status'],
      )!,
      suspendedUntil: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}suspended_until'],
      ),
    );
  }

  @override
  $ChannelsTable createAlias(String alias) {
    return $ChannelsTable(attachedDatabase, alias);
  }
}

class Channel extends DataClass implements Insertable<Channel> {
  final String channelId;

  /// Public discovery handle (CH-XXXX-XXXX) used in links and QR codes.
  final String handle;
  final String name;
  final String description;

  /// Aggregate only — the server never reveals who the followers are.
  final int followerCount;

  /// 'owner' / 'admin' / 'publisher' when this device may publish, null for
  /// a follower.
  final String? role;

  /// An owner/admin may stop following yet still has to see the channel in
  /// order to manage it, so "listed" and "following" are separate facts.
  final bool isFollowing;
  final int unreadCount;

  /// 'active' | 'suspended' (operator moderation). Stored, not only held in
  /// memory, so a suspended feed shows its state also offline / after a
  /// restart instead of a stale "no posts".
  final String status;

  /// UTC end of a suspension; null when active or unknown (a 403
  /// `channel_suspended` carries no date).
  final DateTime? suspendedUntil;
  const Channel({
    required this.channelId,
    required this.handle,
    required this.name,
    required this.description,
    required this.followerCount,
    this.role,
    required this.isFollowing,
    required this.unreadCount,
    required this.status,
    this.suspendedUntil,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['channel_id'] = Variable<String>(channelId);
    map['handle'] = Variable<String>(handle);
    map['name'] = Variable<String>(name);
    map['description'] = Variable<String>(description);
    map['follower_count'] = Variable<int>(followerCount);
    if (!nullToAbsent || role != null) {
      map['role'] = Variable<String>(role);
    }
    map['is_following'] = Variable<bool>(isFollowing);
    map['unread_count'] = Variable<int>(unreadCount);
    map['status'] = Variable<String>(status);
    if (!nullToAbsent || suspendedUntil != null) {
      map['suspended_until'] = Variable<DateTime>(suspendedUntil);
    }
    return map;
  }

  ChannelsCompanion toCompanion(bool nullToAbsent) {
    return ChannelsCompanion(
      channelId: Value(channelId),
      handle: Value(handle),
      name: Value(name),
      description: Value(description),
      followerCount: Value(followerCount),
      role: role == null && nullToAbsent ? const Value.absent() : Value(role),
      isFollowing: Value(isFollowing),
      unreadCount: Value(unreadCount),
      status: Value(status),
      suspendedUntil: suspendedUntil == null && nullToAbsent
          ? const Value.absent()
          : Value(suspendedUntil),
    );
  }

  factory Channel.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return Channel(
      channelId: serializer.fromJson<String>(json['channelId']),
      handle: serializer.fromJson<String>(json['handle']),
      name: serializer.fromJson<String>(json['name']),
      description: serializer.fromJson<String>(json['description']),
      followerCount: serializer.fromJson<int>(json['followerCount']),
      role: serializer.fromJson<String?>(json['role']),
      isFollowing: serializer.fromJson<bool>(json['isFollowing']),
      unreadCount: serializer.fromJson<int>(json['unreadCount']),
      status: serializer.fromJson<String>(json['status']),
      suspendedUntil: serializer.fromJson<DateTime?>(json['suspendedUntil']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'channelId': serializer.toJson<String>(channelId),
      'handle': serializer.toJson<String>(handle),
      'name': serializer.toJson<String>(name),
      'description': serializer.toJson<String>(description),
      'followerCount': serializer.toJson<int>(followerCount),
      'role': serializer.toJson<String?>(role),
      'isFollowing': serializer.toJson<bool>(isFollowing),
      'unreadCount': serializer.toJson<int>(unreadCount),
      'status': serializer.toJson<String>(status),
      'suspendedUntil': serializer.toJson<DateTime?>(suspendedUntil),
    };
  }

  Channel copyWith({
    String? channelId,
    String? handle,
    String? name,
    String? description,
    int? followerCount,
    Value<String?> role = const Value.absent(),
    bool? isFollowing,
    int? unreadCount,
    String? status,
    Value<DateTime?> suspendedUntil = const Value.absent(),
  }) => Channel(
    channelId: channelId ?? this.channelId,
    handle: handle ?? this.handle,
    name: name ?? this.name,
    description: description ?? this.description,
    followerCount: followerCount ?? this.followerCount,
    role: role.present ? role.value : this.role,
    isFollowing: isFollowing ?? this.isFollowing,
    unreadCount: unreadCount ?? this.unreadCount,
    status: status ?? this.status,
    suspendedUntil: suspendedUntil.present
        ? suspendedUntil.value
        : this.suspendedUntil,
  );
  Channel copyWithCompanion(ChannelsCompanion data) {
    return Channel(
      channelId: data.channelId.present ? data.channelId.value : this.channelId,
      handle: data.handle.present ? data.handle.value : this.handle,
      name: data.name.present ? data.name.value : this.name,
      description: data.description.present
          ? data.description.value
          : this.description,
      followerCount: data.followerCount.present
          ? data.followerCount.value
          : this.followerCount,
      role: data.role.present ? data.role.value : this.role,
      isFollowing: data.isFollowing.present
          ? data.isFollowing.value
          : this.isFollowing,
      unreadCount: data.unreadCount.present
          ? data.unreadCount.value
          : this.unreadCount,
      status: data.status.present ? data.status.value : this.status,
      suspendedUntil: data.suspendedUntil.present
          ? data.suspendedUntil.value
          : this.suspendedUntil,
    );
  }

  @override
  String toString() {
    return (StringBuffer('Channel(')
          ..write('channelId: $channelId, ')
          ..write('handle: $handle, ')
          ..write('name: $name, ')
          ..write('description: $description, ')
          ..write('followerCount: $followerCount, ')
          ..write('role: $role, ')
          ..write('isFollowing: $isFollowing, ')
          ..write('unreadCount: $unreadCount, ')
          ..write('status: $status, ')
          ..write('suspendedUntil: $suspendedUntil')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(
    channelId,
    handle,
    name,
    description,
    followerCount,
    role,
    isFollowing,
    unreadCount,
    status,
    suspendedUntil,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Channel &&
          other.channelId == this.channelId &&
          other.handle == this.handle &&
          other.name == this.name &&
          other.description == this.description &&
          other.followerCount == this.followerCount &&
          other.role == this.role &&
          other.isFollowing == this.isFollowing &&
          other.unreadCount == this.unreadCount &&
          other.status == this.status &&
          other.suspendedUntil == this.suspendedUntil);
}

class ChannelsCompanion extends UpdateCompanion<Channel> {
  final Value<String> channelId;
  final Value<String> handle;
  final Value<String> name;
  final Value<String> description;
  final Value<int> followerCount;
  final Value<String?> role;
  final Value<bool> isFollowing;
  final Value<int> unreadCount;
  final Value<String> status;
  final Value<DateTime?> suspendedUntil;
  final Value<int> rowid;
  const ChannelsCompanion({
    this.channelId = const Value.absent(),
    this.handle = const Value.absent(),
    this.name = const Value.absent(),
    this.description = const Value.absent(),
    this.followerCount = const Value.absent(),
    this.role = const Value.absent(),
    this.isFollowing = const Value.absent(),
    this.unreadCount = const Value.absent(),
    this.status = const Value.absent(),
    this.suspendedUntil = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  ChannelsCompanion.insert({
    required String channelId,
    required String handle,
    required String name,
    this.description = const Value.absent(),
    this.followerCount = const Value.absent(),
    this.role = const Value.absent(),
    this.isFollowing = const Value.absent(),
    this.unreadCount = const Value.absent(),
    this.status = const Value.absent(),
    this.suspendedUntil = const Value.absent(),
    this.rowid = const Value.absent(),
  }) : channelId = Value(channelId),
       handle = Value(handle),
       name = Value(name);
  static Insertable<Channel> custom({
    Expression<String>? channelId,
    Expression<String>? handle,
    Expression<String>? name,
    Expression<String>? description,
    Expression<int>? followerCount,
    Expression<String>? role,
    Expression<bool>? isFollowing,
    Expression<int>? unreadCount,
    Expression<String>? status,
    Expression<DateTime>? suspendedUntil,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (channelId != null) 'channel_id': channelId,
      if (handle != null) 'handle': handle,
      if (name != null) 'name': name,
      if (description != null) 'description': description,
      if (followerCount != null) 'follower_count': followerCount,
      if (role != null) 'role': role,
      if (isFollowing != null) 'is_following': isFollowing,
      if (unreadCount != null) 'unread_count': unreadCount,
      if (status != null) 'status': status,
      if (suspendedUntil != null) 'suspended_until': suspendedUntil,
      if (rowid != null) 'rowid': rowid,
    });
  }

  ChannelsCompanion copyWith({
    Value<String>? channelId,
    Value<String>? handle,
    Value<String>? name,
    Value<String>? description,
    Value<int>? followerCount,
    Value<String?>? role,
    Value<bool>? isFollowing,
    Value<int>? unreadCount,
    Value<String>? status,
    Value<DateTime?>? suspendedUntil,
    Value<int>? rowid,
  }) {
    return ChannelsCompanion(
      channelId: channelId ?? this.channelId,
      handle: handle ?? this.handle,
      name: name ?? this.name,
      description: description ?? this.description,
      followerCount: followerCount ?? this.followerCount,
      role: role ?? this.role,
      isFollowing: isFollowing ?? this.isFollowing,
      unreadCount: unreadCount ?? this.unreadCount,
      status: status ?? this.status,
      suspendedUntil: suspendedUntil ?? this.suspendedUntil,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (channelId.present) {
      map['channel_id'] = Variable<String>(channelId.value);
    }
    if (handle.present) {
      map['handle'] = Variable<String>(handle.value);
    }
    if (name.present) {
      map['name'] = Variable<String>(name.value);
    }
    if (description.present) {
      map['description'] = Variable<String>(description.value);
    }
    if (followerCount.present) {
      map['follower_count'] = Variable<int>(followerCount.value);
    }
    if (role.present) {
      map['role'] = Variable<String>(role.value);
    }
    if (isFollowing.present) {
      map['is_following'] = Variable<bool>(isFollowing.value);
    }
    if (unreadCount.present) {
      map['unread_count'] = Variable<int>(unreadCount.value);
    }
    if (status.present) {
      map['status'] = Variable<String>(status.value);
    }
    if (suspendedUntil.present) {
      map['suspended_until'] = Variable<DateTime>(suspendedUntil.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('ChannelsCompanion(')
          ..write('channelId: $channelId, ')
          ..write('handle: $handle, ')
          ..write('name: $name, ')
          ..write('description: $description, ')
          ..write('followerCount: $followerCount, ')
          ..write('role: $role, ')
          ..write('isFollowing: $isFollowing, ')
          ..write('unreadCount: $unreadCount, ')
          ..write('status: $status, ')
          ..write('suspendedUntil: $suspendedUntil, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $ChannelPostsTable extends ChannelPosts
    with TableInfo<$ChannelPostsTable, ChannelPost> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $ChannelPostsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _postIdMeta = const VerificationMeta('postId');
  @override
  late final GeneratedColumn<String> postId = GeneratedColumn<String>(
    'post_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _channelIdMeta = const VerificationMeta(
    'channelId',
  );
  @override
  late final GeneratedColumn<String> channelId = GeneratedColumn<String>(
    'channel_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _kindMeta = const VerificationMeta('kind');
  @override
  late final GeneratedColumn<String> kind = GeneratedColumn<String>(
    'kind',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _bodyMeta = const VerificationMeta('body');
  @override
  late final GeneratedColumn<String> body = GeneratedColumn<String>(
    'body',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant(''),
  );
  static const VerificationMeta _attachmentBlobPathMeta =
      const VerificationMeta('attachmentBlobPath');
  @override
  late final GeneratedColumn<String> attachmentBlobPath =
      GeneratedColumn<String>(
        'attachment_blob_path',
        aliasedName,
        true,
        type: DriftSqlType.string,
        requiredDuringInsert: false,
      );
  static const VerificationMeta _createdAtMeta = const VerificationMeta(
    'createdAt',
  );
  @override
  late final GeneratedColumn<String> createdAt = GeneratedColumn<String>(
    'created_at',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _reactionsMeta = const VerificationMeta(
    'reactions',
  );
  @override
  late final GeneratedColumn<String> reactions = GeneratedColumn<String>(
    'reactions',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant('{}'),
  );
  static const VerificationMeta _myReactionMeta = const VerificationMeta(
    'myReaction',
  );
  @override
  late final GeneratedColumn<String> myReaction = GeneratedColumn<String>(
    'my_reaction',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _pollVotesMeta = const VerificationMeta(
    'pollVotes',
  );
  @override
  late final GeneratedColumn<String> pollVotes = GeneratedColumn<String>(
    'poll_votes',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
    defaultValue: const Constant('[]'),
  );
  static const VerificationMeta _myVoteMeta = const VerificationMeta('myVote');
  @override
  late final GeneratedColumn<int> myVote = GeneratedColumn<int>(
    'my_vote',
    aliasedName,
    true,
    type: DriftSqlType.int,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _byBotMeta = const VerificationMeta('byBot');
  @override
  late final GeneratedColumn<bool> byBot = GeneratedColumn<bool>(
    'by_bot',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("by_bot" IN (0, 1))',
    ),
    defaultValue: const Constant(false),
  );
  static const VerificationMeta _publishedHereMeta = const VerificationMeta(
    'publishedHere',
  );
  @override
  late final GeneratedColumn<bool> publishedHere = GeneratedColumn<bool>(
    'published_here',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: false,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("published_here" IN (0, 1))',
    ),
    defaultValue: const Constant(false),
  );
  @override
  List<GeneratedColumn> get $columns => [
    postId,
    channelId,
    kind,
    body,
    attachmentBlobPath,
    createdAt,
    reactions,
    myReaction,
    pollVotes,
    myVote,
    byBot,
    publishedHere,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'channel_posts';
  @override
  VerificationContext validateIntegrity(
    Insertable<ChannelPost> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('post_id')) {
      context.handle(
        _postIdMeta,
        postId.isAcceptableOrUnknown(data['post_id']!, _postIdMeta),
      );
    } else if (isInserting) {
      context.missing(_postIdMeta);
    }
    if (data.containsKey('channel_id')) {
      context.handle(
        _channelIdMeta,
        channelId.isAcceptableOrUnknown(data['channel_id']!, _channelIdMeta),
      );
    } else if (isInserting) {
      context.missing(_channelIdMeta);
    }
    if (data.containsKey('kind')) {
      context.handle(
        _kindMeta,
        kind.isAcceptableOrUnknown(data['kind']!, _kindMeta),
      );
    } else if (isInserting) {
      context.missing(_kindMeta);
    }
    if (data.containsKey('body')) {
      context.handle(
        _bodyMeta,
        body.isAcceptableOrUnknown(data['body']!, _bodyMeta),
      );
    }
    if (data.containsKey('attachment_blob_path')) {
      context.handle(
        _attachmentBlobPathMeta,
        attachmentBlobPath.isAcceptableOrUnknown(
          data['attachment_blob_path']!,
          _attachmentBlobPathMeta,
        ),
      );
    }
    if (data.containsKey('created_at')) {
      context.handle(
        _createdAtMeta,
        createdAt.isAcceptableOrUnknown(data['created_at']!, _createdAtMeta),
      );
    } else if (isInserting) {
      context.missing(_createdAtMeta);
    }
    if (data.containsKey('reactions')) {
      context.handle(
        _reactionsMeta,
        reactions.isAcceptableOrUnknown(data['reactions']!, _reactionsMeta),
      );
    }
    if (data.containsKey('my_reaction')) {
      context.handle(
        _myReactionMeta,
        myReaction.isAcceptableOrUnknown(data['my_reaction']!, _myReactionMeta),
      );
    }
    if (data.containsKey('poll_votes')) {
      context.handle(
        _pollVotesMeta,
        pollVotes.isAcceptableOrUnknown(data['poll_votes']!, _pollVotesMeta),
      );
    }
    if (data.containsKey('my_vote')) {
      context.handle(
        _myVoteMeta,
        myVote.isAcceptableOrUnknown(data['my_vote']!, _myVoteMeta),
      );
    }
    if (data.containsKey('by_bot')) {
      context.handle(
        _byBotMeta,
        byBot.isAcceptableOrUnknown(data['by_bot']!, _byBotMeta),
      );
    }
    if (data.containsKey('published_here')) {
      context.handle(
        _publishedHereMeta,
        publishedHere.isAcceptableOrUnknown(
          data['published_here']!,
          _publishedHereMeta,
        ),
      );
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {postId};
  @override
  ChannelPost map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return ChannelPost(
      postId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}post_id'],
      )!,
      channelId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}channel_id'],
      )!,
      kind: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}kind'],
      )!,
      body: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}body'],
      )!,
      attachmentBlobPath: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}attachment_blob_path'],
      ),
      createdAt: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}created_at'],
      )!,
      reactions: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}reactions'],
      )!,
      myReaction: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}my_reaction'],
      ),
      pollVotes: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}poll_votes'],
      )!,
      myVote: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}my_vote'],
      ),
      byBot: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}by_bot'],
      )!,
      publishedHere: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}published_here'],
      )!,
    );
  }

  @override
  $ChannelPostsTable createAlias(String alias) {
    return $ChannelPostsTable(attachedDatabase, alias);
  }
}

class ChannelPost extends DataClass implements Insertable<ChannelPost> {
  /// Generated by the publishing client; the primary key makes a replayed
  /// hub event or an overlapping sync page a no-op instead of a duplicate.
  final String postId;
  final String channelId;

  /// 'text' | 'image' | 'poll'.
  final String kind;

  /// Text, image caption, or the poll JSON {question, options[], closesAt?}.
  final String body;
  final String? attachmentBlobPath;

  /// UTC ISO-8601 string, NOT a drift DateTime: drift stores DateTime with
  /// second precision, but this exact value is sent back to the server as
  /// the `after` / `before` paging cursor. Fixed-width UTC ISO strings also
  /// sort correctly as text.
  final String createdAt;

  /// JSON object emoji -> count. Only totals exist; who reacted is never
  /// exposed by the API.
  final String reactions;
  final String? myReaction;

  /// JSON array with the vote count per poll option.
  final String pollVotes;
  final int? myVote;

  /// Published by a bot device: the feed labels it (rule K10, design D10).
  final bool byBot;

  /// Published from THIS device. WHY: a publisher may delete only its own
  /// posts, but the post DTO carries no author, so the app remembers what it
  /// published itself to offer "delete" only where the server will allow it.
  final bool publishedHere;
  const ChannelPost({
    required this.postId,
    required this.channelId,
    required this.kind,
    required this.body,
    this.attachmentBlobPath,
    required this.createdAt,
    required this.reactions,
    this.myReaction,
    required this.pollVotes,
    this.myVote,
    required this.byBot,
    required this.publishedHere,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['post_id'] = Variable<String>(postId);
    map['channel_id'] = Variable<String>(channelId);
    map['kind'] = Variable<String>(kind);
    map['body'] = Variable<String>(body);
    if (!nullToAbsent || attachmentBlobPath != null) {
      map['attachment_blob_path'] = Variable<String>(attachmentBlobPath);
    }
    map['created_at'] = Variable<String>(createdAt);
    map['reactions'] = Variable<String>(reactions);
    if (!nullToAbsent || myReaction != null) {
      map['my_reaction'] = Variable<String>(myReaction);
    }
    map['poll_votes'] = Variable<String>(pollVotes);
    if (!nullToAbsent || myVote != null) {
      map['my_vote'] = Variable<int>(myVote);
    }
    map['by_bot'] = Variable<bool>(byBot);
    map['published_here'] = Variable<bool>(publishedHere);
    return map;
  }

  ChannelPostsCompanion toCompanion(bool nullToAbsent) {
    return ChannelPostsCompanion(
      postId: Value(postId),
      channelId: Value(channelId),
      kind: Value(kind),
      body: Value(body),
      attachmentBlobPath: attachmentBlobPath == null && nullToAbsent
          ? const Value.absent()
          : Value(attachmentBlobPath),
      createdAt: Value(createdAt),
      reactions: Value(reactions),
      myReaction: myReaction == null && nullToAbsent
          ? const Value.absent()
          : Value(myReaction),
      pollVotes: Value(pollVotes),
      myVote: myVote == null && nullToAbsent
          ? const Value.absent()
          : Value(myVote),
      byBot: Value(byBot),
      publishedHere: Value(publishedHere),
    );
  }

  factory ChannelPost.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return ChannelPost(
      postId: serializer.fromJson<String>(json['postId']),
      channelId: serializer.fromJson<String>(json['channelId']),
      kind: serializer.fromJson<String>(json['kind']),
      body: serializer.fromJson<String>(json['body']),
      attachmentBlobPath: serializer.fromJson<String?>(
        json['attachmentBlobPath'],
      ),
      createdAt: serializer.fromJson<String>(json['createdAt']),
      reactions: serializer.fromJson<String>(json['reactions']),
      myReaction: serializer.fromJson<String?>(json['myReaction']),
      pollVotes: serializer.fromJson<String>(json['pollVotes']),
      myVote: serializer.fromJson<int?>(json['myVote']),
      byBot: serializer.fromJson<bool>(json['byBot']),
      publishedHere: serializer.fromJson<bool>(json['publishedHere']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'postId': serializer.toJson<String>(postId),
      'channelId': serializer.toJson<String>(channelId),
      'kind': serializer.toJson<String>(kind),
      'body': serializer.toJson<String>(body),
      'attachmentBlobPath': serializer.toJson<String?>(attachmentBlobPath),
      'createdAt': serializer.toJson<String>(createdAt),
      'reactions': serializer.toJson<String>(reactions),
      'myReaction': serializer.toJson<String?>(myReaction),
      'pollVotes': serializer.toJson<String>(pollVotes),
      'myVote': serializer.toJson<int?>(myVote),
      'byBot': serializer.toJson<bool>(byBot),
      'publishedHere': serializer.toJson<bool>(publishedHere),
    };
  }

  ChannelPost copyWith({
    String? postId,
    String? channelId,
    String? kind,
    String? body,
    Value<String?> attachmentBlobPath = const Value.absent(),
    String? createdAt,
    String? reactions,
    Value<String?> myReaction = const Value.absent(),
    String? pollVotes,
    Value<int?> myVote = const Value.absent(),
    bool? byBot,
    bool? publishedHere,
  }) => ChannelPost(
    postId: postId ?? this.postId,
    channelId: channelId ?? this.channelId,
    kind: kind ?? this.kind,
    body: body ?? this.body,
    attachmentBlobPath: attachmentBlobPath.present
        ? attachmentBlobPath.value
        : this.attachmentBlobPath,
    createdAt: createdAt ?? this.createdAt,
    reactions: reactions ?? this.reactions,
    myReaction: myReaction.present ? myReaction.value : this.myReaction,
    pollVotes: pollVotes ?? this.pollVotes,
    myVote: myVote.present ? myVote.value : this.myVote,
    byBot: byBot ?? this.byBot,
    publishedHere: publishedHere ?? this.publishedHere,
  );
  ChannelPost copyWithCompanion(ChannelPostsCompanion data) {
    return ChannelPost(
      postId: data.postId.present ? data.postId.value : this.postId,
      channelId: data.channelId.present ? data.channelId.value : this.channelId,
      kind: data.kind.present ? data.kind.value : this.kind,
      body: data.body.present ? data.body.value : this.body,
      attachmentBlobPath: data.attachmentBlobPath.present
          ? data.attachmentBlobPath.value
          : this.attachmentBlobPath,
      createdAt: data.createdAt.present ? data.createdAt.value : this.createdAt,
      reactions: data.reactions.present ? data.reactions.value : this.reactions,
      myReaction: data.myReaction.present
          ? data.myReaction.value
          : this.myReaction,
      pollVotes: data.pollVotes.present ? data.pollVotes.value : this.pollVotes,
      myVote: data.myVote.present ? data.myVote.value : this.myVote,
      byBot: data.byBot.present ? data.byBot.value : this.byBot,
      publishedHere: data.publishedHere.present
          ? data.publishedHere.value
          : this.publishedHere,
    );
  }

  @override
  String toString() {
    return (StringBuffer('ChannelPost(')
          ..write('postId: $postId, ')
          ..write('channelId: $channelId, ')
          ..write('kind: $kind, ')
          ..write('body: $body, ')
          ..write('attachmentBlobPath: $attachmentBlobPath, ')
          ..write('createdAt: $createdAt, ')
          ..write('reactions: $reactions, ')
          ..write('myReaction: $myReaction, ')
          ..write('pollVotes: $pollVotes, ')
          ..write('myVote: $myVote, ')
          ..write('byBot: $byBot, ')
          ..write('publishedHere: $publishedHere')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(
    postId,
    channelId,
    kind,
    body,
    attachmentBlobPath,
    createdAt,
    reactions,
    myReaction,
    pollVotes,
    myVote,
    byBot,
    publishedHere,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ChannelPost &&
          other.postId == this.postId &&
          other.channelId == this.channelId &&
          other.kind == this.kind &&
          other.body == this.body &&
          other.attachmentBlobPath == this.attachmentBlobPath &&
          other.createdAt == this.createdAt &&
          other.reactions == this.reactions &&
          other.myReaction == this.myReaction &&
          other.pollVotes == this.pollVotes &&
          other.myVote == this.myVote &&
          other.byBot == this.byBot &&
          other.publishedHere == this.publishedHere);
}

class ChannelPostsCompanion extends UpdateCompanion<ChannelPost> {
  final Value<String> postId;
  final Value<String> channelId;
  final Value<String> kind;
  final Value<String> body;
  final Value<String?> attachmentBlobPath;
  final Value<String> createdAt;
  final Value<String> reactions;
  final Value<String?> myReaction;
  final Value<String> pollVotes;
  final Value<int?> myVote;
  final Value<bool> byBot;
  final Value<bool> publishedHere;
  final Value<int> rowid;
  const ChannelPostsCompanion({
    this.postId = const Value.absent(),
    this.channelId = const Value.absent(),
    this.kind = const Value.absent(),
    this.body = const Value.absent(),
    this.attachmentBlobPath = const Value.absent(),
    this.createdAt = const Value.absent(),
    this.reactions = const Value.absent(),
    this.myReaction = const Value.absent(),
    this.pollVotes = const Value.absent(),
    this.myVote = const Value.absent(),
    this.byBot = const Value.absent(),
    this.publishedHere = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  ChannelPostsCompanion.insert({
    required String postId,
    required String channelId,
    required String kind,
    this.body = const Value.absent(),
    this.attachmentBlobPath = const Value.absent(),
    required String createdAt,
    this.reactions = const Value.absent(),
    this.myReaction = const Value.absent(),
    this.pollVotes = const Value.absent(),
    this.myVote = const Value.absent(),
    this.byBot = const Value.absent(),
    this.publishedHere = const Value.absent(),
    this.rowid = const Value.absent(),
  }) : postId = Value(postId),
       channelId = Value(channelId),
       kind = Value(kind),
       createdAt = Value(createdAt);
  static Insertable<ChannelPost> custom({
    Expression<String>? postId,
    Expression<String>? channelId,
    Expression<String>? kind,
    Expression<String>? body,
    Expression<String>? attachmentBlobPath,
    Expression<String>? createdAt,
    Expression<String>? reactions,
    Expression<String>? myReaction,
    Expression<String>? pollVotes,
    Expression<int>? myVote,
    Expression<bool>? byBot,
    Expression<bool>? publishedHere,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (postId != null) 'post_id': postId,
      if (channelId != null) 'channel_id': channelId,
      if (kind != null) 'kind': kind,
      if (body != null) 'body': body,
      if (attachmentBlobPath != null)
        'attachment_blob_path': attachmentBlobPath,
      if (createdAt != null) 'created_at': createdAt,
      if (reactions != null) 'reactions': reactions,
      if (myReaction != null) 'my_reaction': myReaction,
      if (pollVotes != null) 'poll_votes': pollVotes,
      if (myVote != null) 'my_vote': myVote,
      if (byBot != null) 'by_bot': byBot,
      if (publishedHere != null) 'published_here': publishedHere,
      if (rowid != null) 'rowid': rowid,
    });
  }

  ChannelPostsCompanion copyWith({
    Value<String>? postId,
    Value<String>? channelId,
    Value<String>? kind,
    Value<String>? body,
    Value<String?>? attachmentBlobPath,
    Value<String>? createdAt,
    Value<String>? reactions,
    Value<String?>? myReaction,
    Value<String>? pollVotes,
    Value<int?>? myVote,
    Value<bool>? byBot,
    Value<bool>? publishedHere,
    Value<int>? rowid,
  }) {
    return ChannelPostsCompanion(
      postId: postId ?? this.postId,
      channelId: channelId ?? this.channelId,
      kind: kind ?? this.kind,
      body: body ?? this.body,
      attachmentBlobPath: attachmentBlobPath ?? this.attachmentBlobPath,
      createdAt: createdAt ?? this.createdAt,
      reactions: reactions ?? this.reactions,
      myReaction: myReaction ?? this.myReaction,
      pollVotes: pollVotes ?? this.pollVotes,
      myVote: myVote ?? this.myVote,
      byBot: byBot ?? this.byBot,
      publishedHere: publishedHere ?? this.publishedHere,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (postId.present) {
      map['post_id'] = Variable<String>(postId.value);
    }
    if (channelId.present) {
      map['channel_id'] = Variable<String>(channelId.value);
    }
    if (kind.present) {
      map['kind'] = Variable<String>(kind.value);
    }
    if (body.present) {
      map['body'] = Variable<String>(body.value);
    }
    if (attachmentBlobPath.present) {
      map['attachment_blob_path'] = Variable<String>(attachmentBlobPath.value);
    }
    if (createdAt.present) {
      map['created_at'] = Variable<String>(createdAt.value);
    }
    if (reactions.present) {
      map['reactions'] = Variable<String>(reactions.value);
    }
    if (myReaction.present) {
      map['my_reaction'] = Variable<String>(myReaction.value);
    }
    if (pollVotes.present) {
      map['poll_votes'] = Variable<String>(pollVotes.value);
    }
    if (myVote.present) {
      map['my_vote'] = Variable<int>(myVote.value);
    }
    if (byBot.present) {
      map['by_bot'] = Variable<bool>(byBot.value);
    }
    if (publishedHere.present) {
      map['published_here'] = Variable<bool>(publishedHere.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('ChannelPostsCompanion(')
          ..write('postId: $postId, ')
          ..write('channelId: $channelId, ')
          ..write('kind: $kind, ')
          ..write('body: $body, ')
          ..write('attachmentBlobPath: $attachmentBlobPath, ')
          ..write('createdAt: $createdAt, ')
          ..write('reactions: $reactions, ')
          ..write('myReaction: $myReaction, ')
          ..write('pollVotes: $pollVotes, ')
          ..write('myVote: $myVote, ')
          ..write('byBot: $byBot, ')
          ..write('publishedHere: $publishedHere, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $BlockedChannelsTable extends BlockedChannels
    with TableInfo<$BlockedChannelsTable, BlockedChannel> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $BlockedChannelsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _channelIdMeta = const VerificationMeta(
    'channelId',
  );
  @override
  late final GeneratedColumn<String> channelId = GeneratedColumn<String>(
    'channel_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _handleMeta = const VerificationMeta('handle');
  @override
  late final GeneratedColumn<String> handle = GeneratedColumn<String>(
    'handle',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _nameMeta = const VerificationMeta('name');
  @override
  late final GeneratedColumn<String> name = GeneratedColumn<String>(
    'name',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _blockedAtMeta = const VerificationMeta(
    'blockedAt',
  );
  @override
  late final GeneratedColumn<DateTime> blockedAt = GeneratedColumn<DateTime>(
    'blocked_at',
    aliasedName,
    false,
    type: DriftSqlType.dateTime,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [channelId, handle, name, blockedAt];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'blocked_channels';
  @override
  VerificationContext validateIntegrity(
    Insertable<BlockedChannel> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('channel_id')) {
      context.handle(
        _channelIdMeta,
        channelId.isAcceptableOrUnknown(data['channel_id']!, _channelIdMeta),
      );
    } else if (isInserting) {
      context.missing(_channelIdMeta);
    }
    if (data.containsKey('handle')) {
      context.handle(
        _handleMeta,
        handle.isAcceptableOrUnknown(data['handle']!, _handleMeta),
      );
    } else if (isInserting) {
      context.missing(_handleMeta);
    }
    if (data.containsKey('name')) {
      context.handle(
        _nameMeta,
        name.isAcceptableOrUnknown(data['name']!, _nameMeta),
      );
    } else if (isInserting) {
      context.missing(_nameMeta);
    }
    if (data.containsKey('blocked_at')) {
      context.handle(
        _blockedAtMeta,
        blockedAt.isAcceptableOrUnknown(data['blocked_at']!, _blockedAtMeta),
      );
    } else if (isInserting) {
      context.missing(_blockedAtMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {channelId};
  @override
  BlockedChannel map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return BlockedChannel(
      channelId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}channel_id'],
      )!,
      handle: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}handle'],
      )!,
      name: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}name'],
      )!,
      blockedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.dateTime,
        data['${effectivePrefix}blocked_at'],
      )!,
    );
  }

  @override
  $BlockedChannelsTable createAlias(String alias) {
    return $BlockedChannelsTable(attachedDatabase, alias);
  }
}

class BlockedChannel extends DataClass implements Insertable<BlockedChannel> {
  final String channelId;
  final String handle;
  final String name;
  final DateTime blockedAt;
  const BlockedChannel({
    required this.channelId,
    required this.handle,
    required this.name,
    required this.blockedAt,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['channel_id'] = Variable<String>(channelId);
    map['handle'] = Variable<String>(handle);
    map['name'] = Variable<String>(name);
    map['blocked_at'] = Variable<DateTime>(blockedAt);
    return map;
  }

  BlockedChannelsCompanion toCompanion(bool nullToAbsent) {
    return BlockedChannelsCompanion(
      channelId: Value(channelId),
      handle: Value(handle),
      name: Value(name),
      blockedAt: Value(blockedAt),
    );
  }

  factory BlockedChannel.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return BlockedChannel(
      channelId: serializer.fromJson<String>(json['channelId']),
      handle: serializer.fromJson<String>(json['handle']),
      name: serializer.fromJson<String>(json['name']),
      blockedAt: serializer.fromJson<DateTime>(json['blockedAt']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'channelId': serializer.toJson<String>(channelId),
      'handle': serializer.toJson<String>(handle),
      'name': serializer.toJson<String>(name),
      'blockedAt': serializer.toJson<DateTime>(blockedAt),
    };
  }

  BlockedChannel copyWith({
    String? channelId,
    String? handle,
    String? name,
    DateTime? blockedAt,
  }) => BlockedChannel(
    channelId: channelId ?? this.channelId,
    handle: handle ?? this.handle,
    name: name ?? this.name,
    blockedAt: blockedAt ?? this.blockedAt,
  );
  BlockedChannel copyWithCompanion(BlockedChannelsCompanion data) {
    return BlockedChannel(
      channelId: data.channelId.present ? data.channelId.value : this.channelId,
      handle: data.handle.present ? data.handle.value : this.handle,
      name: data.name.present ? data.name.value : this.name,
      blockedAt: data.blockedAt.present ? data.blockedAt.value : this.blockedAt,
    );
  }

  @override
  String toString() {
    return (StringBuffer('BlockedChannel(')
          ..write('channelId: $channelId, ')
          ..write('handle: $handle, ')
          ..write('name: $name, ')
          ..write('blockedAt: $blockedAt')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(channelId, handle, name, blockedAt);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BlockedChannel &&
          other.channelId == this.channelId &&
          other.handle == this.handle &&
          other.name == this.name &&
          other.blockedAt == this.blockedAt);
}

class BlockedChannelsCompanion extends UpdateCompanion<BlockedChannel> {
  final Value<String> channelId;
  final Value<String> handle;
  final Value<String> name;
  final Value<DateTime> blockedAt;
  final Value<int> rowid;
  const BlockedChannelsCompanion({
    this.channelId = const Value.absent(),
    this.handle = const Value.absent(),
    this.name = const Value.absent(),
    this.blockedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  BlockedChannelsCompanion.insert({
    required String channelId,
    required String handle,
    required String name,
    required DateTime blockedAt,
    this.rowid = const Value.absent(),
  }) : channelId = Value(channelId),
       handle = Value(handle),
       name = Value(name),
       blockedAt = Value(blockedAt);
  static Insertable<BlockedChannel> custom({
    Expression<String>? channelId,
    Expression<String>? handle,
    Expression<String>? name,
    Expression<DateTime>? blockedAt,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (channelId != null) 'channel_id': channelId,
      if (handle != null) 'handle': handle,
      if (name != null) 'name': name,
      if (blockedAt != null) 'blocked_at': blockedAt,
      if (rowid != null) 'rowid': rowid,
    });
  }

  BlockedChannelsCompanion copyWith({
    Value<String>? channelId,
    Value<String>? handle,
    Value<String>? name,
    Value<DateTime>? blockedAt,
    Value<int>? rowid,
  }) {
    return BlockedChannelsCompanion(
      channelId: channelId ?? this.channelId,
      handle: handle ?? this.handle,
      name: name ?? this.name,
      blockedAt: blockedAt ?? this.blockedAt,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (channelId.present) {
      map['channel_id'] = Variable<String>(channelId.value);
    }
    if (handle.present) {
      map['handle'] = Variable<String>(handle.value);
    }
    if (name.present) {
      map['name'] = Variable<String>(name.value);
    }
    if (blockedAt.present) {
      map['blocked_at'] = Variable<DateTime>(blockedAt.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('BlockedChannelsCompanion(')
          ..write('channelId: $channelId, ')
          ..write('handle: $handle, ')
          ..write('name: $name, ')
          ..write('blockedAt: $blockedAt, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $KnownDeviceListsTable extends KnownDeviceLists
    with TableInfo<$KnownDeviceListsTable, KnownDeviceList> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $KnownDeviceListsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _primaryDeviceIdMeta = const VerificationMeta(
    'primaryDeviceId',
  );
  @override
  late final GeneratedColumn<String> primaryDeviceId = GeneratedColumn<String>(
    'primary_device_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _versionMeta = const VerificationMeta(
    'version',
  );
  @override
  late final GeneratedColumn<int> version = GeneratedColumn<int>(
    'version',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _payloadMeta = const VerificationMeta(
    'payload',
  );
  @override
  late final GeneratedColumn<String> payload = GeneratedColumn<String>(
    'payload',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _signatureMeta = const VerificationMeta(
    'signature',
  );
  @override
  late final GeneratedColumn<String> signature = GeneratedColumn<String>(
    'signature',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [
    primaryDeviceId,
    version,
    payload,
    signature,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'known_device_lists';
  @override
  VerificationContext validateIntegrity(
    Insertable<KnownDeviceList> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('primary_device_id')) {
      context.handle(
        _primaryDeviceIdMeta,
        primaryDeviceId.isAcceptableOrUnknown(
          data['primary_device_id']!,
          _primaryDeviceIdMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_primaryDeviceIdMeta);
    }
    if (data.containsKey('version')) {
      context.handle(
        _versionMeta,
        version.isAcceptableOrUnknown(data['version']!, _versionMeta),
      );
    } else if (isInserting) {
      context.missing(_versionMeta);
    }
    if (data.containsKey('payload')) {
      context.handle(
        _payloadMeta,
        payload.isAcceptableOrUnknown(data['payload']!, _payloadMeta),
      );
    } else if (isInserting) {
      context.missing(_payloadMeta);
    }
    if (data.containsKey('signature')) {
      context.handle(
        _signatureMeta,
        signature.isAcceptableOrUnknown(data['signature']!, _signatureMeta),
      );
    } else if (isInserting) {
      context.missing(_signatureMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {primaryDeviceId};
  @override
  KnownDeviceList map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return KnownDeviceList(
      primaryDeviceId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}primary_device_id'],
      )!,
      version: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}version'],
      )!,
      payload: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}payload'],
      )!,
      signature: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}signature'],
      )!,
    );
  }

  @override
  $KnownDeviceListsTable createAlias(String alias) {
    return $KnownDeviceListsTable(attachedDatabase, alias);
  }
}

class KnownDeviceList extends DataClass implements Insertable<KnownDeviceList> {
  /// The identity: the primary device ID contacts and conversations use.
  final String primaryDeviceId;

  /// Highest verified version. A list below it is a replay and is rejected.
  final int version;

  /// Exact signed bytes (base64) and signature, kept so the entry of a
  /// companion (its keys) can be re-read later without the network.
  final String payload;
  final String signature;
  const KnownDeviceList({
    required this.primaryDeviceId,
    required this.version,
    required this.payload,
    required this.signature,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['primary_device_id'] = Variable<String>(primaryDeviceId);
    map['version'] = Variable<int>(version);
    map['payload'] = Variable<String>(payload);
    map['signature'] = Variable<String>(signature);
    return map;
  }

  KnownDeviceListsCompanion toCompanion(bool nullToAbsent) {
    return KnownDeviceListsCompanion(
      primaryDeviceId: Value(primaryDeviceId),
      version: Value(version),
      payload: Value(payload),
      signature: Value(signature),
    );
  }

  factory KnownDeviceList.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return KnownDeviceList(
      primaryDeviceId: serializer.fromJson<String>(json['primaryDeviceId']),
      version: serializer.fromJson<int>(json['version']),
      payload: serializer.fromJson<String>(json['payload']),
      signature: serializer.fromJson<String>(json['signature']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'primaryDeviceId': serializer.toJson<String>(primaryDeviceId),
      'version': serializer.toJson<int>(version),
      'payload': serializer.toJson<String>(payload),
      'signature': serializer.toJson<String>(signature),
    };
  }

  KnownDeviceList copyWith({
    String? primaryDeviceId,
    int? version,
    String? payload,
    String? signature,
  }) => KnownDeviceList(
    primaryDeviceId: primaryDeviceId ?? this.primaryDeviceId,
    version: version ?? this.version,
    payload: payload ?? this.payload,
    signature: signature ?? this.signature,
  );
  KnownDeviceList copyWithCompanion(KnownDeviceListsCompanion data) {
    return KnownDeviceList(
      primaryDeviceId: data.primaryDeviceId.present
          ? data.primaryDeviceId.value
          : this.primaryDeviceId,
      version: data.version.present ? data.version.value : this.version,
      payload: data.payload.present ? data.payload.value : this.payload,
      signature: data.signature.present ? data.signature.value : this.signature,
    );
  }

  @override
  String toString() {
    return (StringBuffer('KnownDeviceList(')
          ..write('primaryDeviceId: $primaryDeviceId, ')
          ..write('version: $version, ')
          ..write('payload: $payload, ')
          ..write('signature: $signature')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(primaryDeviceId, version, payload, signature);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is KnownDeviceList &&
          other.primaryDeviceId == this.primaryDeviceId &&
          other.version == this.version &&
          other.payload == this.payload &&
          other.signature == this.signature);
}

class KnownDeviceListsCompanion extends UpdateCompanion<KnownDeviceList> {
  final Value<String> primaryDeviceId;
  final Value<int> version;
  final Value<String> payload;
  final Value<String> signature;
  final Value<int> rowid;
  const KnownDeviceListsCompanion({
    this.primaryDeviceId = const Value.absent(),
    this.version = const Value.absent(),
    this.payload = const Value.absent(),
    this.signature = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  KnownDeviceListsCompanion.insert({
    required String primaryDeviceId,
    required int version,
    required String payload,
    required String signature,
    this.rowid = const Value.absent(),
  }) : primaryDeviceId = Value(primaryDeviceId),
       version = Value(version),
       payload = Value(payload),
       signature = Value(signature);
  static Insertable<KnownDeviceList> custom({
    Expression<String>? primaryDeviceId,
    Expression<int>? version,
    Expression<String>? payload,
    Expression<String>? signature,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (primaryDeviceId != null) 'primary_device_id': primaryDeviceId,
      if (version != null) 'version': version,
      if (payload != null) 'payload': payload,
      if (signature != null) 'signature': signature,
      if (rowid != null) 'rowid': rowid,
    });
  }

  KnownDeviceListsCompanion copyWith({
    Value<String>? primaryDeviceId,
    Value<int>? version,
    Value<String>? payload,
    Value<String>? signature,
    Value<int>? rowid,
  }) {
    return KnownDeviceListsCompanion(
      primaryDeviceId: primaryDeviceId ?? this.primaryDeviceId,
      version: version ?? this.version,
      payload: payload ?? this.payload,
      signature: signature ?? this.signature,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (primaryDeviceId.present) {
      map['primary_device_id'] = Variable<String>(primaryDeviceId.value);
    }
    if (version.present) {
      map['version'] = Variable<int>(version.value);
    }
    if (payload.present) {
      map['payload'] = Variable<String>(payload.value);
    }
    if (signature.present) {
      map['signature'] = Variable<String>(signature.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('KnownDeviceListsCompanion(')
          ..write('primaryDeviceId: $primaryDeviceId, ')
          ..write('version: $version, ')
          ..write('payload: $payload, ')
          ..write('signature: $signature, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $KnownDeviceListMembersTable extends KnownDeviceListMembers
    with TableInfo<$KnownDeviceListMembersTable, KnownDeviceListMember> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $KnownDeviceListMembersTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _deviceIdMeta = const VerificationMeta(
    'deviceId',
  );
  @override
  late final GeneratedColumn<String> deviceId = GeneratedColumn<String>(
    'device_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _primaryDeviceIdMeta = const VerificationMeta(
    'primaryDeviceId',
  );
  @override
  late final GeneratedColumn<String> primaryDeviceId = GeneratedColumn<String>(
    'primary_device_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [deviceId, primaryDeviceId];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'known_device_list_members';
  @override
  VerificationContext validateIntegrity(
    Insertable<KnownDeviceListMember> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('device_id')) {
      context.handle(
        _deviceIdMeta,
        deviceId.isAcceptableOrUnknown(data['device_id']!, _deviceIdMeta),
      );
    } else if (isInserting) {
      context.missing(_deviceIdMeta);
    }
    if (data.containsKey('primary_device_id')) {
      context.handle(
        _primaryDeviceIdMeta,
        primaryDeviceId.isAcceptableOrUnknown(
          data['primary_device_id']!,
          _primaryDeviceIdMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_primaryDeviceIdMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {deviceId};
  @override
  KnownDeviceListMember map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return KnownDeviceListMember(
      deviceId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}device_id'],
      )!,
      primaryDeviceId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}primary_device_id'],
      )!,
    );
  }

  @override
  $KnownDeviceListMembersTable createAlias(String alias) {
    return $KnownDeviceListMembersTable(attachedDatabase, alias);
  }
}

class KnownDeviceListMember extends DataClass
    implements Insertable<KnownDeviceListMember> {
  final String deviceId;
  final String primaryDeviceId;
  const KnownDeviceListMember({
    required this.deviceId,
    required this.primaryDeviceId,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['device_id'] = Variable<String>(deviceId);
    map['primary_device_id'] = Variable<String>(primaryDeviceId);
    return map;
  }

  KnownDeviceListMembersCompanion toCompanion(bool nullToAbsent) {
    return KnownDeviceListMembersCompanion(
      deviceId: Value(deviceId),
      primaryDeviceId: Value(primaryDeviceId),
    );
  }

  factory KnownDeviceListMember.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return KnownDeviceListMember(
      deviceId: serializer.fromJson<String>(json['deviceId']),
      primaryDeviceId: serializer.fromJson<String>(json['primaryDeviceId']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'deviceId': serializer.toJson<String>(deviceId),
      'primaryDeviceId': serializer.toJson<String>(primaryDeviceId),
    };
  }

  KnownDeviceListMember copyWith({String? deviceId, String? primaryDeviceId}) =>
      KnownDeviceListMember(
        deviceId: deviceId ?? this.deviceId,
        primaryDeviceId: primaryDeviceId ?? this.primaryDeviceId,
      );
  KnownDeviceListMember copyWithCompanion(
    KnownDeviceListMembersCompanion data,
  ) {
    return KnownDeviceListMember(
      deviceId: data.deviceId.present ? data.deviceId.value : this.deviceId,
      primaryDeviceId: data.primaryDeviceId.present
          ? data.primaryDeviceId.value
          : this.primaryDeviceId,
    );
  }

  @override
  String toString() {
    return (StringBuffer('KnownDeviceListMember(')
          ..write('deviceId: $deviceId, ')
          ..write('primaryDeviceId: $primaryDeviceId')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(deviceId, primaryDeviceId);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is KnownDeviceListMember &&
          other.deviceId == this.deviceId &&
          other.primaryDeviceId == this.primaryDeviceId);
}

class KnownDeviceListMembersCompanion
    extends UpdateCompanion<KnownDeviceListMember> {
  final Value<String> deviceId;
  final Value<String> primaryDeviceId;
  final Value<int> rowid;
  const KnownDeviceListMembersCompanion({
    this.deviceId = const Value.absent(),
    this.primaryDeviceId = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  KnownDeviceListMembersCompanion.insert({
    required String deviceId,
    required String primaryDeviceId,
    this.rowid = const Value.absent(),
  }) : deviceId = Value(deviceId),
       primaryDeviceId = Value(primaryDeviceId);
  static Insertable<KnownDeviceListMember> custom({
    Expression<String>? deviceId,
    Expression<String>? primaryDeviceId,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (deviceId != null) 'device_id': deviceId,
      if (primaryDeviceId != null) 'primary_device_id': primaryDeviceId,
      if (rowid != null) 'rowid': rowid,
    });
  }

  KnownDeviceListMembersCompanion copyWith({
    Value<String>? deviceId,
    Value<String>? primaryDeviceId,
    Value<int>? rowid,
  }) {
    return KnownDeviceListMembersCompanion(
      deviceId: deviceId ?? this.deviceId,
      primaryDeviceId: primaryDeviceId ?? this.primaryDeviceId,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (deviceId.present) {
      map['device_id'] = Variable<String>(deviceId.value);
    }
    if (primaryDeviceId.present) {
      map['primary_device_id'] = Variable<String>(primaryDeviceId.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('KnownDeviceListMembersCompanion(')
          ..write('deviceId: $deviceId, ')
          ..write('primaryDeviceId: $primaryDeviceId, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $MessageReactionsTable extends MessageReactions
    with TableInfo<$MessageReactionsTable, MessageReaction> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $MessageReactionsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _messageIdMeta = const VerificationMeta(
    'messageId',
  );
  @override
  late final GeneratedColumn<String> messageId = GeneratedColumn<String>(
    'message_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _reactorIdMeta = const VerificationMeta(
    'reactorId',
  );
  @override
  late final GeneratedColumn<String> reactorId = GeneratedColumn<String>(
    'reactor_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _conversationIdMeta = const VerificationMeta(
    'conversationId',
  );
  @override
  late final GeneratedColumn<String> conversationId = GeneratedColumn<String>(
    'conversation_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _emojiMeta = const VerificationMeta('emoji');
  @override
  late final GeneratedColumn<String> emoji = GeneratedColumn<String>(
    'emoji',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _reactedAtMeta = const VerificationMeta(
    'reactedAt',
  );
  @override
  late final GeneratedColumn<int> reactedAt = GeneratedColumn<int>(
    'reacted_at',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [
    messageId,
    reactorId,
    conversationId,
    emoji,
    reactedAt,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'message_reactions';
  @override
  VerificationContext validateIntegrity(
    Insertable<MessageReaction> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('message_id')) {
      context.handle(
        _messageIdMeta,
        messageId.isAcceptableOrUnknown(data['message_id']!, _messageIdMeta),
      );
    } else if (isInserting) {
      context.missing(_messageIdMeta);
    }
    if (data.containsKey('reactor_id')) {
      context.handle(
        _reactorIdMeta,
        reactorId.isAcceptableOrUnknown(data['reactor_id']!, _reactorIdMeta),
      );
    } else if (isInserting) {
      context.missing(_reactorIdMeta);
    }
    if (data.containsKey('conversation_id')) {
      context.handle(
        _conversationIdMeta,
        conversationId.isAcceptableOrUnknown(
          data['conversation_id']!,
          _conversationIdMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_conversationIdMeta);
    }
    if (data.containsKey('emoji')) {
      context.handle(
        _emojiMeta,
        emoji.isAcceptableOrUnknown(data['emoji']!, _emojiMeta),
      );
    } else if (isInserting) {
      context.missing(_emojiMeta);
    }
    if (data.containsKey('reacted_at')) {
      context.handle(
        _reactedAtMeta,
        reactedAt.isAcceptableOrUnknown(data['reacted_at']!, _reactedAtMeta),
      );
    } else if (isInserting) {
      context.missing(_reactedAtMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {messageId, reactorId};
  @override
  MessageReaction map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return MessageReaction(
      messageId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}message_id'],
      )!,
      reactorId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}reactor_id'],
      )!,
      conversationId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}conversation_id'],
      )!,
      emoji: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}emoji'],
      )!,
      reactedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}reacted_at'],
      )!,
    );
  }

  @override
  $MessageReactionsTable createAlias(String alias) {
    return $MessageReactionsTable(attachedDatabase, alias);
  }
}

class MessageReaction extends DataClass implements Insertable<MessageReaction> {
  /// The reacted-to message ([Messages.id]).
  final String messageId;

  /// IDENTITY of the reactor (a user's primary device id), like
  /// [Messages.senderId]: all devices of a user share one reaction.
  final String reactorId;

  /// Conversation the reaction was sent in. Shown only under a message of
  /// the SAME conversation, so a reaction cannot attach to a message
  /// elsewhere by naming its id.
  final String conversationId;

  /// The emoji; '' = removed. A removal is kept as a row so an older
  /// reaction that arrives late cannot bring it back.
  final String emoji;

  /// Sender's `createdAt` in milliseconds since epoch: last writer wins.
  /// An int, not a drift DateTime, which keeps only whole seconds.
  final int reactedAt;
  const MessageReaction({
    required this.messageId,
    required this.reactorId,
    required this.conversationId,
    required this.emoji,
    required this.reactedAt,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['message_id'] = Variable<String>(messageId);
    map['reactor_id'] = Variable<String>(reactorId);
    map['conversation_id'] = Variable<String>(conversationId);
    map['emoji'] = Variable<String>(emoji);
    map['reacted_at'] = Variable<int>(reactedAt);
    return map;
  }

  MessageReactionsCompanion toCompanion(bool nullToAbsent) {
    return MessageReactionsCompanion(
      messageId: Value(messageId),
      reactorId: Value(reactorId),
      conversationId: Value(conversationId),
      emoji: Value(emoji),
      reactedAt: Value(reactedAt),
    );
  }

  factory MessageReaction.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return MessageReaction(
      messageId: serializer.fromJson<String>(json['messageId']),
      reactorId: serializer.fromJson<String>(json['reactorId']),
      conversationId: serializer.fromJson<String>(json['conversationId']),
      emoji: serializer.fromJson<String>(json['emoji']),
      reactedAt: serializer.fromJson<int>(json['reactedAt']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'messageId': serializer.toJson<String>(messageId),
      'reactorId': serializer.toJson<String>(reactorId),
      'conversationId': serializer.toJson<String>(conversationId),
      'emoji': serializer.toJson<String>(emoji),
      'reactedAt': serializer.toJson<int>(reactedAt),
    };
  }

  MessageReaction copyWith({
    String? messageId,
    String? reactorId,
    String? conversationId,
    String? emoji,
    int? reactedAt,
  }) => MessageReaction(
    messageId: messageId ?? this.messageId,
    reactorId: reactorId ?? this.reactorId,
    conversationId: conversationId ?? this.conversationId,
    emoji: emoji ?? this.emoji,
    reactedAt: reactedAt ?? this.reactedAt,
  );
  MessageReaction copyWithCompanion(MessageReactionsCompanion data) {
    return MessageReaction(
      messageId: data.messageId.present ? data.messageId.value : this.messageId,
      reactorId: data.reactorId.present ? data.reactorId.value : this.reactorId,
      conversationId: data.conversationId.present
          ? data.conversationId.value
          : this.conversationId,
      emoji: data.emoji.present ? data.emoji.value : this.emoji,
      reactedAt: data.reactedAt.present ? data.reactedAt.value : this.reactedAt,
    );
  }

  @override
  String toString() {
    return (StringBuffer('MessageReaction(')
          ..write('messageId: $messageId, ')
          ..write('reactorId: $reactorId, ')
          ..write('conversationId: $conversationId, ')
          ..write('emoji: $emoji, ')
          ..write('reactedAt: $reactedAt')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode =>
      Object.hash(messageId, reactorId, conversationId, emoji, reactedAt);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MessageReaction &&
          other.messageId == this.messageId &&
          other.reactorId == this.reactorId &&
          other.conversationId == this.conversationId &&
          other.emoji == this.emoji &&
          other.reactedAt == this.reactedAt);
}

class MessageReactionsCompanion extends UpdateCompanion<MessageReaction> {
  final Value<String> messageId;
  final Value<String> reactorId;
  final Value<String> conversationId;
  final Value<String> emoji;
  final Value<int> reactedAt;
  final Value<int> rowid;
  const MessageReactionsCompanion({
    this.messageId = const Value.absent(),
    this.reactorId = const Value.absent(),
    this.conversationId = const Value.absent(),
    this.emoji = const Value.absent(),
    this.reactedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  MessageReactionsCompanion.insert({
    required String messageId,
    required String reactorId,
    required String conversationId,
    required String emoji,
    required int reactedAt,
    this.rowid = const Value.absent(),
  }) : messageId = Value(messageId),
       reactorId = Value(reactorId),
       conversationId = Value(conversationId),
       emoji = Value(emoji),
       reactedAt = Value(reactedAt);
  static Insertable<MessageReaction> custom({
    Expression<String>? messageId,
    Expression<String>? reactorId,
    Expression<String>? conversationId,
    Expression<String>? emoji,
    Expression<int>? reactedAt,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (messageId != null) 'message_id': messageId,
      if (reactorId != null) 'reactor_id': reactorId,
      if (conversationId != null) 'conversation_id': conversationId,
      if (emoji != null) 'emoji': emoji,
      if (reactedAt != null) 'reacted_at': reactedAt,
      if (rowid != null) 'rowid': rowid,
    });
  }

  MessageReactionsCompanion copyWith({
    Value<String>? messageId,
    Value<String>? reactorId,
    Value<String>? conversationId,
    Value<String>? emoji,
    Value<int>? reactedAt,
    Value<int>? rowid,
  }) {
    return MessageReactionsCompanion(
      messageId: messageId ?? this.messageId,
      reactorId: reactorId ?? this.reactorId,
      conversationId: conversationId ?? this.conversationId,
      emoji: emoji ?? this.emoji,
      reactedAt: reactedAt ?? this.reactedAt,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (messageId.present) {
      map['message_id'] = Variable<String>(messageId.value);
    }
    if (reactorId.present) {
      map['reactor_id'] = Variable<String>(reactorId.value);
    }
    if (conversationId.present) {
      map['conversation_id'] = Variable<String>(conversationId.value);
    }
    if (emoji.present) {
      map['emoji'] = Variable<String>(emoji.value);
    }
    if (reactedAt.present) {
      map['reacted_at'] = Variable<int>(reactedAt.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('MessageReactionsCompanion(')
          ..write('messageId: $messageId, ')
          ..write('reactorId: $reactorId, ')
          ..write('conversationId: $conversationId, ')
          ..write('emoji: $emoji, ')
          ..write('reactedAt: $reactedAt, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $MessagePinsTable extends MessagePins
    with TableInfo<$MessagePinsTable, MessagePin> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $MessagePinsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _conversationIdMeta = const VerificationMeta(
    'conversationId',
  );
  @override
  late final GeneratedColumn<String> conversationId = GeneratedColumn<String>(
    'conversation_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _messageIdMeta = const VerificationMeta(
    'messageId',
  );
  @override
  late final GeneratedColumn<String> messageId = GeneratedColumn<String>(
    'message_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _pinnedMeta = const VerificationMeta('pinned');
  @override
  late final GeneratedColumn<bool> pinned = GeneratedColumn<bool>(
    'pinned',
    aliasedName,
    false,
    type: DriftSqlType.bool,
    requiredDuringInsert: true,
    defaultConstraints: GeneratedColumn.constraintIsAlways(
      'CHECK ("pinned" IN (0, 1))',
    ),
  );
  static const VerificationMeta _pinnedByMeta = const VerificationMeta(
    'pinnedBy',
  );
  @override
  late final GeneratedColumn<String> pinnedBy = GeneratedColumn<String>(
    'pinned_by',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _changedAtMeta = const VerificationMeta(
    'changedAt',
  );
  @override
  late final GeneratedColumn<int> changedAt = GeneratedColumn<int>(
    'changed_at',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [
    conversationId,
    messageId,
    pinned,
    pinnedBy,
    changedAt,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'message_pins';
  @override
  VerificationContext validateIntegrity(
    Insertable<MessagePin> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('conversation_id')) {
      context.handle(
        _conversationIdMeta,
        conversationId.isAcceptableOrUnknown(
          data['conversation_id']!,
          _conversationIdMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_conversationIdMeta);
    }
    if (data.containsKey('message_id')) {
      context.handle(
        _messageIdMeta,
        messageId.isAcceptableOrUnknown(data['message_id']!, _messageIdMeta),
      );
    } else if (isInserting) {
      context.missing(_messageIdMeta);
    }
    if (data.containsKey('pinned')) {
      context.handle(
        _pinnedMeta,
        pinned.isAcceptableOrUnknown(data['pinned']!, _pinnedMeta),
      );
    } else if (isInserting) {
      context.missing(_pinnedMeta);
    }
    if (data.containsKey('pinned_by')) {
      context.handle(
        _pinnedByMeta,
        pinnedBy.isAcceptableOrUnknown(data['pinned_by']!, _pinnedByMeta),
      );
    } else if (isInserting) {
      context.missing(_pinnedByMeta);
    }
    if (data.containsKey('changed_at')) {
      context.handle(
        _changedAtMeta,
        changedAt.isAcceptableOrUnknown(data['changed_at']!, _changedAtMeta),
      );
    } else if (isInserting) {
      context.missing(_changedAtMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {conversationId, messageId};
  @override
  MessagePin map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return MessagePin(
      conversationId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}conversation_id'],
      )!,
      messageId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}message_id'],
      )!,
      pinned: attachedDatabase.typeMapping.read(
        DriftSqlType.bool,
        data['${effectivePrefix}pinned'],
      )!,
      pinnedBy: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}pinned_by'],
      )!,
      changedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}changed_at'],
      )!,
    );
  }

  @override
  $MessagePinsTable createAlias(String alias) {
    return $MessagePinsTable(attachedDatabase, alias);
  }
}

class MessagePin extends DataClass implements Insertable<MessagePin> {
  /// Conversation the pin was sent in; a pin shows only there.
  final String conversationId;

  /// The pinned message ([Messages.id]); it may not have arrived yet.
  final String messageId;
  final bool pinned;

  /// IDENTITY of whoever pinned / unpinned last.
  final String pinnedBy;

  /// Sender's `createdAt` in milliseconds since epoch: last writer wins.
  final int changedAt;
  const MessagePin({
    required this.conversationId,
    required this.messageId,
    required this.pinned,
    required this.pinnedBy,
    required this.changedAt,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['conversation_id'] = Variable<String>(conversationId);
    map['message_id'] = Variable<String>(messageId);
    map['pinned'] = Variable<bool>(pinned);
    map['pinned_by'] = Variable<String>(pinnedBy);
    map['changed_at'] = Variable<int>(changedAt);
    return map;
  }

  MessagePinsCompanion toCompanion(bool nullToAbsent) {
    return MessagePinsCompanion(
      conversationId: Value(conversationId),
      messageId: Value(messageId),
      pinned: Value(pinned),
      pinnedBy: Value(pinnedBy),
      changedAt: Value(changedAt),
    );
  }

  factory MessagePin.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return MessagePin(
      conversationId: serializer.fromJson<String>(json['conversationId']),
      messageId: serializer.fromJson<String>(json['messageId']),
      pinned: serializer.fromJson<bool>(json['pinned']),
      pinnedBy: serializer.fromJson<String>(json['pinnedBy']),
      changedAt: serializer.fromJson<int>(json['changedAt']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'conversationId': serializer.toJson<String>(conversationId),
      'messageId': serializer.toJson<String>(messageId),
      'pinned': serializer.toJson<bool>(pinned),
      'pinnedBy': serializer.toJson<String>(pinnedBy),
      'changedAt': serializer.toJson<int>(changedAt),
    };
  }

  MessagePin copyWith({
    String? conversationId,
    String? messageId,
    bool? pinned,
    String? pinnedBy,
    int? changedAt,
  }) => MessagePin(
    conversationId: conversationId ?? this.conversationId,
    messageId: messageId ?? this.messageId,
    pinned: pinned ?? this.pinned,
    pinnedBy: pinnedBy ?? this.pinnedBy,
    changedAt: changedAt ?? this.changedAt,
  );
  MessagePin copyWithCompanion(MessagePinsCompanion data) {
    return MessagePin(
      conversationId: data.conversationId.present
          ? data.conversationId.value
          : this.conversationId,
      messageId: data.messageId.present ? data.messageId.value : this.messageId,
      pinned: data.pinned.present ? data.pinned.value : this.pinned,
      pinnedBy: data.pinnedBy.present ? data.pinnedBy.value : this.pinnedBy,
      changedAt: data.changedAt.present ? data.changedAt.value : this.changedAt,
    );
  }

  @override
  String toString() {
    return (StringBuffer('MessagePin(')
          ..write('conversationId: $conversationId, ')
          ..write('messageId: $messageId, ')
          ..write('pinned: $pinned, ')
          ..write('pinnedBy: $pinnedBy, ')
          ..write('changedAt: $changedAt')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode =>
      Object.hash(conversationId, messageId, pinned, pinnedBy, changedAt);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MessagePin &&
          other.conversationId == this.conversationId &&
          other.messageId == this.messageId &&
          other.pinned == this.pinned &&
          other.pinnedBy == this.pinnedBy &&
          other.changedAt == this.changedAt);
}

class MessagePinsCompanion extends UpdateCompanion<MessagePin> {
  final Value<String> conversationId;
  final Value<String> messageId;
  final Value<bool> pinned;
  final Value<String> pinnedBy;
  final Value<int> changedAt;
  final Value<int> rowid;
  const MessagePinsCompanion({
    this.conversationId = const Value.absent(),
    this.messageId = const Value.absent(),
    this.pinned = const Value.absent(),
    this.pinnedBy = const Value.absent(),
    this.changedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  MessagePinsCompanion.insert({
    required String conversationId,
    required String messageId,
    required bool pinned,
    required String pinnedBy,
    required int changedAt,
    this.rowid = const Value.absent(),
  }) : conversationId = Value(conversationId),
       messageId = Value(messageId),
       pinned = Value(pinned),
       pinnedBy = Value(pinnedBy),
       changedAt = Value(changedAt);
  static Insertable<MessagePin> custom({
    Expression<String>? conversationId,
    Expression<String>? messageId,
    Expression<bool>? pinned,
    Expression<String>? pinnedBy,
    Expression<int>? changedAt,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (conversationId != null) 'conversation_id': conversationId,
      if (messageId != null) 'message_id': messageId,
      if (pinned != null) 'pinned': pinned,
      if (pinnedBy != null) 'pinned_by': pinnedBy,
      if (changedAt != null) 'changed_at': changedAt,
      if (rowid != null) 'rowid': rowid,
    });
  }

  MessagePinsCompanion copyWith({
    Value<String>? conversationId,
    Value<String>? messageId,
    Value<bool>? pinned,
    Value<String>? pinnedBy,
    Value<int>? changedAt,
    Value<int>? rowid,
  }) {
    return MessagePinsCompanion(
      conversationId: conversationId ?? this.conversationId,
      messageId: messageId ?? this.messageId,
      pinned: pinned ?? this.pinned,
      pinnedBy: pinnedBy ?? this.pinnedBy,
      changedAt: changedAt ?? this.changedAt,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (conversationId.present) {
      map['conversation_id'] = Variable<String>(conversationId.value);
    }
    if (messageId.present) {
      map['message_id'] = Variable<String>(messageId.value);
    }
    if (pinned.present) {
      map['pinned'] = Variable<bool>(pinned.value);
    }
    if (pinnedBy.present) {
      map['pinned_by'] = Variable<String>(pinnedBy.value);
    }
    if (changedAt.present) {
      map['changed_at'] = Variable<int>(changedAt.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('MessagePinsCompanion(')
          ..write('conversationId: $conversationId, ')
          ..write('messageId: $messageId, ')
          ..write('pinned: $pinned, ')
          ..write('pinnedBy: $pinnedBy, ')
          ..write('changedAt: $changedAt, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $PollVotesTable extends PollVotes
    with TableInfo<$PollVotesTable, PollVote> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $PollVotesTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _pollIdMeta = const VerificationMeta('pollId');
  @override
  late final GeneratedColumn<String> pollId = GeneratedColumn<String>(
    'poll_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _voterIdMeta = const VerificationMeta(
    'voterId',
  );
  @override
  late final GeneratedColumn<String> voterId = GeneratedColumn<String>(
    'voter_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _conversationIdMeta = const VerificationMeta(
    'conversationId',
  );
  @override
  late final GeneratedColumn<String> conversationId = GeneratedColumn<String>(
    'conversation_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _optionsMeta = const VerificationMeta(
    'options',
  );
  @override
  late final GeneratedColumn<String> options = GeneratedColumn<String>(
    'options',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _votedAtMeta = const VerificationMeta(
    'votedAt',
  );
  @override
  late final GeneratedColumn<int> votedAt = GeneratedColumn<int>(
    'voted_at',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [
    pollId,
    voterId,
    conversationId,
    options,
    votedAt,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'poll_votes';
  @override
  VerificationContext validateIntegrity(
    Insertable<PollVote> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('poll_id')) {
      context.handle(
        _pollIdMeta,
        pollId.isAcceptableOrUnknown(data['poll_id']!, _pollIdMeta),
      );
    } else if (isInserting) {
      context.missing(_pollIdMeta);
    }
    if (data.containsKey('voter_id')) {
      context.handle(
        _voterIdMeta,
        voterId.isAcceptableOrUnknown(data['voter_id']!, _voterIdMeta),
      );
    } else if (isInserting) {
      context.missing(_voterIdMeta);
    }
    if (data.containsKey('conversation_id')) {
      context.handle(
        _conversationIdMeta,
        conversationId.isAcceptableOrUnknown(
          data['conversation_id']!,
          _conversationIdMeta,
        ),
      );
    } else if (isInserting) {
      context.missing(_conversationIdMeta);
    }
    if (data.containsKey('options')) {
      context.handle(
        _optionsMeta,
        options.isAcceptableOrUnknown(data['options']!, _optionsMeta),
      );
    } else if (isInserting) {
      context.missing(_optionsMeta);
    }
    if (data.containsKey('voted_at')) {
      context.handle(
        _votedAtMeta,
        votedAt.isAcceptableOrUnknown(data['voted_at']!, _votedAtMeta),
      );
    } else if (isInserting) {
      context.missing(_votedAtMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {pollId, voterId};
  @override
  PollVote map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return PollVote(
      pollId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}poll_id'],
      )!,
      voterId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}voter_id'],
      )!,
      conversationId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}conversation_id'],
      )!,
      options: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}options'],
      )!,
      votedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}voted_at'],
      )!,
    );
  }

  @override
  $PollVotesTable createAlias(String alias) {
    return $PollVotesTable(attachedDatabase, alias);
  }
}

class PollVote extends DataClass implements Insertable<PollVote> {
  /// The poll message ([Messages.id]).
  final String pollId;

  /// IDENTITY of the voter (a user's primary device id).
  final String voterId;

  /// Conversation the vote was sent in; counted only for a poll there.
  final String conversationId;

  /// JSON list of option indexes; '[]' = vote withdrawn (kept as a row so
  /// an older vote that arrives late cannot bring it back).
  final String options;

  /// Sender's `createdAt` in milliseconds since epoch: last writer wins.
  final int votedAt;
  const PollVote({
    required this.pollId,
    required this.voterId,
    required this.conversationId,
    required this.options,
    required this.votedAt,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['poll_id'] = Variable<String>(pollId);
    map['voter_id'] = Variable<String>(voterId);
    map['conversation_id'] = Variable<String>(conversationId);
    map['options'] = Variable<String>(options);
    map['voted_at'] = Variable<int>(votedAt);
    return map;
  }

  PollVotesCompanion toCompanion(bool nullToAbsent) {
    return PollVotesCompanion(
      pollId: Value(pollId),
      voterId: Value(voterId),
      conversationId: Value(conversationId),
      options: Value(options),
      votedAt: Value(votedAt),
    );
  }

  factory PollVote.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return PollVote(
      pollId: serializer.fromJson<String>(json['pollId']),
      voterId: serializer.fromJson<String>(json['voterId']),
      conversationId: serializer.fromJson<String>(json['conversationId']),
      options: serializer.fromJson<String>(json['options']),
      votedAt: serializer.fromJson<int>(json['votedAt']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'pollId': serializer.toJson<String>(pollId),
      'voterId': serializer.toJson<String>(voterId),
      'conversationId': serializer.toJson<String>(conversationId),
      'options': serializer.toJson<String>(options),
      'votedAt': serializer.toJson<int>(votedAt),
    };
  }

  PollVote copyWith({
    String? pollId,
    String? voterId,
    String? conversationId,
    String? options,
    int? votedAt,
  }) => PollVote(
    pollId: pollId ?? this.pollId,
    voterId: voterId ?? this.voterId,
    conversationId: conversationId ?? this.conversationId,
    options: options ?? this.options,
    votedAt: votedAt ?? this.votedAt,
  );
  PollVote copyWithCompanion(PollVotesCompanion data) {
    return PollVote(
      pollId: data.pollId.present ? data.pollId.value : this.pollId,
      voterId: data.voterId.present ? data.voterId.value : this.voterId,
      conversationId: data.conversationId.present
          ? data.conversationId.value
          : this.conversationId,
      options: data.options.present ? data.options.value : this.options,
      votedAt: data.votedAt.present ? data.votedAt.value : this.votedAt,
    );
  }

  @override
  String toString() {
    return (StringBuffer('PollVote(')
          ..write('pollId: $pollId, ')
          ..write('voterId: $voterId, ')
          ..write('conversationId: $conversationId, ')
          ..write('options: $options, ')
          ..write('votedAt: $votedAt')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode =>
      Object.hash(pollId, voterId, conversationId, options, votedAt);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PollVote &&
          other.pollId == this.pollId &&
          other.voterId == this.voterId &&
          other.conversationId == this.conversationId &&
          other.options == this.options &&
          other.votedAt == this.votedAt);
}

class PollVotesCompanion extends UpdateCompanion<PollVote> {
  final Value<String> pollId;
  final Value<String> voterId;
  final Value<String> conversationId;
  final Value<String> options;
  final Value<int> votedAt;
  final Value<int> rowid;
  const PollVotesCompanion({
    this.pollId = const Value.absent(),
    this.voterId = const Value.absent(),
    this.conversationId = const Value.absent(),
    this.options = const Value.absent(),
    this.votedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  PollVotesCompanion.insert({
    required String pollId,
    required String voterId,
    required String conversationId,
    required String options,
    required int votedAt,
    this.rowid = const Value.absent(),
  }) : pollId = Value(pollId),
       voterId = Value(voterId),
       conversationId = Value(conversationId),
       options = Value(options),
       votedAt = Value(votedAt);
  static Insertable<PollVote> custom({
    Expression<String>? pollId,
    Expression<String>? voterId,
    Expression<String>? conversationId,
    Expression<String>? options,
    Expression<int>? votedAt,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (pollId != null) 'poll_id': pollId,
      if (voterId != null) 'voter_id': voterId,
      if (conversationId != null) 'conversation_id': conversationId,
      if (options != null) 'options': options,
      if (votedAt != null) 'voted_at': votedAt,
      if (rowid != null) 'rowid': rowid,
    });
  }

  PollVotesCompanion copyWith({
    Value<String>? pollId,
    Value<String>? voterId,
    Value<String>? conversationId,
    Value<String>? options,
    Value<int>? votedAt,
    Value<int>? rowid,
  }) {
    return PollVotesCompanion(
      pollId: pollId ?? this.pollId,
      voterId: voterId ?? this.voterId,
      conversationId: conversationId ?? this.conversationId,
      options: options ?? this.options,
      votedAt: votedAt ?? this.votedAt,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (pollId.present) {
      map['poll_id'] = Variable<String>(pollId.value);
    }
    if (voterId.present) {
      map['voter_id'] = Variable<String>(voterId.value);
    }
    if (conversationId.present) {
      map['conversation_id'] = Variable<String>(conversationId.value);
    }
    if (options.present) {
      map['options'] = Variable<String>(options.value);
    }
    if (votedAt.present) {
      map['voted_at'] = Variable<int>(votedAt.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('PollVotesCompanion(')
          ..write('pollId: $pollId, ')
          ..write('voterId: $voterId, ')
          ..write('conversationId: $conversationId, ')
          ..write('options: $options, ')
          ..write('votedAt: $votedAt, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

abstract class _$AppDatabase extends GeneratedDatabase {
  _$AppDatabase(QueryExecutor e) : super(e);
  $AppDatabaseManager get managers => $AppDatabaseManager(this);
  late final $ContactsTable contacts = $ContactsTable(this);
  late final $ConversationsTable conversations = $ConversationsTable(this);
  late final $MessagesTable messages = $MessagesTable(this);
  late final $SignalSessionsTable signalSessions = $SignalSessionsTable(this);
  late final $BackupStateTable backupState = $BackupStateTable(this);
  late final $ChannelsTable channels = $ChannelsTable(this);
  late final $ChannelPostsTable channelPosts = $ChannelPostsTable(this);
  late final $BlockedChannelsTable blockedChannels = $BlockedChannelsTable(
    this,
  );
  late final $KnownDeviceListsTable knownDeviceLists = $KnownDeviceListsTable(
    this,
  );
  late final $KnownDeviceListMembersTable knownDeviceListMembers =
      $KnownDeviceListMembersTable(this);
  late final $MessageReactionsTable messageReactions = $MessageReactionsTable(
    this,
  );
  late final $MessagePinsTable messagePins = $MessagePinsTable(this);
  late final $PollVotesTable pollVotes = $PollVotesTable(this);
  @override
  Iterable<TableInfo<Table, Object?>> get allTables =>
      allSchemaEntities.whereType<TableInfo<Table, Object?>>();
  @override
  List<DatabaseSchemaEntity> get allSchemaEntities => [
    contacts,
    conversations,
    messages,
    signalSessions,
    backupState,
    channels,
    channelPosts,
    blockedChannels,
    knownDeviceLists,
    knownDeviceListMembers,
    messageReactions,
    messagePins,
    pollVotes,
  ];
}

typedef $$ContactsTableCreateCompanionBuilder =
    ContactsCompanion Function({
      required String deviceId,
      required String userHandle,
      Value<String?> displayName,
      required Uint8List identityKey,
      Value<bool> verified,
      required DateTime addedAt,
      Value<bool> isBot,
      Value<int> nameChangedAt,
      Value<int> rowid,
    });
typedef $$ContactsTableUpdateCompanionBuilder =
    ContactsCompanion Function({
      Value<String> deviceId,
      Value<String> userHandle,
      Value<String?> displayName,
      Value<Uint8List> identityKey,
      Value<bool> verified,
      Value<DateTime> addedAt,
      Value<bool> isBot,
      Value<int> nameChangedAt,
      Value<int> rowid,
    });

class $$ContactsTableFilterComposer
    extends Composer<_$AppDatabase, $ContactsTable> {
  $$ContactsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get deviceId => $composableBuilder(
    column: $table.deviceId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get userHandle => $composableBuilder(
    column: $table.userHandle,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get displayName => $composableBuilder(
    column: $table.displayName,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<Uint8List> get identityKey => $composableBuilder(
    column: $table.identityKey,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get verified => $composableBuilder(
    column: $table.verified,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get addedAt => $composableBuilder(
    column: $table.addedAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get isBot => $composableBuilder(
    column: $table.isBot,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get nameChangedAt => $composableBuilder(
    column: $table.nameChangedAt,
    builder: (column) => ColumnFilters(column),
  );
}

class $$ContactsTableOrderingComposer
    extends Composer<_$AppDatabase, $ContactsTable> {
  $$ContactsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get deviceId => $composableBuilder(
    column: $table.deviceId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get userHandle => $composableBuilder(
    column: $table.userHandle,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get displayName => $composableBuilder(
    column: $table.displayName,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<Uint8List> get identityKey => $composableBuilder(
    column: $table.identityKey,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get verified => $composableBuilder(
    column: $table.verified,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get addedAt => $composableBuilder(
    column: $table.addedAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get isBot => $composableBuilder(
    column: $table.isBot,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get nameChangedAt => $composableBuilder(
    column: $table.nameChangedAt,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$ContactsTableAnnotationComposer
    extends Composer<_$AppDatabase, $ContactsTable> {
  $$ContactsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get deviceId =>
      $composableBuilder(column: $table.deviceId, builder: (column) => column);

  GeneratedColumn<String> get userHandle => $composableBuilder(
    column: $table.userHandle,
    builder: (column) => column,
  );

  GeneratedColumn<String> get displayName => $composableBuilder(
    column: $table.displayName,
    builder: (column) => column,
  );

  GeneratedColumn<Uint8List> get identityKey => $composableBuilder(
    column: $table.identityKey,
    builder: (column) => column,
  );

  GeneratedColumn<bool> get verified =>
      $composableBuilder(column: $table.verified, builder: (column) => column);

  GeneratedColumn<DateTime> get addedAt =>
      $composableBuilder(column: $table.addedAt, builder: (column) => column);

  GeneratedColumn<bool> get isBot =>
      $composableBuilder(column: $table.isBot, builder: (column) => column);

  GeneratedColumn<int> get nameChangedAt => $composableBuilder(
    column: $table.nameChangedAt,
    builder: (column) => column,
  );
}

class $$ContactsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $ContactsTable,
          Contact,
          $$ContactsTableFilterComposer,
          $$ContactsTableOrderingComposer,
          $$ContactsTableAnnotationComposer,
          $$ContactsTableCreateCompanionBuilder,
          $$ContactsTableUpdateCompanionBuilder,
          (Contact, BaseReferences<_$AppDatabase, $ContactsTable, Contact>),
          Contact,
          PrefetchHooks Function()
        > {
  $$ContactsTableTableManager(_$AppDatabase db, $ContactsTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$ContactsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$ContactsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$ContactsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> deviceId = const Value.absent(),
                Value<String> userHandle = const Value.absent(),
                Value<String?> displayName = const Value.absent(),
                Value<Uint8List> identityKey = const Value.absent(),
                Value<bool> verified = const Value.absent(),
                Value<DateTime> addedAt = const Value.absent(),
                Value<bool> isBot = const Value.absent(),
                Value<int> nameChangedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ContactsCompanion(
                deviceId: deviceId,
                userHandle: userHandle,
                displayName: displayName,
                identityKey: identityKey,
                verified: verified,
                addedAt: addedAt,
                isBot: isBot,
                nameChangedAt: nameChangedAt,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String deviceId,
                required String userHandle,
                Value<String?> displayName = const Value.absent(),
                required Uint8List identityKey,
                Value<bool> verified = const Value.absent(),
                required DateTime addedAt,
                Value<bool> isBot = const Value.absent(),
                Value<int> nameChangedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ContactsCompanion.insert(
                deviceId: deviceId,
                userHandle: userHandle,
                displayName: displayName,
                identityKey: identityKey,
                verified: verified,
                addedAt: addedAt,
                isBot: isBot,
                nameChangedAt: nameChangedAt,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$ContactsTable, Contact>(table),
                  BaseReferences<_$AppDatabase, $ContactsTable, Contact>(
                    db,
                    table,
                    e,
                  ),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$ContactsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $ContactsTable,
      Contact,
      $$ContactsTableFilterComposer,
      $$ContactsTableOrderingComposer,
      $$ContactsTableAnnotationComposer,
      $$ContactsTableCreateCompanionBuilder,
      $$ContactsTableUpdateCompanionBuilder,
      (Contact, BaseReferences<_$AppDatabase, $ContactsTable, Contact>),
      Contact,
      PrefetchHooks Function()
    >;
typedef $$ConversationsTableCreateCompanionBuilder =
    ConversationsCompanion Function({
      required String id,
      required String type,
      Value<String?> title,
      Value<DateTime?> lastMessageAt,
      Value<int> unreadCount,
      Value<String?> organizationId,
      Value<String?> organizationName,
      Value<int> rowid,
    });
typedef $$ConversationsTableUpdateCompanionBuilder =
    ConversationsCompanion Function({
      Value<String> id,
      Value<String> type,
      Value<String?> title,
      Value<DateTime?> lastMessageAt,
      Value<int> unreadCount,
      Value<String?> organizationId,
      Value<String?> organizationName,
      Value<int> rowid,
    });

class $$ConversationsTableFilterComposer
    extends Composer<_$AppDatabase, $ConversationsTable> {
  $$ConversationsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get id => $composableBuilder(
    column: $table.id,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get type => $composableBuilder(
    column: $table.type,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get title => $composableBuilder(
    column: $table.title,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get lastMessageAt => $composableBuilder(
    column: $table.lastMessageAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get unreadCount => $composableBuilder(
    column: $table.unreadCount,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get organizationId => $composableBuilder(
    column: $table.organizationId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get organizationName => $composableBuilder(
    column: $table.organizationName,
    builder: (column) => ColumnFilters(column),
  );
}

class $$ConversationsTableOrderingComposer
    extends Composer<_$AppDatabase, $ConversationsTable> {
  $$ConversationsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get id => $composableBuilder(
    column: $table.id,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get type => $composableBuilder(
    column: $table.type,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get title => $composableBuilder(
    column: $table.title,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get lastMessageAt => $composableBuilder(
    column: $table.lastMessageAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get unreadCount => $composableBuilder(
    column: $table.unreadCount,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get organizationId => $composableBuilder(
    column: $table.organizationId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get organizationName => $composableBuilder(
    column: $table.organizationName,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$ConversationsTableAnnotationComposer
    extends Composer<_$AppDatabase, $ConversationsTable> {
  $$ConversationsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get id =>
      $composableBuilder(column: $table.id, builder: (column) => column);

  GeneratedColumn<String> get type =>
      $composableBuilder(column: $table.type, builder: (column) => column);

  GeneratedColumn<String> get title =>
      $composableBuilder(column: $table.title, builder: (column) => column);

  GeneratedColumn<DateTime> get lastMessageAt => $composableBuilder(
    column: $table.lastMessageAt,
    builder: (column) => column,
  );

  GeneratedColumn<int> get unreadCount => $composableBuilder(
    column: $table.unreadCount,
    builder: (column) => column,
  );

  GeneratedColumn<String> get organizationId => $composableBuilder(
    column: $table.organizationId,
    builder: (column) => column,
  );

  GeneratedColumn<String> get organizationName => $composableBuilder(
    column: $table.organizationName,
    builder: (column) => column,
  );
}

class $$ConversationsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $ConversationsTable,
          Conversation,
          $$ConversationsTableFilterComposer,
          $$ConversationsTableOrderingComposer,
          $$ConversationsTableAnnotationComposer,
          $$ConversationsTableCreateCompanionBuilder,
          $$ConversationsTableUpdateCompanionBuilder,
          (
            Conversation,
            BaseReferences<_$AppDatabase, $ConversationsTable, Conversation>,
          ),
          Conversation,
          PrefetchHooks Function()
        > {
  $$ConversationsTableTableManager(_$AppDatabase db, $ConversationsTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$ConversationsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$ConversationsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$ConversationsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> id = const Value.absent(),
                Value<String> type = const Value.absent(),
                Value<String?> title = const Value.absent(),
                Value<DateTime?> lastMessageAt = const Value.absent(),
                Value<int> unreadCount = const Value.absent(),
                Value<String?> organizationId = const Value.absent(),
                Value<String?> organizationName = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ConversationsCompanion(
                id: id,
                type: type,
                title: title,
                lastMessageAt: lastMessageAt,
                unreadCount: unreadCount,
                organizationId: organizationId,
                organizationName: organizationName,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String id,
                required String type,
                Value<String?> title = const Value.absent(),
                Value<DateTime?> lastMessageAt = const Value.absent(),
                Value<int> unreadCount = const Value.absent(),
                Value<String?> organizationId = const Value.absent(),
                Value<String?> organizationName = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ConversationsCompanion.insert(
                id: id,
                type: type,
                title: title,
                lastMessageAt: lastMessageAt,
                unreadCount: unreadCount,
                organizationId: organizationId,
                organizationName: organizationName,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$ConversationsTable, Conversation>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $ConversationsTable,
                    Conversation
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$ConversationsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $ConversationsTable,
      Conversation,
      $$ConversationsTableFilterComposer,
      $$ConversationsTableOrderingComposer,
      $$ConversationsTableAnnotationComposer,
      $$ConversationsTableCreateCompanionBuilder,
      $$ConversationsTableUpdateCompanionBuilder,
      (
        Conversation,
        BaseReferences<_$AppDatabase, $ConversationsTable, Conversation>,
      ),
      Conversation,
      PrefetchHooks Function()
    >;
typedef $$MessagesTableCreateCompanionBuilder =
    MessagesCompanion Function({
      required String id,
      required String conversationId,
      required String senderId,
      Value<String?> body,
      Value<String> type,
      Value<String?> attachmentPath,
      Value<String> status,
      required DateTime createdAt,
      Value<DateTime?> receivedAt,
      Value<String?> replyToId,
      Value<String?> replySenderId,
      Value<String?> replyPreview,
      Value<bool> forwarded,
      Value<bool> deleted,
      Value<DateTime?> editedAt,
      Value<String?> actionsJson,
      Value<int> rowid,
    });
typedef $$MessagesTableUpdateCompanionBuilder =
    MessagesCompanion Function({
      Value<String> id,
      Value<String> conversationId,
      Value<String> senderId,
      Value<String?> body,
      Value<String> type,
      Value<String?> attachmentPath,
      Value<String> status,
      Value<DateTime> createdAt,
      Value<DateTime?> receivedAt,
      Value<String?> replyToId,
      Value<String?> replySenderId,
      Value<String?> replyPreview,
      Value<bool> forwarded,
      Value<bool> deleted,
      Value<DateTime?> editedAt,
      Value<String?> actionsJson,
      Value<int> rowid,
    });

class $$MessagesTableFilterComposer
    extends Composer<_$AppDatabase, $MessagesTable> {
  $$MessagesTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get id => $composableBuilder(
    column: $table.id,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get senderId => $composableBuilder(
    column: $table.senderId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get body => $composableBuilder(
    column: $table.body,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get type => $composableBuilder(
    column: $table.type,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get attachmentPath => $composableBuilder(
    column: $table.attachmentPath,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get status => $composableBuilder(
    column: $table.status,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get createdAt => $composableBuilder(
    column: $table.createdAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get receivedAt => $composableBuilder(
    column: $table.receivedAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get replyToId => $composableBuilder(
    column: $table.replyToId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get replySenderId => $composableBuilder(
    column: $table.replySenderId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get replyPreview => $composableBuilder(
    column: $table.replyPreview,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get forwarded => $composableBuilder(
    column: $table.forwarded,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get deleted => $composableBuilder(
    column: $table.deleted,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get editedAt => $composableBuilder(
    column: $table.editedAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get actionsJson => $composableBuilder(
    column: $table.actionsJson,
    builder: (column) => ColumnFilters(column),
  );
}

class $$MessagesTableOrderingComposer
    extends Composer<_$AppDatabase, $MessagesTable> {
  $$MessagesTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get id => $composableBuilder(
    column: $table.id,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get senderId => $composableBuilder(
    column: $table.senderId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get body => $composableBuilder(
    column: $table.body,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get type => $composableBuilder(
    column: $table.type,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get attachmentPath => $composableBuilder(
    column: $table.attachmentPath,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get status => $composableBuilder(
    column: $table.status,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get createdAt => $composableBuilder(
    column: $table.createdAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get receivedAt => $composableBuilder(
    column: $table.receivedAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get replyToId => $composableBuilder(
    column: $table.replyToId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get replySenderId => $composableBuilder(
    column: $table.replySenderId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get replyPreview => $composableBuilder(
    column: $table.replyPreview,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get forwarded => $composableBuilder(
    column: $table.forwarded,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get deleted => $composableBuilder(
    column: $table.deleted,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get editedAt => $composableBuilder(
    column: $table.editedAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get actionsJson => $composableBuilder(
    column: $table.actionsJson,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$MessagesTableAnnotationComposer
    extends Composer<_$AppDatabase, $MessagesTable> {
  $$MessagesTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get id =>
      $composableBuilder(column: $table.id, builder: (column) => column);

  GeneratedColumn<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => column,
  );

  GeneratedColumn<String> get senderId =>
      $composableBuilder(column: $table.senderId, builder: (column) => column);

  GeneratedColumn<String> get body =>
      $composableBuilder(column: $table.body, builder: (column) => column);

  GeneratedColumn<String> get type =>
      $composableBuilder(column: $table.type, builder: (column) => column);

  GeneratedColumn<String> get attachmentPath => $composableBuilder(
    column: $table.attachmentPath,
    builder: (column) => column,
  );

  GeneratedColumn<String> get status =>
      $composableBuilder(column: $table.status, builder: (column) => column);

  GeneratedColumn<DateTime> get createdAt =>
      $composableBuilder(column: $table.createdAt, builder: (column) => column);

  GeneratedColumn<DateTime> get receivedAt => $composableBuilder(
    column: $table.receivedAt,
    builder: (column) => column,
  );

  GeneratedColumn<String> get replyToId =>
      $composableBuilder(column: $table.replyToId, builder: (column) => column);

  GeneratedColumn<String> get replySenderId => $composableBuilder(
    column: $table.replySenderId,
    builder: (column) => column,
  );

  GeneratedColumn<String> get replyPreview => $composableBuilder(
    column: $table.replyPreview,
    builder: (column) => column,
  );

  GeneratedColumn<bool> get forwarded =>
      $composableBuilder(column: $table.forwarded, builder: (column) => column);

  GeneratedColumn<bool> get deleted =>
      $composableBuilder(column: $table.deleted, builder: (column) => column);

  GeneratedColumn<DateTime> get editedAt =>
      $composableBuilder(column: $table.editedAt, builder: (column) => column);

  GeneratedColumn<String> get actionsJson => $composableBuilder(
    column: $table.actionsJson,
    builder: (column) => column,
  );
}

class $$MessagesTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $MessagesTable,
          Message,
          $$MessagesTableFilterComposer,
          $$MessagesTableOrderingComposer,
          $$MessagesTableAnnotationComposer,
          $$MessagesTableCreateCompanionBuilder,
          $$MessagesTableUpdateCompanionBuilder,
          (Message, BaseReferences<_$AppDatabase, $MessagesTable, Message>),
          Message,
          PrefetchHooks Function()
        > {
  $$MessagesTableTableManager(_$AppDatabase db, $MessagesTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$MessagesTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$MessagesTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$MessagesTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> id = const Value.absent(),
                Value<String> conversationId = const Value.absent(),
                Value<String> senderId = const Value.absent(),
                Value<String?> body = const Value.absent(),
                Value<String> type = const Value.absent(),
                Value<String?> attachmentPath = const Value.absent(),
                Value<String> status = const Value.absent(),
                Value<DateTime> createdAt = const Value.absent(),
                Value<DateTime?> receivedAt = const Value.absent(),
                Value<String?> replyToId = const Value.absent(),
                Value<String?> replySenderId = const Value.absent(),
                Value<String?> replyPreview = const Value.absent(),
                Value<bool> forwarded = const Value.absent(),
                Value<bool> deleted = const Value.absent(),
                Value<DateTime?> editedAt = const Value.absent(),
                Value<String?> actionsJson = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => MessagesCompanion(
                id: id,
                conversationId: conversationId,
                senderId: senderId,
                body: body,
                type: type,
                attachmentPath: attachmentPath,
                status: status,
                createdAt: createdAt,
                receivedAt: receivedAt,
                replyToId: replyToId,
                replySenderId: replySenderId,
                replyPreview: replyPreview,
                forwarded: forwarded,
                deleted: deleted,
                editedAt: editedAt,
                actionsJson: actionsJson,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String id,
                required String conversationId,
                required String senderId,
                Value<String?> body = const Value.absent(),
                Value<String> type = const Value.absent(),
                Value<String?> attachmentPath = const Value.absent(),
                Value<String> status = const Value.absent(),
                required DateTime createdAt,
                Value<DateTime?> receivedAt = const Value.absent(),
                Value<String?> replyToId = const Value.absent(),
                Value<String?> replySenderId = const Value.absent(),
                Value<String?> replyPreview = const Value.absent(),
                Value<bool> forwarded = const Value.absent(),
                Value<bool> deleted = const Value.absent(),
                Value<DateTime?> editedAt = const Value.absent(),
                Value<String?> actionsJson = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => MessagesCompanion.insert(
                id: id,
                conversationId: conversationId,
                senderId: senderId,
                body: body,
                type: type,
                attachmentPath: attachmentPath,
                status: status,
                createdAt: createdAt,
                receivedAt: receivedAt,
                replyToId: replyToId,
                replySenderId: replySenderId,
                replyPreview: replyPreview,
                forwarded: forwarded,
                deleted: deleted,
                editedAt: editedAt,
                actionsJson: actionsJson,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$MessagesTable, Message>(table),
                  BaseReferences<_$AppDatabase, $MessagesTable, Message>(
                    db,
                    table,
                    e,
                  ),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$MessagesTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $MessagesTable,
      Message,
      $$MessagesTableFilterComposer,
      $$MessagesTableOrderingComposer,
      $$MessagesTableAnnotationComposer,
      $$MessagesTableCreateCompanionBuilder,
      $$MessagesTableUpdateCompanionBuilder,
      (Message, BaseReferences<_$AppDatabase, $MessagesTable, Message>),
      Message,
      PrefetchHooks Function()
    >;
typedef $$SignalSessionsTableCreateCompanionBuilder =
    SignalSessionsCompanion Function({
      required String address,
      required Uint8List sessionData,
      Value<int> rowid,
    });
typedef $$SignalSessionsTableUpdateCompanionBuilder =
    SignalSessionsCompanion Function({
      Value<String> address,
      Value<Uint8List> sessionData,
      Value<int> rowid,
    });

class $$SignalSessionsTableFilterComposer
    extends Composer<_$AppDatabase, $SignalSessionsTable> {
  $$SignalSessionsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get address => $composableBuilder(
    column: $table.address,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<Uint8List> get sessionData => $composableBuilder(
    column: $table.sessionData,
    builder: (column) => ColumnFilters(column),
  );
}

class $$SignalSessionsTableOrderingComposer
    extends Composer<_$AppDatabase, $SignalSessionsTable> {
  $$SignalSessionsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get address => $composableBuilder(
    column: $table.address,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<Uint8List> get sessionData => $composableBuilder(
    column: $table.sessionData,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$SignalSessionsTableAnnotationComposer
    extends Composer<_$AppDatabase, $SignalSessionsTable> {
  $$SignalSessionsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get address =>
      $composableBuilder(column: $table.address, builder: (column) => column);

  GeneratedColumn<Uint8List> get sessionData => $composableBuilder(
    column: $table.sessionData,
    builder: (column) => column,
  );
}

class $$SignalSessionsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $SignalSessionsTable,
          SignalSession,
          $$SignalSessionsTableFilterComposer,
          $$SignalSessionsTableOrderingComposer,
          $$SignalSessionsTableAnnotationComposer,
          $$SignalSessionsTableCreateCompanionBuilder,
          $$SignalSessionsTableUpdateCompanionBuilder,
          (
            SignalSession,
            BaseReferences<_$AppDatabase, $SignalSessionsTable, SignalSession>,
          ),
          SignalSession,
          PrefetchHooks Function()
        > {
  $$SignalSessionsTableTableManager(
    _$AppDatabase db,
    $SignalSessionsTable table,
  ) : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$SignalSessionsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$SignalSessionsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$SignalSessionsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> address = const Value.absent(),
                Value<Uint8List> sessionData = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => SignalSessionsCompanion(
                address: address,
                sessionData: sessionData,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String address,
                required Uint8List sessionData,
                Value<int> rowid = const Value.absent(),
              }) => SignalSessionsCompanion.insert(
                address: address,
                sessionData: sessionData,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$SignalSessionsTable, SignalSession>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $SignalSessionsTable,
                    SignalSession
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$SignalSessionsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $SignalSessionsTable,
      SignalSession,
      $$SignalSessionsTableFilterComposer,
      $$SignalSessionsTableOrderingComposer,
      $$SignalSessionsTableAnnotationComposer,
      $$SignalSessionsTableCreateCompanionBuilder,
      $$SignalSessionsTableUpdateCompanionBuilder,
      (
        SignalSession,
        BaseReferences<_$AppDatabase, $SignalSessionsTable, SignalSession>,
      ),
      SignalSession,
      PrefetchHooks Function()
    >;
typedef $$BackupStateTableCreateCompanionBuilder =
    BackupStateCompanion Function({
      required String key,
      required String value,
      Value<int> rowid,
    });
typedef $$BackupStateTableUpdateCompanionBuilder =
    BackupStateCompanion Function({
      Value<String> key,
      Value<String> value,
      Value<int> rowid,
    });

class $$BackupStateTableFilterComposer
    extends Composer<_$AppDatabase, $BackupStateTable> {
  $$BackupStateTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get key => $composableBuilder(
    column: $table.key,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get value => $composableBuilder(
    column: $table.value,
    builder: (column) => ColumnFilters(column),
  );
}

class $$BackupStateTableOrderingComposer
    extends Composer<_$AppDatabase, $BackupStateTable> {
  $$BackupStateTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get key => $composableBuilder(
    column: $table.key,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get value => $composableBuilder(
    column: $table.value,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$BackupStateTableAnnotationComposer
    extends Composer<_$AppDatabase, $BackupStateTable> {
  $$BackupStateTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get key =>
      $composableBuilder(column: $table.key, builder: (column) => column);

  GeneratedColumn<String> get value =>
      $composableBuilder(column: $table.value, builder: (column) => column);
}

class $$BackupStateTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $BackupStateTable,
          BackupStateData,
          $$BackupStateTableFilterComposer,
          $$BackupStateTableOrderingComposer,
          $$BackupStateTableAnnotationComposer,
          $$BackupStateTableCreateCompanionBuilder,
          $$BackupStateTableUpdateCompanionBuilder,
          (
            BackupStateData,
            BaseReferences<_$AppDatabase, $BackupStateTable, BackupStateData>,
          ),
          BackupStateData,
          PrefetchHooks Function()
        > {
  $$BackupStateTableTableManager(_$AppDatabase db, $BackupStateTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$BackupStateTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$BackupStateTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$BackupStateTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> key = const Value.absent(),
                Value<String> value = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => BackupStateCompanion(key: key, value: value, rowid: rowid),
          createCompanionCallback:
              ({
                required String key,
                required String value,
                Value<int> rowid = const Value.absent(),
              }) => BackupStateCompanion.insert(
                key: key,
                value: value,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$BackupStateTable, BackupStateData>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $BackupStateTable,
                    BackupStateData
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$BackupStateTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $BackupStateTable,
      BackupStateData,
      $$BackupStateTableFilterComposer,
      $$BackupStateTableOrderingComposer,
      $$BackupStateTableAnnotationComposer,
      $$BackupStateTableCreateCompanionBuilder,
      $$BackupStateTableUpdateCompanionBuilder,
      (
        BackupStateData,
        BaseReferences<_$AppDatabase, $BackupStateTable, BackupStateData>,
      ),
      BackupStateData,
      PrefetchHooks Function()
    >;
typedef $$ChannelsTableCreateCompanionBuilder =
    ChannelsCompanion Function({
      required String channelId,
      required String handle,
      required String name,
      Value<String> description,
      Value<int> followerCount,
      Value<String?> role,
      Value<bool> isFollowing,
      Value<int> unreadCount,
      Value<String> status,
      Value<DateTime?> suspendedUntil,
      Value<int> rowid,
    });
typedef $$ChannelsTableUpdateCompanionBuilder =
    ChannelsCompanion Function({
      Value<String> channelId,
      Value<String> handle,
      Value<String> name,
      Value<String> description,
      Value<int> followerCount,
      Value<String?> role,
      Value<bool> isFollowing,
      Value<int> unreadCount,
      Value<String> status,
      Value<DateTime?> suspendedUntil,
      Value<int> rowid,
    });

class $$ChannelsTableFilterComposer
    extends Composer<_$AppDatabase, $ChannelsTable> {
  $$ChannelsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get channelId => $composableBuilder(
    column: $table.channelId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get handle => $composableBuilder(
    column: $table.handle,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get name => $composableBuilder(
    column: $table.name,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get description => $composableBuilder(
    column: $table.description,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get followerCount => $composableBuilder(
    column: $table.followerCount,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get role => $composableBuilder(
    column: $table.role,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get isFollowing => $composableBuilder(
    column: $table.isFollowing,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get unreadCount => $composableBuilder(
    column: $table.unreadCount,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get status => $composableBuilder(
    column: $table.status,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get suspendedUntil => $composableBuilder(
    column: $table.suspendedUntil,
    builder: (column) => ColumnFilters(column),
  );
}

class $$ChannelsTableOrderingComposer
    extends Composer<_$AppDatabase, $ChannelsTable> {
  $$ChannelsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get channelId => $composableBuilder(
    column: $table.channelId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get handle => $composableBuilder(
    column: $table.handle,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get name => $composableBuilder(
    column: $table.name,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get description => $composableBuilder(
    column: $table.description,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get followerCount => $composableBuilder(
    column: $table.followerCount,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get role => $composableBuilder(
    column: $table.role,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get isFollowing => $composableBuilder(
    column: $table.isFollowing,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get unreadCount => $composableBuilder(
    column: $table.unreadCount,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get status => $composableBuilder(
    column: $table.status,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get suspendedUntil => $composableBuilder(
    column: $table.suspendedUntil,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$ChannelsTableAnnotationComposer
    extends Composer<_$AppDatabase, $ChannelsTable> {
  $$ChannelsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get channelId =>
      $composableBuilder(column: $table.channelId, builder: (column) => column);

  GeneratedColumn<String> get handle =>
      $composableBuilder(column: $table.handle, builder: (column) => column);

  GeneratedColumn<String> get name =>
      $composableBuilder(column: $table.name, builder: (column) => column);

  GeneratedColumn<String> get description => $composableBuilder(
    column: $table.description,
    builder: (column) => column,
  );

  GeneratedColumn<int> get followerCount => $composableBuilder(
    column: $table.followerCount,
    builder: (column) => column,
  );

  GeneratedColumn<String> get role =>
      $composableBuilder(column: $table.role, builder: (column) => column);

  GeneratedColumn<bool> get isFollowing => $composableBuilder(
    column: $table.isFollowing,
    builder: (column) => column,
  );

  GeneratedColumn<int> get unreadCount => $composableBuilder(
    column: $table.unreadCount,
    builder: (column) => column,
  );

  GeneratedColumn<String> get status =>
      $composableBuilder(column: $table.status, builder: (column) => column);

  GeneratedColumn<DateTime> get suspendedUntil => $composableBuilder(
    column: $table.suspendedUntil,
    builder: (column) => column,
  );
}

class $$ChannelsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $ChannelsTable,
          Channel,
          $$ChannelsTableFilterComposer,
          $$ChannelsTableOrderingComposer,
          $$ChannelsTableAnnotationComposer,
          $$ChannelsTableCreateCompanionBuilder,
          $$ChannelsTableUpdateCompanionBuilder,
          (Channel, BaseReferences<_$AppDatabase, $ChannelsTable, Channel>),
          Channel,
          PrefetchHooks Function()
        > {
  $$ChannelsTableTableManager(_$AppDatabase db, $ChannelsTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$ChannelsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$ChannelsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$ChannelsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> channelId = const Value.absent(),
                Value<String> handle = const Value.absent(),
                Value<String> name = const Value.absent(),
                Value<String> description = const Value.absent(),
                Value<int> followerCount = const Value.absent(),
                Value<String?> role = const Value.absent(),
                Value<bool> isFollowing = const Value.absent(),
                Value<int> unreadCount = const Value.absent(),
                Value<String> status = const Value.absent(),
                Value<DateTime?> suspendedUntil = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ChannelsCompanion(
                channelId: channelId,
                handle: handle,
                name: name,
                description: description,
                followerCount: followerCount,
                role: role,
                isFollowing: isFollowing,
                unreadCount: unreadCount,
                status: status,
                suspendedUntil: suspendedUntil,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String channelId,
                required String handle,
                required String name,
                Value<String> description = const Value.absent(),
                Value<int> followerCount = const Value.absent(),
                Value<String?> role = const Value.absent(),
                Value<bool> isFollowing = const Value.absent(),
                Value<int> unreadCount = const Value.absent(),
                Value<String> status = const Value.absent(),
                Value<DateTime?> suspendedUntil = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ChannelsCompanion.insert(
                channelId: channelId,
                handle: handle,
                name: name,
                description: description,
                followerCount: followerCount,
                role: role,
                isFollowing: isFollowing,
                unreadCount: unreadCount,
                status: status,
                suspendedUntil: suspendedUntil,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$ChannelsTable, Channel>(table),
                  BaseReferences<_$AppDatabase, $ChannelsTable, Channel>(
                    db,
                    table,
                    e,
                  ),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$ChannelsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $ChannelsTable,
      Channel,
      $$ChannelsTableFilterComposer,
      $$ChannelsTableOrderingComposer,
      $$ChannelsTableAnnotationComposer,
      $$ChannelsTableCreateCompanionBuilder,
      $$ChannelsTableUpdateCompanionBuilder,
      (Channel, BaseReferences<_$AppDatabase, $ChannelsTable, Channel>),
      Channel,
      PrefetchHooks Function()
    >;
typedef $$ChannelPostsTableCreateCompanionBuilder =
    ChannelPostsCompanion Function({
      required String postId,
      required String channelId,
      required String kind,
      Value<String> body,
      Value<String?> attachmentBlobPath,
      required String createdAt,
      Value<String> reactions,
      Value<String?> myReaction,
      Value<String> pollVotes,
      Value<int?> myVote,
      Value<bool> byBot,
      Value<bool> publishedHere,
      Value<int> rowid,
    });
typedef $$ChannelPostsTableUpdateCompanionBuilder =
    ChannelPostsCompanion Function({
      Value<String> postId,
      Value<String> channelId,
      Value<String> kind,
      Value<String> body,
      Value<String?> attachmentBlobPath,
      Value<String> createdAt,
      Value<String> reactions,
      Value<String?> myReaction,
      Value<String> pollVotes,
      Value<int?> myVote,
      Value<bool> byBot,
      Value<bool> publishedHere,
      Value<int> rowid,
    });

class $$ChannelPostsTableFilterComposer
    extends Composer<_$AppDatabase, $ChannelPostsTable> {
  $$ChannelPostsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get postId => $composableBuilder(
    column: $table.postId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get channelId => $composableBuilder(
    column: $table.channelId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get kind => $composableBuilder(
    column: $table.kind,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get body => $composableBuilder(
    column: $table.body,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get attachmentBlobPath => $composableBuilder(
    column: $table.attachmentBlobPath,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get createdAt => $composableBuilder(
    column: $table.createdAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get reactions => $composableBuilder(
    column: $table.reactions,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get myReaction => $composableBuilder(
    column: $table.myReaction,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get pollVotes => $composableBuilder(
    column: $table.pollVotes,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get myVote => $composableBuilder(
    column: $table.myVote,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get byBot => $composableBuilder(
    column: $table.byBot,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get publishedHere => $composableBuilder(
    column: $table.publishedHere,
    builder: (column) => ColumnFilters(column),
  );
}

class $$ChannelPostsTableOrderingComposer
    extends Composer<_$AppDatabase, $ChannelPostsTable> {
  $$ChannelPostsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get postId => $composableBuilder(
    column: $table.postId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get channelId => $composableBuilder(
    column: $table.channelId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get kind => $composableBuilder(
    column: $table.kind,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get body => $composableBuilder(
    column: $table.body,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get attachmentBlobPath => $composableBuilder(
    column: $table.attachmentBlobPath,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get createdAt => $composableBuilder(
    column: $table.createdAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get reactions => $composableBuilder(
    column: $table.reactions,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get myReaction => $composableBuilder(
    column: $table.myReaction,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get pollVotes => $composableBuilder(
    column: $table.pollVotes,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get myVote => $composableBuilder(
    column: $table.myVote,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get byBot => $composableBuilder(
    column: $table.byBot,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get publishedHere => $composableBuilder(
    column: $table.publishedHere,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$ChannelPostsTableAnnotationComposer
    extends Composer<_$AppDatabase, $ChannelPostsTable> {
  $$ChannelPostsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get postId =>
      $composableBuilder(column: $table.postId, builder: (column) => column);

  GeneratedColumn<String> get channelId =>
      $composableBuilder(column: $table.channelId, builder: (column) => column);

  GeneratedColumn<String> get kind =>
      $composableBuilder(column: $table.kind, builder: (column) => column);

  GeneratedColumn<String> get body =>
      $composableBuilder(column: $table.body, builder: (column) => column);

  GeneratedColumn<String> get attachmentBlobPath => $composableBuilder(
    column: $table.attachmentBlobPath,
    builder: (column) => column,
  );

  GeneratedColumn<String> get createdAt =>
      $composableBuilder(column: $table.createdAt, builder: (column) => column);

  GeneratedColumn<String> get reactions =>
      $composableBuilder(column: $table.reactions, builder: (column) => column);

  GeneratedColumn<String> get myReaction => $composableBuilder(
    column: $table.myReaction,
    builder: (column) => column,
  );

  GeneratedColumn<String> get pollVotes =>
      $composableBuilder(column: $table.pollVotes, builder: (column) => column);

  GeneratedColumn<int> get myVote =>
      $composableBuilder(column: $table.myVote, builder: (column) => column);

  GeneratedColumn<bool> get byBot =>
      $composableBuilder(column: $table.byBot, builder: (column) => column);

  GeneratedColumn<bool> get publishedHere => $composableBuilder(
    column: $table.publishedHere,
    builder: (column) => column,
  );
}

class $$ChannelPostsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $ChannelPostsTable,
          ChannelPost,
          $$ChannelPostsTableFilterComposer,
          $$ChannelPostsTableOrderingComposer,
          $$ChannelPostsTableAnnotationComposer,
          $$ChannelPostsTableCreateCompanionBuilder,
          $$ChannelPostsTableUpdateCompanionBuilder,
          (
            ChannelPost,
            BaseReferences<_$AppDatabase, $ChannelPostsTable, ChannelPost>,
          ),
          ChannelPost,
          PrefetchHooks Function()
        > {
  $$ChannelPostsTableTableManager(_$AppDatabase db, $ChannelPostsTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$ChannelPostsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$ChannelPostsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$ChannelPostsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> postId = const Value.absent(),
                Value<String> channelId = const Value.absent(),
                Value<String> kind = const Value.absent(),
                Value<String> body = const Value.absent(),
                Value<String?> attachmentBlobPath = const Value.absent(),
                Value<String> createdAt = const Value.absent(),
                Value<String> reactions = const Value.absent(),
                Value<String?> myReaction = const Value.absent(),
                Value<String> pollVotes = const Value.absent(),
                Value<int?> myVote = const Value.absent(),
                Value<bool> byBot = const Value.absent(),
                Value<bool> publishedHere = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ChannelPostsCompanion(
                postId: postId,
                channelId: channelId,
                kind: kind,
                body: body,
                attachmentBlobPath: attachmentBlobPath,
                createdAt: createdAt,
                reactions: reactions,
                myReaction: myReaction,
                pollVotes: pollVotes,
                myVote: myVote,
                byBot: byBot,
                publishedHere: publishedHere,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String postId,
                required String channelId,
                required String kind,
                Value<String> body = const Value.absent(),
                Value<String?> attachmentBlobPath = const Value.absent(),
                required String createdAt,
                Value<String> reactions = const Value.absent(),
                Value<String?> myReaction = const Value.absent(),
                Value<String> pollVotes = const Value.absent(),
                Value<int?> myVote = const Value.absent(),
                Value<bool> byBot = const Value.absent(),
                Value<bool> publishedHere = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => ChannelPostsCompanion.insert(
                postId: postId,
                channelId: channelId,
                kind: kind,
                body: body,
                attachmentBlobPath: attachmentBlobPath,
                createdAt: createdAt,
                reactions: reactions,
                myReaction: myReaction,
                pollVotes: pollVotes,
                myVote: myVote,
                byBot: byBot,
                publishedHere: publishedHere,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$ChannelPostsTable, ChannelPost>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $ChannelPostsTable,
                    ChannelPost
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$ChannelPostsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $ChannelPostsTable,
      ChannelPost,
      $$ChannelPostsTableFilterComposer,
      $$ChannelPostsTableOrderingComposer,
      $$ChannelPostsTableAnnotationComposer,
      $$ChannelPostsTableCreateCompanionBuilder,
      $$ChannelPostsTableUpdateCompanionBuilder,
      (
        ChannelPost,
        BaseReferences<_$AppDatabase, $ChannelPostsTable, ChannelPost>,
      ),
      ChannelPost,
      PrefetchHooks Function()
    >;
typedef $$BlockedChannelsTableCreateCompanionBuilder =
    BlockedChannelsCompanion Function({
      required String channelId,
      required String handle,
      required String name,
      required DateTime blockedAt,
      Value<int> rowid,
    });
typedef $$BlockedChannelsTableUpdateCompanionBuilder =
    BlockedChannelsCompanion Function({
      Value<String> channelId,
      Value<String> handle,
      Value<String> name,
      Value<DateTime> blockedAt,
      Value<int> rowid,
    });

class $$BlockedChannelsTableFilterComposer
    extends Composer<_$AppDatabase, $BlockedChannelsTable> {
  $$BlockedChannelsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get channelId => $composableBuilder(
    column: $table.channelId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get handle => $composableBuilder(
    column: $table.handle,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get name => $composableBuilder(
    column: $table.name,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<DateTime> get blockedAt => $composableBuilder(
    column: $table.blockedAt,
    builder: (column) => ColumnFilters(column),
  );
}

class $$BlockedChannelsTableOrderingComposer
    extends Composer<_$AppDatabase, $BlockedChannelsTable> {
  $$BlockedChannelsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get channelId => $composableBuilder(
    column: $table.channelId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get handle => $composableBuilder(
    column: $table.handle,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get name => $composableBuilder(
    column: $table.name,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<DateTime> get blockedAt => $composableBuilder(
    column: $table.blockedAt,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$BlockedChannelsTableAnnotationComposer
    extends Composer<_$AppDatabase, $BlockedChannelsTable> {
  $$BlockedChannelsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get channelId =>
      $composableBuilder(column: $table.channelId, builder: (column) => column);

  GeneratedColumn<String> get handle =>
      $composableBuilder(column: $table.handle, builder: (column) => column);

  GeneratedColumn<String> get name =>
      $composableBuilder(column: $table.name, builder: (column) => column);

  GeneratedColumn<DateTime> get blockedAt =>
      $composableBuilder(column: $table.blockedAt, builder: (column) => column);
}

class $$BlockedChannelsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $BlockedChannelsTable,
          BlockedChannel,
          $$BlockedChannelsTableFilterComposer,
          $$BlockedChannelsTableOrderingComposer,
          $$BlockedChannelsTableAnnotationComposer,
          $$BlockedChannelsTableCreateCompanionBuilder,
          $$BlockedChannelsTableUpdateCompanionBuilder,
          (
            BlockedChannel,
            BaseReferences<
              _$AppDatabase,
              $BlockedChannelsTable,
              BlockedChannel
            >,
          ),
          BlockedChannel,
          PrefetchHooks Function()
        > {
  $$BlockedChannelsTableTableManager(
    _$AppDatabase db,
    $BlockedChannelsTable table,
  ) : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$BlockedChannelsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$BlockedChannelsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$BlockedChannelsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> channelId = const Value.absent(),
                Value<String> handle = const Value.absent(),
                Value<String> name = const Value.absent(),
                Value<DateTime> blockedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => BlockedChannelsCompanion(
                channelId: channelId,
                handle: handle,
                name: name,
                blockedAt: blockedAt,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String channelId,
                required String handle,
                required String name,
                required DateTime blockedAt,
                Value<int> rowid = const Value.absent(),
              }) => BlockedChannelsCompanion.insert(
                channelId: channelId,
                handle: handle,
                name: name,
                blockedAt: blockedAt,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$BlockedChannelsTable, BlockedChannel>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $BlockedChannelsTable,
                    BlockedChannel
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$BlockedChannelsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $BlockedChannelsTable,
      BlockedChannel,
      $$BlockedChannelsTableFilterComposer,
      $$BlockedChannelsTableOrderingComposer,
      $$BlockedChannelsTableAnnotationComposer,
      $$BlockedChannelsTableCreateCompanionBuilder,
      $$BlockedChannelsTableUpdateCompanionBuilder,
      (
        BlockedChannel,
        BaseReferences<_$AppDatabase, $BlockedChannelsTable, BlockedChannel>,
      ),
      BlockedChannel,
      PrefetchHooks Function()
    >;
typedef $$KnownDeviceListsTableCreateCompanionBuilder =
    KnownDeviceListsCompanion Function({
      required String primaryDeviceId,
      required int version,
      required String payload,
      required String signature,
      Value<int> rowid,
    });
typedef $$KnownDeviceListsTableUpdateCompanionBuilder =
    KnownDeviceListsCompanion Function({
      Value<String> primaryDeviceId,
      Value<int> version,
      Value<String> payload,
      Value<String> signature,
      Value<int> rowid,
    });

class $$KnownDeviceListsTableFilterComposer
    extends Composer<_$AppDatabase, $KnownDeviceListsTable> {
  $$KnownDeviceListsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get primaryDeviceId => $composableBuilder(
    column: $table.primaryDeviceId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get version => $composableBuilder(
    column: $table.version,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get payload => $composableBuilder(
    column: $table.payload,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get signature => $composableBuilder(
    column: $table.signature,
    builder: (column) => ColumnFilters(column),
  );
}

class $$KnownDeviceListsTableOrderingComposer
    extends Composer<_$AppDatabase, $KnownDeviceListsTable> {
  $$KnownDeviceListsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get primaryDeviceId => $composableBuilder(
    column: $table.primaryDeviceId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get version => $composableBuilder(
    column: $table.version,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get payload => $composableBuilder(
    column: $table.payload,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get signature => $composableBuilder(
    column: $table.signature,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$KnownDeviceListsTableAnnotationComposer
    extends Composer<_$AppDatabase, $KnownDeviceListsTable> {
  $$KnownDeviceListsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get primaryDeviceId => $composableBuilder(
    column: $table.primaryDeviceId,
    builder: (column) => column,
  );

  GeneratedColumn<int> get version =>
      $composableBuilder(column: $table.version, builder: (column) => column);

  GeneratedColumn<String> get payload =>
      $composableBuilder(column: $table.payload, builder: (column) => column);

  GeneratedColumn<String> get signature =>
      $composableBuilder(column: $table.signature, builder: (column) => column);
}

class $$KnownDeviceListsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $KnownDeviceListsTable,
          KnownDeviceList,
          $$KnownDeviceListsTableFilterComposer,
          $$KnownDeviceListsTableOrderingComposer,
          $$KnownDeviceListsTableAnnotationComposer,
          $$KnownDeviceListsTableCreateCompanionBuilder,
          $$KnownDeviceListsTableUpdateCompanionBuilder,
          (
            KnownDeviceList,
            BaseReferences<
              _$AppDatabase,
              $KnownDeviceListsTable,
              KnownDeviceList
            >,
          ),
          KnownDeviceList,
          PrefetchHooks Function()
        > {
  $$KnownDeviceListsTableTableManager(
    _$AppDatabase db,
    $KnownDeviceListsTable table,
  ) : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$KnownDeviceListsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$KnownDeviceListsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$KnownDeviceListsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> primaryDeviceId = const Value.absent(),
                Value<int> version = const Value.absent(),
                Value<String> payload = const Value.absent(),
                Value<String> signature = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => KnownDeviceListsCompanion(
                primaryDeviceId: primaryDeviceId,
                version: version,
                payload: payload,
                signature: signature,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String primaryDeviceId,
                required int version,
                required String payload,
                required String signature,
                Value<int> rowid = const Value.absent(),
              }) => KnownDeviceListsCompanion.insert(
                primaryDeviceId: primaryDeviceId,
                version: version,
                payload: payload,
                signature: signature,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$KnownDeviceListsTable, KnownDeviceList>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $KnownDeviceListsTable,
                    KnownDeviceList
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$KnownDeviceListsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $KnownDeviceListsTable,
      KnownDeviceList,
      $$KnownDeviceListsTableFilterComposer,
      $$KnownDeviceListsTableOrderingComposer,
      $$KnownDeviceListsTableAnnotationComposer,
      $$KnownDeviceListsTableCreateCompanionBuilder,
      $$KnownDeviceListsTableUpdateCompanionBuilder,
      (
        KnownDeviceList,
        BaseReferences<_$AppDatabase, $KnownDeviceListsTable, KnownDeviceList>,
      ),
      KnownDeviceList,
      PrefetchHooks Function()
    >;
typedef $$KnownDeviceListMembersTableCreateCompanionBuilder =
    KnownDeviceListMembersCompanion Function({
      required String deviceId,
      required String primaryDeviceId,
      Value<int> rowid,
    });
typedef $$KnownDeviceListMembersTableUpdateCompanionBuilder =
    KnownDeviceListMembersCompanion Function({
      Value<String> deviceId,
      Value<String> primaryDeviceId,
      Value<int> rowid,
    });

class $$KnownDeviceListMembersTableFilterComposer
    extends Composer<_$AppDatabase, $KnownDeviceListMembersTable> {
  $$KnownDeviceListMembersTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get deviceId => $composableBuilder(
    column: $table.deviceId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get primaryDeviceId => $composableBuilder(
    column: $table.primaryDeviceId,
    builder: (column) => ColumnFilters(column),
  );
}

class $$KnownDeviceListMembersTableOrderingComposer
    extends Composer<_$AppDatabase, $KnownDeviceListMembersTable> {
  $$KnownDeviceListMembersTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get deviceId => $composableBuilder(
    column: $table.deviceId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get primaryDeviceId => $composableBuilder(
    column: $table.primaryDeviceId,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$KnownDeviceListMembersTableAnnotationComposer
    extends Composer<_$AppDatabase, $KnownDeviceListMembersTable> {
  $$KnownDeviceListMembersTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get deviceId =>
      $composableBuilder(column: $table.deviceId, builder: (column) => column);

  GeneratedColumn<String> get primaryDeviceId => $composableBuilder(
    column: $table.primaryDeviceId,
    builder: (column) => column,
  );
}

class $$KnownDeviceListMembersTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $KnownDeviceListMembersTable,
          KnownDeviceListMember,
          $$KnownDeviceListMembersTableFilterComposer,
          $$KnownDeviceListMembersTableOrderingComposer,
          $$KnownDeviceListMembersTableAnnotationComposer,
          $$KnownDeviceListMembersTableCreateCompanionBuilder,
          $$KnownDeviceListMembersTableUpdateCompanionBuilder,
          (
            KnownDeviceListMember,
            BaseReferences<
              _$AppDatabase,
              $KnownDeviceListMembersTable,
              KnownDeviceListMember
            >,
          ),
          KnownDeviceListMember,
          PrefetchHooks Function()
        > {
  $$KnownDeviceListMembersTableTableManager(
    _$AppDatabase db,
    $KnownDeviceListMembersTable table,
  ) : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$KnownDeviceListMembersTableFilterComposer(
                $db: db,
                $table: table,
              ),
          createOrderingComposer: () =>
              $$KnownDeviceListMembersTableOrderingComposer(
                $db: db,
                $table: table,
              ),
          createComputedFieldComposer: () =>
              $$KnownDeviceListMembersTableAnnotationComposer(
                $db: db,
                $table: table,
              ),
          updateCompanionCallback:
              ({
                Value<String> deviceId = const Value.absent(),
                Value<String> primaryDeviceId = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => KnownDeviceListMembersCompanion(
                deviceId: deviceId,
                primaryDeviceId: primaryDeviceId,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String deviceId,
                required String primaryDeviceId,
                Value<int> rowid = const Value.absent(),
              }) => KnownDeviceListMembersCompanion.insert(
                deviceId: deviceId,
                primaryDeviceId: primaryDeviceId,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<
                    $KnownDeviceListMembersTable,
                    KnownDeviceListMember
                  >(table),
                  BaseReferences<
                    _$AppDatabase,
                    $KnownDeviceListMembersTable,
                    KnownDeviceListMember
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$KnownDeviceListMembersTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $KnownDeviceListMembersTable,
      KnownDeviceListMember,
      $$KnownDeviceListMembersTableFilterComposer,
      $$KnownDeviceListMembersTableOrderingComposer,
      $$KnownDeviceListMembersTableAnnotationComposer,
      $$KnownDeviceListMembersTableCreateCompanionBuilder,
      $$KnownDeviceListMembersTableUpdateCompanionBuilder,
      (
        KnownDeviceListMember,
        BaseReferences<
          _$AppDatabase,
          $KnownDeviceListMembersTable,
          KnownDeviceListMember
        >,
      ),
      KnownDeviceListMember,
      PrefetchHooks Function()
    >;
typedef $$MessageReactionsTableCreateCompanionBuilder =
    MessageReactionsCompanion Function({
      required String messageId,
      required String reactorId,
      required String conversationId,
      required String emoji,
      required int reactedAt,
      Value<int> rowid,
    });
typedef $$MessageReactionsTableUpdateCompanionBuilder =
    MessageReactionsCompanion Function({
      Value<String> messageId,
      Value<String> reactorId,
      Value<String> conversationId,
      Value<String> emoji,
      Value<int> reactedAt,
      Value<int> rowid,
    });

class $$MessageReactionsTableFilterComposer
    extends Composer<_$AppDatabase, $MessageReactionsTable> {
  $$MessageReactionsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get messageId => $composableBuilder(
    column: $table.messageId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get reactorId => $composableBuilder(
    column: $table.reactorId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get emoji => $composableBuilder(
    column: $table.emoji,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get reactedAt => $composableBuilder(
    column: $table.reactedAt,
    builder: (column) => ColumnFilters(column),
  );
}

class $$MessageReactionsTableOrderingComposer
    extends Composer<_$AppDatabase, $MessageReactionsTable> {
  $$MessageReactionsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get messageId => $composableBuilder(
    column: $table.messageId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get reactorId => $composableBuilder(
    column: $table.reactorId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get emoji => $composableBuilder(
    column: $table.emoji,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get reactedAt => $composableBuilder(
    column: $table.reactedAt,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$MessageReactionsTableAnnotationComposer
    extends Composer<_$AppDatabase, $MessageReactionsTable> {
  $$MessageReactionsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get messageId =>
      $composableBuilder(column: $table.messageId, builder: (column) => column);

  GeneratedColumn<String> get reactorId =>
      $composableBuilder(column: $table.reactorId, builder: (column) => column);

  GeneratedColumn<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => column,
  );

  GeneratedColumn<String> get emoji =>
      $composableBuilder(column: $table.emoji, builder: (column) => column);

  GeneratedColumn<int> get reactedAt =>
      $composableBuilder(column: $table.reactedAt, builder: (column) => column);
}

class $$MessageReactionsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $MessageReactionsTable,
          MessageReaction,
          $$MessageReactionsTableFilterComposer,
          $$MessageReactionsTableOrderingComposer,
          $$MessageReactionsTableAnnotationComposer,
          $$MessageReactionsTableCreateCompanionBuilder,
          $$MessageReactionsTableUpdateCompanionBuilder,
          (
            MessageReaction,
            BaseReferences<
              _$AppDatabase,
              $MessageReactionsTable,
              MessageReaction
            >,
          ),
          MessageReaction,
          PrefetchHooks Function()
        > {
  $$MessageReactionsTableTableManager(
    _$AppDatabase db,
    $MessageReactionsTable table,
  ) : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$MessageReactionsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$MessageReactionsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$MessageReactionsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> messageId = const Value.absent(),
                Value<String> reactorId = const Value.absent(),
                Value<String> conversationId = const Value.absent(),
                Value<String> emoji = const Value.absent(),
                Value<int> reactedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => MessageReactionsCompanion(
                messageId: messageId,
                reactorId: reactorId,
                conversationId: conversationId,
                emoji: emoji,
                reactedAt: reactedAt,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String messageId,
                required String reactorId,
                required String conversationId,
                required String emoji,
                required int reactedAt,
                Value<int> rowid = const Value.absent(),
              }) => MessageReactionsCompanion.insert(
                messageId: messageId,
                reactorId: reactorId,
                conversationId: conversationId,
                emoji: emoji,
                reactedAt: reactedAt,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$MessageReactionsTable, MessageReaction>(table),
                  BaseReferences<
                    _$AppDatabase,
                    $MessageReactionsTable,
                    MessageReaction
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$MessageReactionsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $MessageReactionsTable,
      MessageReaction,
      $$MessageReactionsTableFilterComposer,
      $$MessageReactionsTableOrderingComposer,
      $$MessageReactionsTableAnnotationComposer,
      $$MessageReactionsTableCreateCompanionBuilder,
      $$MessageReactionsTableUpdateCompanionBuilder,
      (
        MessageReaction,
        BaseReferences<_$AppDatabase, $MessageReactionsTable, MessageReaction>,
      ),
      MessageReaction,
      PrefetchHooks Function()
    >;
typedef $$MessagePinsTableCreateCompanionBuilder =
    MessagePinsCompanion Function({
      required String conversationId,
      required String messageId,
      required bool pinned,
      required String pinnedBy,
      required int changedAt,
      Value<int> rowid,
    });
typedef $$MessagePinsTableUpdateCompanionBuilder =
    MessagePinsCompanion Function({
      Value<String> conversationId,
      Value<String> messageId,
      Value<bool> pinned,
      Value<String> pinnedBy,
      Value<int> changedAt,
      Value<int> rowid,
    });

class $$MessagePinsTableFilterComposer
    extends Composer<_$AppDatabase, $MessagePinsTable> {
  $$MessagePinsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get messageId => $composableBuilder(
    column: $table.messageId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<bool> get pinned => $composableBuilder(
    column: $table.pinned,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get pinnedBy => $composableBuilder(
    column: $table.pinnedBy,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get changedAt => $composableBuilder(
    column: $table.changedAt,
    builder: (column) => ColumnFilters(column),
  );
}

class $$MessagePinsTableOrderingComposer
    extends Composer<_$AppDatabase, $MessagePinsTable> {
  $$MessagePinsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get messageId => $composableBuilder(
    column: $table.messageId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<bool> get pinned => $composableBuilder(
    column: $table.pinned,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get pinnedBy => $composableBuilder(
    column: $table.pinnedBy,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get changedAt => $composableBuilder(
    column: $table.changedAt,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$MessagePinsTableAnnotationComposer
    extends Composer<_$AppDatabase, $MessagePinsTable> {
  $$MessagePinsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => column,
  );

  GeneratedColumn<String> get messageId =>
      $composableBuilder(column: $table.messageId, builder: (column) => column);

  GeneratedColumn<bool> get pinned =>
      $composableBuilder(column: $table.pinned, builder: (column) => column);

  GeneratedColumn<String> get pinnedBy =>
      $composableBuilder(column: $table.pinnedBy, builder: (column) => column);

  GeneratedColumn<int> get changedAt =>
      $composableBuilder(column: $table.changedAt, builder: (column) => column);
}

class $$MessagePinsTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $MessagePinsTable,
          MessagePin,
          $$MessagePinsTableFilterComposer,
          $$MessagePinsTableOrderingComposer,
          $$MessagePinsTableAnnotationComposer,
          $$MessagePinsTableCreateCompanionBuilder,
          $$MessagePinsTableUpdateCompanionBuilder,
          (
            MessagePin,
            BaseReferences<_$AppDatabase, $MessagePinsTable, MessagePin>,
          ),
          MessagePin,
          PrefetchHooks Function()
        > {
  $$MessagePinsTableTableManager(_$AppDatabase db, $MessagePinsTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$MessagePinsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$MessagePinsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$MessagePinsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> conversationId = const Value.absent(),
                Value<String> messageId = const Value.absent(),
                Value<bool> pinned = const Value.absent(),
                Value<String> pinnedBy = const Value.absent(),
                Value<int> changedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => MessagePinsCompanion(
                conversationId: conversationId,
                messageId: messageId,
                pinned: pinned,
                pinnedBy: pinnedBy,
                changedAt: changedAt,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String conversationId,
                required String messageId,
                required bool pinned,
                required String pinnedBy,
                required int changedAt,
                Value<int> rowid = const Value.absent(),
              }) => MessagePinsCompanion.insert(
                conversationId: conversationId,
                messageId: messageId,
                pinned: pinned,
                pinnedBy: pinnedBy,
                changedAt: changedAt,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$MessagePinsTable, MessagePin>(table),
                  BaseReferences<_$AppDatabase, $MessagePinsTable, MessagePin>(
                    db,
                    table,
                    e,
                  ),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$MessagePinsTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $MessagePinsTable,
      MessagePin,
      $$MessagePinsTableFilterComposer,
      $$MessagePinsTableOrderingComposer,
      $$MessagePinsTableAnnotationComposer,
      $$MessagePinsTableCreateCompanionBuilder,
      $$MessagePinsTableUpdateCompanionBuilder,
      (
        MessagePin,
        BaseReferences<_$AppDatabase, $MessagePinsTable, MessagePin>,
      ),
      MessagePin,
      PrefetchHooks Function()
    >;
typedef $$PollVotesTableCreateCompanionBuilder =
    PollVotesCompanion Function({
      required String pollId,
      required String voterId,
      required String conversationId,
      required String options,
      required int votedAt,
      Value<int> rowid,
    });
typedef $$PollVotesTableUpdateCompanionBuilder =
    PollVotesCompanion Function({
      Value<String> pollId,
      Value<String> voterId,
      Value<String> conversationId,
      Value<String> options,
      Value<int> votedAt,
      Value<int> rowid,
    });

class $$PollVotesTableFilterComposer
    extends Composer<_$AppDatabase, $PollVotesTable> {
  $$PollVotesTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get pollId => $composableBuilder(
    column: $table.pollId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get voterId => $composableBuilder(
    column: $table.voterId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get options => $composableBuilder(
    column: $table.options,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get votedAt => $composableBuilder(
    column: $table.votedAt,
    builder: (column) => ColumnFilters(column),
  );
}

class $$PollVotesTableOrderingComposer
    extends Composer<_$AppDatabase, $PollVotesTable> {
  $$PollVotesTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get pollId => $composableBuilder(
    column: $table.pollId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get voterId => $composableBuilder(
    column: $table.voterId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get options => $composableBuilder(
    column: $table.options,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get votedAt => $composableBuilder(
    column: $table.votedAt,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$PollVotesTableAnnotationComposer
    extends Composer<_$AppDatabase, $PollVotesTable> {
  $$PollVotesTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get pollId =>
      $composableBuilder(column: $table.pollId, builder: (column) => column);

  GeneratedColumn<String> get voterId =>
      $composableBuilder(column: $table.voterId, builder: (column) => column);

  GeneratedColumn<String> get conversationId => $composableBuilder(
    column: $table.conversationId,
    builder: (column) => column,
  );

  GeneratedColumn<String> get options =>
      $composableBuilder(column: $table.options, builder: (column) => column);

  GeneratedColumn<int> get votedAt =>
      $composableBuilder(column: $table.votedAt, builder: (column) => column);
}

class $$PollVotesTableTableManager
    extends
        RootTableManager<
          _$AppDatabase,
          $PollVotesTable,
          PollVote,
          $$PollVotesTableFilterComposer,
          $$PollVotesTableOrderingComposer,
          $$PollVotesTableAnnotationComposer,
          $$PollVotesTableCreateCompanionBuilder,
          $$PollVotesTableUpdateCompanionBuilder,
          (PollVote, BaseReferences<_$AppDatabase, $PollVotesTable, PollVote>),
          PollVote,
          PrefetchHooks Function()
        > {
  $$PollVotesTableTableManager(_$AppDatabase db, $PollVotesTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$PollVotesTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$PollVotesTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$PollVotesTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> pollId = const Value.absent(),
                Value<String> voterId = const Value.absent(),
                Value<String> conversationId = const Value.absent(),
                Value<String> options = const Value.absent(),
                Value<int> votedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => PollVotesCompanion(
                pollId: pollId,
                voterId: voterId,
                conversationId: conversationId,
                options: options,
                votedAt: votedAt,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String pollId,
                required String voterId,
                required String conversationId,
                required String options,
                required int votedAt,
                Value<int> rowid = const Value.absent(),
              }) => PollVotesCompanion.insert(
                pollId: pollId,
                voterId: voterId,
                conversationId: conversationId,
                options: options,
                votedAt: votedAt,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$PollVotesTable, PollVote>(table),
                  BaseReferences<_$AppDatabase, $PollVotesTable, PollVote>(
                    db,
                    table,
                    e,
                  ),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$PollVotesTableProcessedTableManager =
    ProcessedTableManager<
      _$AppDatabase,
      $PollVotesTable,
      PollVote,
      $$PollVotesTableFilterComposer,
      $$PollVotesTableOrderingComposer,
      $$PollVotesTableAnnotationComposer,
      $$PollVotesTableCreateCompanionBuilder,
      $$PollVotesTableUpdateCompanionBuilder,
      (PollVote, BaseReferences<_$AppDatabase, $PollVotesTable, PollVote>),
      PollVote,
      PrefetchHooks Function()
    >;

class $AppDatabaseManager {
  final _$AppDatabase _db;
  $AppDatabaseManager(this._db);
  $$ContactsTableTableManager get contacts =>
      $$ContactsTableTableManager(_db, _db.contacts);
  $$ConversationsTableTableManager get conversations =>
      $$ConversationsTableTableManager(_db, _db.conversations);
  $$MessagesTableTableManager get messages =>
      $$MessagesTableTableManager(_db, _db.messages);
  $$SignalSessionsTableTableManager get signalSessions =>
      $$SignalSessionsTableTableManager(_db, _db.signalSessions);
  $$BackupStateTableTableManager get backupState =>
      $$BackupStateTableTableManager(_db, _db.backupState);
  $$ChannelsTableTableManager get channels =>
      $$ChannelsTableTableManager(_db, _db.channels);
  $$ChannelPostsTableTableManager get channelPosts =>
      $$ChannelPostsTableTableManager(_db, _db.channelPosts);
  $$BlockedChannelsTableTableManager get blockedChannels =>
      $$BlockedChannelsTableTableManager(_db, _db.blockedChannels);
  $$KnownDeviceListsTableTableManager get knownDeviceLists =>
      $$KnownDeviceListsTableTableManager(_db, _db.knownDeviceLists);
  $$KnownDeviceListMembersTableTableManager get knownDeviceListMembers =>
      $$KnownDeviceListMembersTableTableManager(
        _db,
        _db.knownDeviceListMembers,
      );
  $$MessageReactionsTableTableManager get messageReactions =>
      $$MessageReactionsTableTableManager(_db, _db.messageReactions);
  $$MessagePinsTableTableManager get messagePins =>
      $$MessagePinsTableTableManager(_db, _db.messagePins);
  $$PollVotesTableTableManager get pollVotes =>
      $$PollVotesTableTableManager(_db, _db.pollVotes);
}
