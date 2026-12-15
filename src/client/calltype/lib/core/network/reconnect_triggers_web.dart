import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Browser signals that the connection may work again. WHY the tab
/// visibility too: browsers throttle the timers of a hidden tab, so the
/// reconnect loop may be minutes late there; a tab the user returns to
/// must connect at once.
void Function() startReconnectTriggers(void Function() onTrigger) {
  final online = ((web.Event _) => onTrigger()).toJS;
  final visible = ((web.Event _) {
    if (web.document.visibilityState == 'visible') onTrigger();
  }).toJS;
  web.window.addEventListener('online', online);
  web.window.addEventListener('pageshow', online);
  web.document.addEventListener('visibilitychange', visible);
  return () {
    web.window.removeEventListener('online', online);
    web.window.removeEventListener('pageshow', online);
    web.document.removeEventListener('visibilitychange', visible);
  };
}
