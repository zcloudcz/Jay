import 'dart:typed_data';
import 'package:provider/provider.dart';
import '../../features/devices/device_service.dart';
import '../../features/profile/profile_service.dart';
import 'package:flutter/material.dart';

/// Colored circle avatar showing the first letter of a name.
///
/// The background color is deterministically derived from the name's
/// hash code so the same contact always gets the same color, providing
/// visual consistency across the app without storing color preferences.
class LetterAvatar extends StatelessWidget {
  const LetterAvatar({
    super.key,
    required this.name,
    this.radius = 24,
  });

  /// Display name used to pick the letter and color.
  final String name;

  /// Circle radius in logical pixels (defaults to 24 → 48dp diameter).
  final double radius;

  /// Fixed palette of distinct, readable colors for avatars.
  ///
  /// Hand-picked to ensure sufficient contrast with white text across
  /// both light and dark themes. Using a fixed palette rather than
  /// random HSL avoids accidentally generating colors that look muddy
  /// or clash with the app theme.
  static const _palette = [
    Color(0xFF1B8755), // green (brand)
    Color(0xFF3949AB), // indigo
    Color(0xFFE53935), // red
    Color(0xFF8E24AA), // purple
    Color(0xFFFF6F00), // amber
    Color(0xFF00838F), // cyan
    Color(0xFF4E342E), // brown
    Color(0xFF546E7A), // blue grey
    Color(0xFFC2185B), // pink
    Color(0xFF2E7D32), // dark green
  ];

  @override
  Widget build(BuildContext context) {
    // Use absolute value to avoid negative index from hashCode on certain
    // platforms. The modulo distributes contacts across the palette evenly.
    final colorIndex = name.hashCode.abs() % _palette.length;
    final letter = name.isNotEmpty ? name.characters.first.toUpperCase() : '?';

    return CircleAvatar(
      radius: radius,
      backgroundColor: _palette[colorIndex],
      child: Text(
        letter,
        style: TextStyle(
          color: Colors.white,
          fontSize: radius * 0.85,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// Resolve once per identity or profile notification. FutureBuilder ignores
/// stale completions, including a recycled list row's previous identity.
class UserAvatar extends StatefulWidget {
  const UserAvatar({super.key, required this.identityId, required this.name, this.radius = 24});
  final String identityId;
  final String name;
  final double radius;
  @override
  State<UserAvatar> createState() => _UserAvatarState();
}

class _UserAvatarState extends State<UserAvatar> {
  Future<Uint8List?>? _lookup;
  String? _id;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final service = context.watch<ProfileService?>();
    _load(service);
  }
  @override
  void didUpdateWidget(UserAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_id != widget.identityId) _load(context.read<ProfileService?>());
  }
  void _load(ProfileService? service) {
    final id = _id = widget.identityId;
    final devices = context.read<DeviceService?>();
    _lookup = service == null ? null : () async {
      final owner = devices != null && devices.isOpen
          ? await devices.directory.identityOf(id.toLowerCase()) : id.toLowerCase();
      if (!mounted || id != _id) return null;
      return service.photo(owner);
    }();
  }
  @override
  Widget build(BuildContext context) {
    final fallback = LetterAvatar(name: widget.name, radius: widget.radius);
    return Semantics(label: widget.name, image: true, excludeSemantics: true,
      child: SizedBox.square(dimension: widget.radius * 2, child: ClipOval(
        child: FutureBuilder<Uint8List?>(key: ValueKey(widget.identityId), future: _lookup,
          builder: (_, snapshot) {
            final bytes = snapshot.data;
            if (bytes == null) return fallback;
            return Image.memory(bytes, fit: BoxFit.cover, errorBuilder: (_, _, _) => fallback);
          }))));
  }
}
