import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

/// Asks where to save the hours CSV and writes it there.
Future<void> exportHoursCsv({
  required String fileName,
  required Uint8List bytes,
}) =>
    FilePicker.platform.saveFile(
      dialogTitle: 'Export hours',
      fileName: fileName,
      bytes: bytes,
    );
