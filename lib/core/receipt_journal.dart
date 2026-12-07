import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'journal_file.dart';
import 'models.dart';

class RecordedIncoming {
  const RecordedIncoming(
    this.fingerprint,
    this.updatedAt,
    this.receipt, {
    this.offers = const [],
    this.savedLocations = const {},
    this.publishingLocation,
    this.startedAt,
  });

  final String fingerprint;
  final DateTime updatedAt;
  final DateTime? startedAt;
  DateTime get activityAt => startedAt ?? updatedAt;
  final BatchReceipt receipt;
  final List<ItemOffer> offers;
  final Map<int, String> savedLocations;
  final String? publishingLocation;
}

class ReceiptReadException implements Exception {
  const ReceiptReadException();
}

class ReceiptJournal {
  ReceiptJournal(this.directory);

  final Directory directory;
  int _historyMicros = 0;

  Future<BatchReceipt?> find(String fingerprint, String id) async {
    final file = _file(fingerprint, id);
    try {
      final receipt = BatchReceipt.fromJson(await _read(file));
      if (receipt.id != id) throw const ReceiptReadException();
      return receipt;
    } on PathNotFoundException {
      return null;
    } on FileSystemException {
      throw const ReceiptReadException();
    } on FormatException {
      throw const ReceiptReadException();
    }
  }

  Future<void> save(
    String fingerprint,
    BatchReceipt receipt, {
    List<ItemOffer> offers = const [],
    Map<int, String> savedLocations = const {},
    String? publishingLocation,
    bool preserveHistoryOrder = false,
  }) async {
    final byLocation = <String, List<int>>{};
    for (final MapEntry(key: index, value: location)
        in savedLocations.entries) {
      byLocation.putIfAbsent(location, () => []).add(index);
    }
    final location = _publishingLocation(publishingLocation, receipt, offers);
    final file = _file(fingerprint, receipt.id);
    DateTime? modifiedAt;
    DateTime? previousUpdate;
    if (preserveHistoryOrder) {
      try {
        final modified = await file.lastModified();
        previousUpdate = _historyDate(await _read(file), modified);
        modifiedAt = modified;
      } on PathNotFoundException {
        // A receipt removed before publication settles can be recreated.
      }
    }
    final updated = previousUpdate ?? _nextHistoryDate();
    final record = {
      ...receipt.toJson(),
      'updatedAt': updated.toUtc().toIso8601String(),
      if (receipt.startedAt case final start?)
        'startedAt': start.toUtc().toIso8601String(),
      if (offers.isNotEmpty)
        'offers': offers.map((offer) => offer.toJson()).toList(),
      if (byLocation.isNotEmpty) 'savedLocations': byLocation,
      'publishingLocation': ?location,
    };
    var bytes = utf8.encode(jsonEncode(record));
    if (bytes.length > maxJournalBytes && byLocation.isNotEmpty) {
      record.remove('savedLocations');
      bytes = utf8.encode(jsonEncode(record));
    }
    if (bytes.length > maxJournalBytes && location != null) {
      record.remove('publishingLocation');
      bytes = utf8.encode(jsonEncode(record));
    }
    await replaceJournalBytes(file, bytes, modifiedAt: modifiedAt);
  }

  Future<RecordedIncoming?> recoverLatest() async =>
      (await recoverRecent(limit: 1)).firstOrNull;

