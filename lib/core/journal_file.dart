import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:path/path.dart' as p;

import 'models.dart';

const historyRetention = Duration(days: 7);
// A record can contain the full batch manifest and all item receipts.
const maxJournalBytes = 256 * 1024;

Future<Object?> readJournalFile(
  File file, {
  int maxBytes = maxJournalBytes,
}) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in file.openRead(0, maxBytes + 1)) {
    bytes.add(chunk);
  }
  if (bytes.length > maxBytes) {
    throw const FormatException('本机传输记录超过大小限制');
  }
  return jsonDecode(utf8.decode(bytes.takeBytes()));
}

Future<void> replaceJournalFile(File destination, Object record) =>
    replaceJournalBytes(destination, utf8.encode(jsonEncode(record)));

Future<void> replaceJournalBytes(
  File destination,
  List<int> bytes, {
  DateTime? modifiedAt,
}) async {
  final directory = destination.parent;
  await directory.create(recursive: true);
  final staged = await File(
    p.join(directory.path, '.zero-${newJobId()}.part'),
  ).create(exclusive: true);
  try {
    await staged.writeAsBytes(bytes, flush: true);
    if (modifiedAt != null) await staged.setLastModified(modifiedAt);
    await staged.rename(destination.path);
  } finally {
    await removePartial(staged);
  }
}

Future<void> removePartial(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // Leave the partial for the next startup cleanup.
  }
}
