import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/inventory/application/bottle_photo.dart';
import 'package:venuewrangler_mobile/features/media/application/image_sanitizer.dart';

// 64x32, left half red, right half blue. _rotated carries "turn me 90 degrees" and a GPS tag,
// the way a phone stores a portrait shot.
const _rotated =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/4QBARXhpZgAATU0AKgAAAAgAAgESAAMAAAABAAYAAI'
    'glAAQAAAABAAAAJgAAAAAAAQABAAIAAAACTgAAAAAAAAD/2wBDAAYEBQYFBAYGBQYHBwYI'
    'ChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2w'
    'BDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgo'
    'KCgoKCgoKCgoKCgoKCj/wAARCAAgAEADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAA'
    'AAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJx'
    'FDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1'
    'hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5'
    'usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQ'
    'EBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJB'
    'UQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSE'
    'lKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmq'
    'srO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAA'
    'IRAxEAPwDzqiiivjj+kQooooA4Ciiiv7CP5WCiiigDv6KKK/j0/qkKKKKAOAooor+wj+Vg'
    'ooooA//Z';
const _plain =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFx'
    'QYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMo'
    'GhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKC'
    'j/wAARCAAgAEADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL'
    '/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0f'
    'AkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1'
    'dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1N'
    'XW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQF'
    'BgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRob'
    'HBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVm'
    'Z2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExc'
    'bHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDzqiiivjj+'
    'kQooooA4Ciiiv7CP5WCiiigDv6KKK/j0/qkKKKKAOAooor+wj+VgooooA//Z';
const _webp =
    'UklGRmQAAABXRUJQVlA4IFgAAAAQBQCdASpAACAAPm0wlEakIyIhLAgAgA2JYwDP2UF+Af'
    'iBpgPxJ/WbcQADpPsGgVkAAP7wmwDi7FPdymmBMFjUaZop98Nkwym4Ohl6bSxQxQeI1R9I'
    'AAAA';

Future<(int, int, List<int>)> _decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  final data = (await image.toByteData())!;
  return (image.width, image.height, data.buffer.asUint8List(0, 3).toList());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a sideways phone photo is sent upright and without its location',
      () async {
    final photo = await prepareBottlePhoto(base64Decode(_rotated));
    expect(photo.aspectRatio, 0.5);
    // PNG, so there is no rotation tag left for the provider to miss.
    expect(photo.bytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
    final (width, height, topLeft) = await _decode(photo.bytes);
    expect((width, height), (32, 64));
    expect(topLeft[0], greaterThan(200), reason: 'red half ends up on top');
    expect(latin1.decode(photo.bytes), isNot(contains('Exif')));
  });

  test('an upright photo is sent as it is', () async {
    final photo = await prepareBottlePhoto(base64Decode(_plain));
    expect(photo.aspectRatio, 2);
    expect(photo.bytes, sanitizeImageBytes(base64Decode(_plain)));
  });

  test('other formats are converted, and files that are not photos refused',
      () async {
    final photo = await prepareBottlePhoto(base64Decode(_webp));
    expect(photo.bytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
    await expectLater(
      prepareBottlePhoto(Uint8List.fromList(utf8.encode('not a photo at all'))),
      throwsA(isA<UnsupportedImageFormatException>()),
    );
  });

  test('a detailed photo that has to be converted still fits the upload limit',
      () async {
    // Random pixels do not compress, so this is as large as a converted photo can get.
    const width = 1280, height = 960;
    final random = Random(1);
    final pixels = Uint8List(width * height * 4);
    for (var i = 0; i < pixels.length; i++) {
      pixels[i] = i % 4 == 3 ? 255 : random.nextInt(256);
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: width,
      height: height,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    final codec = await descriptor.instantiateCodec();
    final image = (await codec.getNextFrame()).image;
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();
    expect(png.length, greaterThan(3000000));

    final photo = await prepareBottlePhoto(png);
    expect(photo.bytes.length, lessThanOrEqualTo(2500000));
    expect(photo.aspectRatio, closeTo(width / height, 0.01));
    final (w, h, _) = await _decode(photo.bytes);
    expect(w, greaterThan(640));
    expect(w / h, closeTo(width / height, 0.01));
  });
}
