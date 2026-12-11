// ---------------------------------------------------------------------------
// schema.dart - a tiny JSON Schema builder and validator
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 3.2. The method table holds ONE description
// per params and result shape; the JSON Schema an MCP tool advertises is
// GENERATED from it ([Schema.toJson]) and the daemon validates params with
// the SAME object ([Schema.check]), so the advertised schema and the
// enforced one cannot drift apart. Unknown params are rejected (`-32006`).
//
// WHY not a schema package: the subset needed (object, string, integer,
// boolean, array, enum, pattern, nullable, $ref) is ~150 lines, and every
// dependency of the bot runtime is something a bot host has to trust.
// ---------------------------------------------------------------------------

/// Lower-case UUID string (all ids unless noted, section 3.2).
const uuidPattern =
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';

/// A `CT-XXXX-XXXX` handle.
const handlePattern = r'^[Cc][Tt]-[A-Za-z0-9]{4}-[A-Za-z0-9]{4}$';

sealed class Schema {
  const Schema({this.description});

  final String? description;

  Map<String, Object?> toJson();

  /// Null when [value] fits, else a short problem with the JSON path. Never
  /// echoes the value itself (it may be message text).
  String? check(Object? value, [String path = 'params']);

  Map<String, Object?> _base(Map<String, Object?> m) => {
    ...m,
    'description': ?description,
  };
}

class StringSchema extends Schema {
  const StringSchema({
    super.description,
    this.minLength = 0,
    this.maxLength,
    this.pattern,
    this.values,
    this.format,
  });

  final int minLength;
  final int? maxLength;
  final String? pattern;
  final List<String>? values;
  final String? format;

  @override
  Map<String, Object?> toJson() => _base({
    'type': 'string',
    if (minLength > 0) 'minLength': minLength,
    'maxLength': ?maxLength,
    'pattern': ?pattern,
    'enum': ?values,
    'format': ?format,
  });

  @override
  String? check(Object? value, [String path = 'params']) {
    if (value is! String) return '$path must be a string';
    if (value.length < minLength) return '$path is too short';
    if (maxLength != null && value.length > maxLength!) {
      return '$path is too long';
    }
    if (pattern != null && !RegExp(pattern!).hasMatch(value)) {
      return '$path has an invalid format';
    }
    if (values != null && !values!.contains(value)) {
      return '$path must be one of ${values!.join(', ')}';
    }
    return null;
  }
}

class IntSchema extends Schema {
  const IntSchema({super.description, this.min, this.max});

  final int? min;
  final int? max;

  @override
  Map<String, Object?> toJson() =>
      _base({'type': 'integer', 'minimum': ?min, 'maximum': ?max});

  @override
  String? check(Object? value, [String path = 'params']) {
    if (value is! int) return '$path must be an integer';
    if (min != null && value < min!) return '$path is below $min';
    if (max != null && value > max!) return '$path is above $max';
    return null;
  }
}

class BoolSchema extends Schema {
  const BoolSchema({super.description});

  @override
  Map<String, Object?> toJson() => _base({'type': 'boolean'});

  @override
  String? check(Object? value, [String path = 'params']) =>
      value is bool ? null : '$path must be a boolean';
}

class ArraySchema extends Schema {
  const ArraySchema(this.items, {super.description, this.maxItems});

  final Schema items;
  final int? maxItems;

  @override
  Map<String, Object?> toJson() =>
      _base({'type': 'array', 'items': items.toJson(), 'maxItems': ?maxItems});

  @override
  String? check(Object? value, [String path = 'params']) {
    if (value is! List) return '$path must be an array';
    if (maxItems != null && value.length > maxItems!) {
      return '$path has too many items';
    }
    for (var i = 0; i < value.length; i++) {
      final p = items.check(value[i], '$path[$i]');
      if (p != null) return p;
    }
    return null;
  }
}

/// An object with known properties. [open] objects (a form, settings)
/// accept any keys; their content is checked by the code that uses them.
class ObjectSchema extends Schema {
  const ObjectSchema(
    this.properties, {
    super.description,
    this.required = const {},
    this.open = false,
  });

