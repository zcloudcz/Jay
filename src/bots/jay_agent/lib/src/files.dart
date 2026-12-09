// ---------------------------------------------------------------------------
// files.dart - bytes, not paths, and the safe operator path open
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.4.
//
// A run token never makes the daemon open a path: the thin client reads the
// file inside the model's sandbox and sends the bytes. The daemon can read
// the bot state, so a path from the model (a symlink to `state/`, a hard
// link, a path swapped between check and use) would be a way out of the
// sandbox.
//
// An operator token may pass `path`. Even then the daemon opens it ONCE
// without following a final symlink (O_NOFOLLOW, and O_NONBLOCK so a FIFO
// cannot hang it), and checks on the OPEN descriptor that it is a regular
// file below the root and within the size limit, then reads from that same
// descriptor. Swapping the path after the open changes nothing.
//
// Platforms: Linux and macOS use the descriptor (libc through dart:ffi; the
// descriptor's own stat and path come from /proc/self/fd or /dev/fd and
// F_GETPATH). Windows has no O_NOFOLLOW equivalent in dart:io: there the
// check is lstat + canonical path + a bounded read, which is weaker against
// a concurrent swap; acceptable because only the host's operator can pass a
// path at all. macOS is not exercised on this Linux CI host.
// ---------------------------------------------------------------------------

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'errors.dart';

/// Reads [path] for an operator token. [root] bounds what may be read;
/// [maxBytes] is the attachment limit. [afterOpen] is a test hook that runs
/// between the open and the checks (to swap the path).
Uint8List readOperatorFile(
  String path, {
  required String root,
  required int maxBytes,
  void Function()? afterOpen,
}) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.link) {
    throw AgentException.invalidParams('symlink_not_allowed');
  }
  if (type == FileSystemEntityType.notFound) {
    throw AgentException.invalidParams('no_such_file');
  }
  if (type != FileSystemEntityType.file) {
    throw AgentException.invalidParams('not_a_regular_file');
  }
  final String canonicalRoot;
  try {
    canonicalRoot = Directory(root).resolveSymbolicLinksSync();
  } on FileSystemException {
    throw AgentException.invalidParams('outside_root');
  }
  if (Platform.isLinux || Platform.isMacOS) {
    return _PosixFile.read(path, canonicalRoot, maxBytes, afterOpen);
  }
  return _fallbackRead(path, canonicalRoot, maxBytes, afterOpen);
}

bool _below(String file, String root) {
  final sep = Platform.pathSeparator;
  final r = root.endsWith(sep) ? root : '$root$sep';
  return file.startsWith(r);
}

Uint8List _fallbackRead(
  String path,
  String root,
  int maxBytes,
  void Function()? afterOpen,
) {
  final raf = File(path).openSync();
  try {
    afterOpen?.call();
    if (!_below(File(path).resolveSymbolicLinksSync(), root)) {
      throw AgentException.invalidParams('outside_root');
    }
    final bytes = raf.readSync(maxBytes + 1);
    if (bytes.length > maxBytes) {
      throw AgentException.invalidParams('file_too_large', {'max': maxBytes});
    }
    return bytes;
  } finally {
    raf.closeSync();
  }
}

typedef _OpenC = Int32 Function(Pointer<Utf8>, Int32);
typedef _OpenD = int Function(Pointer<Utf8>, int);
typedef _ReadC = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _ReadD = int Function(int, Pointer<Uint8>, int);
typedef _CloseC = Int32 Function(Int32);
typedef _CloseD = int Function(int);
typedef _FcntlPathC = Int32 Function(Int32, Int32, VarArgs<(Pointer<Uint8>,)>);
typedef _FcntlPathD = int Function(int, int, Pointer<Uint8>);

abstract final class _PosixFile {
  static final _lib = DynamicLibrary.process();
  static final _open = _lib.lookupFunction<_OpenC, _OpenD>('open');
  static final _read = _lib.lookupFunction<_ReadC, _ReadD>('read');
  static final _close = _lib.lookupFunction<_CloseC, _CloseD>('close');

  /// O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC per platform ABI.
  static int get _flags {
    if (Platform.isMacOS) return 0x0100 | 0x0004 | 0x1000000;
    // Linux: O_NOFOLLOW is 0400000 on x86-64 but 0100000 on arm64.
    final arm =
        Abi.current() == Abi.linuxArm64 || Abi.current() == Abi.linuxArm;
    final noFollow = arm ? 0x8000 : 0x20000;
    return noFollow | 0x800 | 0x80000;
  }

  static String _fdPath(int fd) {
    if (Platform.isLinux) return Link('/proc/self/fd/$fd').targetSync();
    // macOS: fcntl(fd, F_GETPATH, buf) with a MAXPATHLEN buffer.
    final fcntl = _lib.lookupFunction<_FcntlPathC, _FcntlPathD>('fcntl');
    final buf = calloc<Uint8>(1024);
    try {
      if (fcntl(fd, 50, buf) != 0) {
        throw AgentException.invalidParams('cannot_open');
      }
      return buf.cast<Utf8>().toDartString();
    } finally {
      calloc.free(buf);
    }
  }

  static String _fdStatPath(int fd) =>
      Platform.isLinux ? '/proc/self/fd/$fd' : '/dev/fd/$fd';

  static Uint8List read(
    String path,
    String root,
    int maxBytes,
    void Function()? afterOpen,
  ) {
    final cPath = path.toNativeUtf8();
    final fd = _open(cPath, _flags);
    calloc.free(cPath);
    if (fd < 0) {
      // ELOOP (a final symlink appeared after the lstat) or any other
      // failure: never retried with a following open.
      throw AgentException.invalidParams('cannot_open');
    }
    try {
      afterOpen?.call();
      // Both checks look at the OPEN descriptor, not at the path.
      final stat = FileStat.statSync(_fdStatPath(fd));
      if (stat.type != FileSystemEntityType.file) {
        throw AgentException.invalidParams('not_a_regular_file');
      }
      if (!_below(_fdPath(fd), root)) {
        throw AgentException.invalidParams('outside_root');
      }
      final out = BytesBuilder(copy: false);
      final buf = calloc<Uint8>(65536);
      try {
        while (out.length <= maxBytes) {
          final n = _read(fd, buf, 65536);
          if (n < 0) throw AgentException.invalidParams('cannot_read');
          if (n == 0) break;
          out.add(Uint8List.fromList(buf.asTypedList(n)));
        }
      } finally {
        calloc.free(buf);
      }
      if (out.length > maxBytes) {
        throw AgentException.invalidParams('file_too_large', {'max': maxBytes});
      }
      return out.takeBytes();
    } finally {
      _close(fd);
    }
  }
}

/// The Windows named pipe of the daemon (section 2.1):
/// `\\.\pipe\jay-agent-<slug>`; the slug keeps `[a-z0-9-]` only so a bot
/// name cannot address another pipe namespace.
String windowsPipeName(String slug) {
  final clean = slug
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9-]+'), '-')
      .replaceAll(RegExp(r'-+'), '-')
      .replaceAll(RegExp(r'^-|-$'), '');
  if (clean.isEmpty) throw ArgumentError.value(slug, 'slug', 'empty');
  final cut = clean.length > 64 ? clean.substring(0, 64) : clean;
  return r'\\.\pipe\jay-agent-' + cut;
}
