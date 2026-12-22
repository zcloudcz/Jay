import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'profile_types.dart';

/// Header inspection happens before decoding. Bounds apply to decoded pixels,
/// not only compressed bytes, to keep small decompression bombs off the heap.
Uint8List prepareProfileImageSync(Uint8List input) {
  try {
    return cropProfileImage((input, .5, .5, 1));
  } on FormatException {
    rethrow;
  } on Object {
    // Image decoders may throw RangeError on malformed headers.
    throw const FormatException('Profile decode');
  }
}

img.Image _decode(Uint8List input) {
  if (input.length < 12 || input.length > 16 * 1024 * 1024) {
    throw const FormatException('Profile input size');
  }
  final decoder = img.findDecoderForData(input);
  final info = decoder?.startDecode(input);
  if (info == null ||
      info.width < 1 ||
      info.height < 1 ||
      info.width > 8192 ||
      info.height > 8192 ||
      info.width * info.height > 24000000 ||
      info.numFrames != 1) {
    throw const FormatException('Profile image dimensions or animation');
  }
  final decoded = decoder!.decodeFrame(0);
  if (decoded == null) throw const FormatException('Profile decode');
  return img.bakeOrientation(decoded);
}

/// A bounded, upright proxy for interactive framing. Save crops the original.
Uint8List profilePreview(Uint8List input) {
  try {
    final source = _decode(input);
    final image = source.width > 1536 || source.height > 1536
        ? img.copyResize(
            source,
            width: source.width >= source.height ? 1536 : null,
            height: source.height > source.width ? 1536 : null,
          )
        : source;
    return img.encodeJpg(image..exif.clear(), quality: 90);
  } catch (_) {
    throw const FormatException('Profile preview');
  }
}

typedef ProfileCrop = (Uint8List, double, double, double);
Uint8List cropProfileImage(ProfileCrop crop) {
  final (input, x, y, zoom) = crop;
  final oriented = _decode(input);
  final shortest = oriented.width < oriented.height
      ? oriented.width
      : oriented.height;
  final side = (shortest / zoom.clamp(1, 5)).round().clamp(1, shortest);
  final cropped = img.copyCrop(
    oriented,
    x: ((oriented.width - side) * x.clamp(0, 1)).floor(),
    y: ((oriented.height - side) * y.clamp(0, 1)).floor(),
    width: side,
    height: side,
  );
  final scaled = img.copyResize(
    cropped,
    width: 512,
    height: 512,
    interpolation: img.Interpolation.average,
  );
  // Copy pixels into a fresh RGB image: no EXIF, ICC, text or GPS survives.
  final clean = img.Image(width: 512, height: 512, numChannels: 3)
    ..clear(img.ColorRgb8(255, 255, 255));
  img.compositeImage(clean, scaled);
  for (final quality in [85, 75, 60, 45]) {
    final jpeg = img.encodeJpg(clean, quality: quality);
    if (jpeg.length <= ProfileCipher.maxPlainBytes) return jpeg;
  }
  throw const FormatException('Profile output size');
}

/// UI may crop first, then pass the cropped bytes here. Never runs a widget or
/// changes a selection; the default is an orientation-aware centered square.
Future<Uint8List> prepareProfileImage(Uint8List input) =>
    compute(prepareProfileImageSync, input);

bool validProfileJpeg(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length > ProfileCipher.maxPlainBytes) return false;
  try {
    final decoder = img.JpegDecoder();
    final info = decoder.startDecode(bytes);
    return info != null &&
        info.width == 512 &&
        info.height == 512 &&
        decoder.decodeFrame(0) != null;
  } on Object {
    return false;
  }
}