  final Map<String, Schema> properties;
  final Set<String> required;
  final bool open;

  @override
  Map<String, Object?> toJson() => _base({
    'type': 'object',
    'properties': {for (final e in properties.entries) e.key: e.value.toJson()},
    if (required.isNotEmpty) 'required': [...required],
    'additionalProperties': open,
  });

  @override
  String? check(Object? value, [String path = 'params']) {
    if (value is! Map) return '$path must be an object';
    for (final r in required) {
      if (!value.containsKey(r) || value[r] == null) {
        return '$path.$r is required';
      }
    }
    for (final e in value.entries) {
      final key = e.key;
      if (key is! String) return '$path has a non-string key';
      final s = properties[key];
      if (s == null) {
        if (open) continue;
        return '$path.$key is not a known parameter';
      }
      final p = s.check(e.value, '$path.$key');
      if (p != null) return p;
    }
    return null;
  }
}

/// The value or null.
class NullableSchema extends Schema {
  const NullableSchema(this.inner);

  final Schema inner;

  @override
  Map<String, Object?> toJson() {
    final j = inner.toJson();
    final type = j['type'];
    return {
      ...j,
      if (type is String) 'type': [type, 'null'],
    };
  }

  @override
  String? check(Object? value, [String path = 'params']) =>
      value == null ? null : inner.check(value, path);
}

/// A named shape of section 3.2, emitted as `$ref` into `$defs`.
class RefSchema extends Schema {
  const RefSchema(this.name);

  final String name;

  @override
  Map<String, Object?> toJson() => {r'$ref': '#/\$defs/$name'};

  @override
  String? check(Object? value, [String path = 'params']) =>
      agentTypes[name]?.check(value, path) ?? '$path: unknown type $name';
}

/// Any JSON value (`data` of an event payload, a raw form).
class AnySchema extends Schema {
  const AnySchema({super.description});

  @override
  Map<String, Object?> toJson() => _base({});

  @override
  String? check(Object? value, [String path = 'params']) => null;
}

// -- Short constructors for the method table --------------------------------

const uuid = StringSchema(pattern: uuidPattern);
const handle = StringSchema(pattern: handlePattern);
const str = StringSchema();
const nonEmpty = StringSchema(minLength: 1);
const integer = IntSchema();
const boolean = BoolSchema();
const time = StringSchema(format: 'date-time');

/// A handle or a group id (`to`, `conversation`): a conversation is a group
/// id or the peer identity id of a 1:1 chat; a handle names that peer.
const conversationRef = StringSchema(
  pattern: '($uuidPattern)|($handlePattern)',
);

ObjectSchema obj(
  Map<String, Schema> props, {
  Set<String> req = const {},
  bool open = false,
}) => ObjectSchema(props, required: req, open: open);

ArraySchema arr(Schema items, {int? max}) => ArraySchema(items, maxItems: max);

RefSchema ref(String name) => RefSchema(name);

NullableSchema opt(Schema s) => NullableSchema(s);

