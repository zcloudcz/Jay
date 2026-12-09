/// Contents of the `state` blobs of a space and of a channel
/// (docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md 5.2).
///
/// WHY nothing here throws on input from the wire: a state blob is written by
/// ANOTHER member. Invalid content keeps the previously stored state
/// (`fromJson` returns null); it never crashes the reader.
///
/// WHY the size limits are in bytes: the blob slot on the server is limited in
/// bytes of ciphertext, so every limit that protects it must be measured on
/// the serialized form (`encodedBytes`), never in characters.
library;

import 'dart:convert';

import 'reaction.dart' show isValidReactionEmoji;

/// Content version of both state kinds. Another value is refused.
const spaceStateVersion = 1;

/// Longest space or channel name in characters, after trimming.
const maxSpaceNameLength = 80;

/// Longest space or channel description in characters, after trimming.
const maxSpaceDescriptionLength = 500;

/// Most categories in one space.
const maxSpaceCategories = 20;

/// Longest category name in characters, after trimming.
const maxSpaceCategoryNameLength = 40;

/// Most entries in `order`. The server allows 50 channels that are not
/// archived; archived ones may stay ordered, so the list gets headroom. The
/// byte limit below is the real bound.
const maxSpaceOrderEntries = 500;

/// Largest serialized space state content (canonical JSON, UTF-8 bytes).
const maxSpaceStateBytes = 32 * 1024;

/// Largest serialized channel state content (canonical JSON, UTF-8 bytes).
/// 80 + 500 characters of 4-byte UTF-8 with escaping stay far below it.
const maxChannelStateBytes = 8 * 1024;

final _canonicalUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _categoryId = RegExp(r'^[a-z0-9]{1,8}$');

/// True for the one accepted spelling of an id on the space wire formats:
/// lower-case UUID with dashes. One spelling per id keeps byte-level
/// derivations (`uuid_bytes`) and string comparisons in agreement.
bool isCanonicalSpaceId(Object? value) =>
    value is String && _canonicalUuid.hasMatch(value);

/// UTF-8 size of the canonical JSON of [json]. Dart's encoder writes
/// non-ASCII characters as themselves (UTF-8 here), never as `\u` escapes,
/// and escapes quotes, backslashes and control characters, which count.
int canonicalJsonBytes(Object? json) => utf8.encode(jsonEncode(json)).length;

String? _trimmedText(Object? value, {required int min, required int max}) {
  if (value is! String) return null;
  final text = value.trim();
  if (text.length < min || text.length > max) return null;
  return text;
}

class SpaceCategory {
  const SpaceCategory({required this.id, required this.name});

  /// `^[a-z0-9]{1,8}$`, unique within the space.
  final String id;
  final String name;

  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  @override
  bool operator ==(Object other) =>
      other is SpaceCategory && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);
}

/// One channel in the display order. [category] null = uncategorized.
class SpaceOrderEntry {
  const SpaceOrderEntry({required this.id, this.category});

  /// Channel id (= group id).
  final String id;
  final String? category;

  Map<String, dynamic> toJson() => {'id': id, 'category': category};

  @override
  bool operator ==(Object other) =>
      other is SpaceOrderEntry && other.id == id && other.category == category;

  @override
  int get hashCode => Object.hash(id, category);
}

/// The space `state` blob content.
class SpaceState {
  const SpaceState({
    required this.name,
    this.description = '',
    this.emoji,
    this.categories = const [],
    this.order = const [],
  });

  final String name;
  final String description;
  final String? emoji;
  final List<SpaceCategory> categories;
  final List<SpaceOrderEntry> order;

  /// Canonical content map. Key order is part of the signed bytes
  /// (`canonical(content)` in 5.2): do not reorder.
  Map<String, dynamic> toJson() => {
    'v': spaceStateVersion,
    'name': name.trim(),
    'description': description.trim(),
    if (emoji != null) 'emoji': emoji,
    'categories': [for (final c in categories) c.toJson()],
    'order': [for (final o in order) o.toJson()],
  };

  int get encodedBytes => canonicalJsonBytes(toJson());

  /// Null when the state is valid, else the reason. The sealer calls it so a
  /// bug shows up at the writer, not as a silently dropped blob.
  String? validate() {
    if (encodedBytes > maxSpaceStateBytes) return 'too_large';
    final parsed = fromJson(toJson());
    if (parsed == null) return 'invalid';
    // fromJson is lenient about entries it can skip (unknown category,
    // duplicate id); a writer must not produce them.
    if (parsed.order.length != order.length ||
        parsed.categories.length != categories.length) {
      return 'invalid';
    }
    return null;
  }

