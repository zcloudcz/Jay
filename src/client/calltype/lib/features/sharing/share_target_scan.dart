import 'share_intake.dart';
import 'share_page.dart';
import 'share_send_service.dart';

/// One cursor and one set of policy evidence per chooser. Only advance
/// after the row has been resolved, including a definitive denial.
class ShareTargetScan<T> {
  ShareTargetScan(
    this.session,
    this.rows,
    this.resolve, {
    this.wait = Future<void>.delayed,
  });
  final ShareSession session;
  final Future<List<T>> Function() rows;
  final Future<ShareTarget?> Function(T) resolve;
  final Future<void> Function(Duration) wait;
  List<T>? _rows;
  int _next = 0;

  Stream<ShareTarget> resume() async* {
    session.check();
    final list = _rows ??= await rows();
    session.check();
    while (_next < list.length) {
      final target = await withShareRateLimit(
        () => resolve(list[_next]),
        session.check,
        wait: wait,
      );
      session.check();
      _next++;
      if (target != null) yield target;
    }
    _rows = null;
    _next = 0;
  }
}