/// The result shapes of section 3.2 (the contract the generated schemas
/// must produce). Field order follows the spec.
final Map<String, ObjectSchema> agentTypes = {
  'Identity': obj(
    {
      'deviceId': uuid,
      'handle': str,
      'displayName': str,
      'isBot': boolean,
      'apiUrl': str,
    },
    req: {'deviceId', 'handle', 'isBot'},
  ),
  'Contact': obj(
    {
      'deviceId': uuid,
      'handle': str,
      'displayName': opt(str),
      'isBot': boolean,
    },
    req: {'deviceId', 'handle', 'isBot'},
  ),
  'Member': obj(
    {
      'deviceId': uuid,
      'handle': opt(str),
      'displayName': opt(str),
      'isBot': boolean,
      'role': str,
      'joinedAt': opt(time),
    },
    req: {'deviceId', 'isBot', 'role'},
  ),
  'SpaceRow': obj(
    {
      'spaceId': uuid,
      'name': opt(str),
      'emoji': opt(str),
      'role': str,
      'channelCount': integer,
      'memberCount': integer,
      'keyState': str,
    },
    req: {'spaceId', 'role'},
  ),
  'Space': obj(
    {
      'spaceId': uuid,
      'name': opt(str),
      'description': opt(str),
      'emoji': opt(str),
      'role': str,
      'settings': obj({}, open: true),
      'categories': arr(obj({'id': str, 'name': str})),
      'members': arr(ref('Member')),
      'channels': arr(ref('ChannelRow')),
      'rekeyPending': boolean,
    },
    req: {'spaceId', 'role'},
  ),
  'ChannelRow': obj(
    {
      'groupId': uuid,
      'spaceId': uuid,
      'name': opt(str),
      'description': opt(str),
      'visibility': const StringSchema(values: ['open', 'private']),
      'archived': boolean,
      'isMember': boolean,
      'category': opt(str),
      'memberCount': integer,
      'bots': arr(str),
      'isDefault': boolean,
    },
    req: {'groupId', 'spaceId', 'visibility'},
  ),
  'Invite': obj(
    {
      'inviteId': str,
      'createdBy': str,
      'createdAt': opt(time),
      'expiresAt': opt(time),
      'maxUses': opt(integer),
      'uses': integer,
      'revoked': boolean,
      'allowBots': boolean,
      'stale': boolean,
      'link': opt(str),
    },
    req: {'inviteId'},
  ),
  'Canvas': obj(
    {
      'scopeId': uuid,
      'text': str,
      'version': integer,
      'editor': opt(str),
      'editedAt': opt(time),
      'truncated': boolean,
    },
    req: {'scopeId', 'text', 'version'},
  ),
  'Thread': obj(
    {
      'groupId': uuid,
      'rootId': str,
      'title': str,
      'createdBy': opt(str),
      'archived': boolean,
      'replyCount': integer,
      'lastActivityAt': opt(time),
      'unreadCount': integer,
      'notify': opt(const StringSchema(values: ['all', 'mentions', 'off'])),
    },
    req: {'groupId', 'rootId', 'title'},
  ),
  'Sender': obj(
    {
      'deviceId': str,
      'handle': opt(str),
      'displayName': opt(str),
      'isBot': boolean,
    },
    req: {'deviceId'},
  ),
  'Message': obj(
    {
      'messageId': str,
      'conversation': str,
      'threadRoot': opt(str),
      'sender': ref('Sender'),
      'createdAt': time,
      'kind': const StringSchema(
        values: ['text', 'file', 'poll', 'form', 'system'],
      ),
      'text': opt(str),
      'replyTo': opt(str),
      'mentions': arr(str),
      'file': opt(obj({'name': str, 'size': integer, 'mime': str})),
      'edited': boolean,
      'deleted': boolean,
    },
    req: {'messageId', 'conversation', 'sender', 'createdAt', 'kind'},
  ),
  'Hit': obj(
    {
      'messageId': str,
      'conversation': str,
      'spaceId': opt(str),
      'threadRoot': opt(str),
      'sender': ref('Sender'),
      'createdAt': time,
      'snippet': str,
    },
    req: {'messageId', 'conversation', 'sender', 'createdAt', 'snippet'},
  ),
  'Event': obj(
    {
      'cursor': str,
      'type': const StringSchema(
        values: [
          'message',
          'reaction',
          'edit',
          'delete',
          'form_response',
          'action',
          'thread',
          'space',
          'member',
        ],
      ),
      'at': time,
      'conversation': opt(str),
      'threadRoot': opt(str),
    },
    req: {'cursor', 'type', 'at'},
    // ...payload: the type-specific keys of section 3.2.
    open: true,
  ),
};

/// `$defs` for every generated tool schema.
Map<String, Object?> schemaDefs() => {
  for (final e in agentTypes.entries) e.key: e.value.toJson(),
};