  /// Parses received content; null when it is not a valid space state.
  ///
  /// Lenient where a stale writer is harmless: unknown keys are ignored, an
  /// order entry naming an unknown category is uncategorized, a repeated
  /// channel id keeps its first position.
  static SpaceState? fromJson(Object? json) {
    if (json is! Map) return null;
    if (json['v'] != spaceStateVersion) return null;
    if (canonicalJsonBytes(json) > maxSpaceStateBytes) return null;
    final name = _trimmedText(json['name'], min: 1, max: maxSpaceNameLength);
    if (name == null) return null;
    final rawDescription = json['description'];
    final description = rawDescription == null
        ? ''
        : _trimmedText(rawDescription, min: 0, max: maxSpaceDescriptionLength);
    if (description == null) return null;
    final emoji = json['emoji'];
    if (emoji != null && (emoji is! String || !isValidReactionEmoji(emoji))) {
      return null;
    }

    final rawCategories = json['categories'] ?? const [];
    if (rawCategories is! List || rawCategories.length > maxSpaceCategories) {
      return null;
    }
    final categories = <SpaceCategory>[];
    final categoryIds = <String>{};
    for (final c in rawCategories) {
      if (c is! Map) return null;
      final id = c['id'];
      final categoryName = _trimmedText(
        c['name'],
        min: 1,
        max: maxSpaceCategoryNameLength,
      );
      if (id is! String || !_categoryId.hasMatch(id) || categoryName == null) {
        return null;
      }
      // Two categories with one id would make `order` ambiguous.
      if (!categoryIds.add(id)) return null;
      categories.add(SpaceCategory(id: id, name: categoryName));
    }

    final rawOrder = json['order'] ?? const [];
    if (rawOrder is! List || rawOrder.length > maxSpaceOrderEntries) {
      return null;
    }
    final order = <SpaceOrderEntry>[];
    final seen = <String>{};
    for (final o in rawOrder) {
      if (o is! Map) return null;
      final id = o['id'];
      final category = o['category'];
      if (!isCanonicalSpaceId(id)) return null;
      if (category != null && category is! String) return null;
      if (!seen.add(id as String)) continue;
      order.add(
        SpaceOrderEntry(
          id: id,
          category: categoryIds.contains(category) ? category as String : null,
        ),
      );
    }
    return SpaceState(
      name: name,
      description: description,
      emoji: emoji as String?,
      categories: categories,
      order: order,
    );
  }

  /// Display order of the channels the server lists.
  ///
  /// [serverChannelIds] must be in creation order (oldest first). Ordered ids
  /// come first in [order]'s order; a listed channel that [order] does not
  /// name follows uncategorized, by creation time, so a channel a member just
  /// created shows at once; an ordered id the server does not list is
  /// dropped (spec 5.2).
  List<SpaceOrderEntry> arrange(List<String> serverChannelIds) {
    final listed = serverChannelIds.toSet();
    final result = <SpaceOrderEntry>[
      for (final o in order)
        if (listed.contains(o.id)) o,
    ];
    final placed = result.map((o) => o.id).toSet();
    for (final id in serverChannelIds) {
      if (placed.add(id)) result.add(SpaceOrderEntry(id: id));
    }
    return result;
  }

  @override
  bool operator ==(Object other) =>
      other is SpaceState && jsonEncode(other.toJson()) == jsonEncode(toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// The channel `state` blob content: every channel's own name slot.
class ChannelState {
  const ChannelState({required this.name, this.description = ''});

  final String name;
  final String description;

  /// Canonical content map; key order is part of the signed bytes.
  Map<String, dynamic> toJson() => {
    'v': spaceStateVersion,
    'name': name.trim(),
    'description': description.trim(),
  };

  int get encodedBytes => canonicalJsonBytes(toJson());

  /// Null when valid, else the reason.
  String? validate() {
    if (encodedBytes > maxChannelStateBytes) return 'too_large';
    if (fromJson(toJson()) == null) return 'invalid';
    return null;
  }

  /// Parses received content; null when it is not a valid channel state.
  static ChannelState? fromJson(Object? json) {
    if (json is! Map) return null;
    if (json['v'] != spaceStateVersion) return null;
    if (canonicalJsonBytes(json) > maxChannelStateBytes) return null;
    final name = _trimmedText(json['name'], min: 1, max: maxSpaceNameLength);
    if (name == null) return null;
    final rawDescription = json['description'];
    final description = rawDescription == null
        ? ''
        : _trimmedText(rawDescription, min: 0, max: maxSpaceDescriptionLength);
    if (description == null) return null;
    return ChannelState(name: name, description: description);
  }

  @override
  bool operator ==(Object other) =>
      other is ChannelState &&
      other.name == name &&
      other.description == description;

  @override
  int get hashCode => Object.hash(name, description);
}
