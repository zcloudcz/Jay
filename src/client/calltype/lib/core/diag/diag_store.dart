import 'diag.dart';
import 'diag_store_io.dart'
    if (dart.library.js_interop) 'diag_store_web.dart'
    as platform;

export 'diag.dart';

/// Opens the app's diagnostic log for this isolate ([writer]: `ui`, or `bg`
/// in the Android background isolate). Never throws: without a log the
/// app works as before.
void openDiag(String writer) {
  if (Diag.current != null) return;
  try {
    Diag.open(DiagLog(writer: writer, store: platform.createDiagStore()));
  } catch (_) {}
}
