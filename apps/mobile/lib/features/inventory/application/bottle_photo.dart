import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../media/application/image_sanitizer.dart';

/// A photo ready to show and send: upright, small enough to upload, and without metadata.
class BottlePhoto {
  const BottlePhoto({required this.bytes, required this.aspectRatio});

  final Uint8List bytes;
  final double aspectRatio;
}

const _maxSide = 1280;
const _maxBytes = 2500000;

/// Strips location data, then makes sure the pixels themselves are upright. Phones often store a
/// sideways picture plus a "rotate me" tag; the app honours that tag but the AI provider may not,
/// and then its positions would not line up with the photo on screen.
Future<BottlePhoto> prepareBottlePhoto(Uint8List original) async {
  final bytes = sanitizeImageBytes(original);
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(bytes),
    getTargetSize: (width, height) {
      if (width <= _maxSide && height <= _maxSide) {
        return const ui.TargetImageSize();
      }
      return width >= height
          ? const ui.TargetImageSize(width: _maxSide)
          : const ui.TargetImageSize(height: _maxSide);
    },
  );
  final image = (await codec.getNextFrame()).image;
  try {
    final jpeg = bytes[0] == 0xFF && bytes[1] == 0xD8;
    final png = bytes[0] == 0x89 && bytes[1] == 0x50;
    // The sanitizer writes an APP1 block straight after the start marker only when the photo
    // needs rotating.
    final rotated = jpeg && bytes[2] == 0xFF && bytes[3] == 0xE1;
    final ready = (jpeg || png) && !rotated && bytes.length <= _maxBytes;
    final data = ready
        ? bytes
        : (await image.toByteData(format: ui.ImageByteFormat.png))!
            .buffer
            .asUint8List();
    return BottlePhoto(
      bytes: data,
      aspectRatio: image.width / image.height,
    );
  } finally {
    image.dispose();
    codec.dispose();
  }
}

/// Takes or chooses a bottle photo; null when the person cancels. A provider so tests can
/// supply a photo without the camera plugin.
final bottlePhotoPickerProvider =
    Provider<Future<BottlePhoto?> Function(ImageSource)>((ref) {
  return (source) async {
    final file = await ImagePicker().pickImage(
      source: source,
      maxWidth: _maxSide.toDouble(),
      maxHeight: _maxSide.toDouble(),
      imageQuality: 85,
    );
    if (file == null) return null;
    try {
      return await prepareBottlePhoto(await file.readAsBytes());
    } finally {
      // The picker leaves a copy in the cache; bottle photos are not kept anywhere.
      if (!kIsWeb) await deleteTempImage(file.path);
    }
  };
});
