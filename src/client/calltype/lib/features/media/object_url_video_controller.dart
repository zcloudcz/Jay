import 'package:video_player/video_player.dart';

/// Each player owns a distinct browser URL, even for the same cached video.
class ObjectUrlVideoController extends VideoPlayerController {
  ObjectUrlVideoController(this._url, this._revoke)
    : super.networkUrl(Uri.parse(_url));

  final String _url;
  final void Function(String) _revoke;
  Future<void>? _disposal;

  @override
  Future<void> dispose() =>
      _disposal ??= super.dispose().whenComplete(() => _revoke(_url));
}
