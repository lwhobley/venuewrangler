// dart:html is needed for the browser download; this file is only compiled for web builds.
// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:html' as html;
import 'dart:typed_data';

/// Web download of the hours CSV: file_picker has no `saveFile` on web, so the bytes go
/// through a temporary object URL and an anchor click.
Future<void> exportHoursCsv({
  required String fileName,
  required Uint8List bytes,
}) async {
  final url = html.Url.createObjectUrlFromBlob(html.Blob([bytes], 'text/csv'));
  html.AnchorElement(href: url)
    ..download = fileName
    ..click();
  html.Url.revokeObjectUrl(url);
}
