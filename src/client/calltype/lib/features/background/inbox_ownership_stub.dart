/// Web stand-in of `inbox_ownership_io.dart`: one isolate, nothing to claim.
class UiInboxOwner {
  UiInboxOwner();

  /// Runs a sync for a push another isolate received; unused on the web.
  Future<void> Function(Map<String, String> data)? onSync;

  Future<void> claim() async {}

  void dispose() {}
}
