import 'package:flutter_web_plugins/url_strategy.dart';

void configureSpaceInviteUrl(String? Function(Uri) capture) {
  setUrlStrategy(_SpaceInviteUrlStrategy(BrowserPlatformLocation(), capture));
}

/// Existing web links use hash routes. A shared invite arrives at a real
/// server path, with its credential in the fragment. Replace that history
/// entry before Flutter reports a route or builds a page.
class _SpaceInviteUrlStrategy extends HashUrlStrategy {
  _SpaceInviteUrlStrategy(this.location, this.capture) : super(location);

  final PlatformLocation location;
  final String? Function(Uri) capture;

  @override
  String getPath() {
    final path = location.pathname;
    if (path == '/join' || path.startsWith('/join/')) {
      final uri = Uri.tryParse('$path${location.search}${location.hash}');
      final route = uri == null ? '/join/invalid' : capture(uri) ?? uri.path;
      location.replaceState(null, '', '/#$route');
      return route;
    }
    // A legacy hash route can also carry a pasted join deep link.
    final legacy = super.getPath();
    final uri = Uri.tryParse(legacy);
    final route = uri == null ? null : capture(uri);
    if (route == null) return legacy;
    location.replaceState(null, '', prepareExternalUrl(route));
    return route;
  }
}