  Future<List<RecordedIncoming>> recoverRecent({int limit = 100}) async {
    assert(limit > 0);
    await directory.create(recursive: true);
    final cutoff = DateTime.now().subtract(historyRetention);
    final records = <RecordedIncoming>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (partialFilePattern.hasMatch(name)) {
        await removePartial(entity);
        continue;
      }
      final match = _journalPattern.firstMatch(name);
      if (match == null) continue;
      try {
        final modified = await entity.lastModified();
        if (modified.isBefore(cutoff)) {
          await removePartial(entity);
          continue;
        }
        final fields = await _read(entity);
        final updated = _historyDate(fields, modified);
        if (records.length == limit &&
            !updated.isAfter(records.last.updatedAt)) {
          continue;
        }
        final receipt = BatchReceipt.fromJson(fields);
        if (receipt.id != match[2]) continue;
        final offers = _readOffers(fields['offers'], receipt.itemCount);
        final record = RecordedIncoming(
          match[1]!,
          updated,
          receipt,
          startedAt: switch (fields['startedAt']) {
            final String start => DateTime.tryParse(start),
            _ => null,
          },
          offers: offers,
          savedLocations: _readLocations(
            fields['savedLocations'],
            receipt,
            offers,
          ),
          publishingLocation: _publishingLocation(
            fields['publishingLocation'],
            receipt,
            offers,
          ),
        );
        final before = records.indexWhere(
          (entry) => updated.isAfter(entry.updatedAt),
        );
        if (before < 0) {
          records.add(record);
        } else {
          records.insert(before, record);
        }
        if (records.length > limit) records.removeLast();
      } on FileSystemException {
        // Other receipts are still available if this file cannot be read.
      } on FormatException {
        // Keep damaged records for diagnosis without displaying them.
      }
    }
    final latest = records.firstOrNull;
    if (latest != null &&
        latest.updatedAt.microsecondsSinceEpoch > _historyMicros) {
      _historyMicros = latest.updatedAt.microsecondsSinceEpoch;
    }
    return records;
  }

  DateTime _nextHistoryDate() {
    final now = DateTime.now().microsecondsSinceEpoch;
    _historyMicros = now > _historyMicros ? now : _historyMicros + 1;
    return DateTime.fromMicrosecondsSinceEpoch(_historyMicros, isUtc: true);
  }

  DateTime _historyDate(Map<String, Object?> fields, DateTime modified) {
    final value = fields['updatedAt'];
    return value is String ? DateTime.tryParse(value) ?? modified : modified;
  }

  String? _publishingLocation(
    Object? value,
    BatchReceipt receipt,
    List<ItemOffer> offers,
  ) =>
      receipt.publishing == true &&
          offers.elementAtOrNull(receipt.items.length)?.kind == ItemKind.file &&
          value is String &&
          value.isNotEmpty
      ? value
      : null;

  Map<int, String> _readLocations(
    Object? value,
    BatchReceipt receipt,
    List<ItemOffer> offers,
  ) {
    if (value is! Map<String, Object?> || offers.isEmpty) return const {};
    final locations = <int, String>{};
    for (final MapEntry(key: location, value: indices) in value.entries) {
      if (location.isEmpty || indices is! List<Object?>) continue;
      for (final index in indices) {
        if (index is int &&
            index >= 0 &&
            index < receipt.items.length &&
            receipt.items[index].saved &&
            offers[index].kind == ItemKind.file) {
          locations.putIfAbsent(index, () => location);
        }
      }
    }
    return Map.unmodifiable(locations);
  }

  Future<Map<String, Object?>> _read(File file) async =>
      jsonObject(await readJournalFile(file));

  List<ItemOffer> _readOffers(Object? value, int itemCount) {
    if (value is! List<Object?> || value.length != itemCount) return const [];
    try {
      final offers = value.map(ItemOffer.fromJson).toList();
      validateBatch(offers);
      return List.unmodifiable(offers);
    } on FormatException {
      return const [];
    } on TransferException {
      return const [];
    }
  }

  File _file(String fingerprint, String id) {
    if (!fingerprintPattern.hasMatch(fingerprint) ||
        !jobIdPattern.hasMatch(id)) {
      throw const FormatException('无效的任务标识');
    }
    return File(p.join(directory.path, '$fingerprint-$id.json'));
  }
}

final _journalPattern = RegExp(r'^([0-9a-f]{64})-([0-9a-f]{32})\.json$');
