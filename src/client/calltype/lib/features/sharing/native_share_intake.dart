import 'dart:async';
import 'package:flutter/services.dart';
import 'share_intake.dart';

/// The same small manifest contract on Android and iOS. Only the foreground
/// application constructs this adapter; call-only/background engines do not.
class NativeShareIntake implements ShareIntake {
  NativeShareIntake({MethodChannel channel = const MethodChannel('jay/share')})
    : _channel = channel {
    _channel.setMethodCallHandler((call) async {
      if (!_disposed && call.method == 'changed') _changes.add(null);
    });
  }
  final MethodChannel _channel;
  final _changes = StreamController<void>.broadcast();
  bool _disposed = false;
  @override
  Stream<void> get changes => _changes.stream;
  @override
  Future<List<SharedPayload>> pending() async {
    final rows = await _channel.invokeListMethod<Object?>('pending') ?? [];
    return rows.map(SharedPayload.parse).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  @override
  Future<void> clear(String id) async {
    if (!RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    ).hasMatch(id)) {
      throw ArgumentError('Invalid share id');
    }
    await _channel.invokeMethod<void>('clear', id);
  }

  Future<void> dispose() async {
    _disposed = true;
    _channel.setMethodCallHandler(null);
    await _changes.close();
  }
}
