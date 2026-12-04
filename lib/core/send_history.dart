import 'dart:io';

import 'package:path/path.dart' as p;

import 'journal_file.dart';
import 'models.dart';
import 'transfer_service.dart';

class SendHistory {
  const SendHistory(this.directory);

  final Directory directory;

  Future<void> save(OutgoingTransfer job, {bool payloadStarted = false}) async {
    if (!jobIdPattern.hasMatch(job.id)) {
      throw const FormatException('无效的发送任务标识');
    }
    final peer = job.peer;
    final complete =
        !job.needsReceipt && job.results.length == job.offers.length;
    final outstanding = payloadStarted && !complete;
    final needsReceipt = job.needsReceipt || outstanding;
    await replaceJournalFile(File(p.join(directory.path, '${job.id}.json')), {
      'createdAt': job.createdAt.toUtc().toIso8601String(),
      'endpoint': job.endpoint.toString(),
      if (peer != null) 'peer': {'name': peer.name, 'id': peer.fingerprint},
      if (peer == null && job.expectedFingerprint != null)
        'target': job.expectedFingerprint,
      'offers': job.offers.map((offer) => offer.toJson()).toList(),
      'receipt': BatchReceipt(
        id: job.id,
        itemCount: job.offers.length,
        complete: complete,
        items: job.results,
      ).toJson(),
      'ended': job.ended || complete,
      'needsReceipt': needsReceipt,
      if (job.retrySource case final source?)
        'retryOf': {'id': source.jobId, 'indices': source.itemIndices},
      if (outstanding || job.onlyNextUnconfirmed) 'onlyNextUnconfirmed': true,
      if (outstanding) 'checkpointRequired': true,
      'failure': ?job.failure,
    });
  }

  Future<({List<OutgoingTransfer> jobs, int unreadable})> load() async {
    final jobs = <OutgoingTransfer>[];
    var unreadable = 0;
    if (!await directory.exists()) return (jobs: jobs, unreadable: unreadable);
    final cutoff = DateTime.now().subtract(historyRetention);
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (partialFilePattern.hasMatch(name)) {
        await removePartial(entity);
        continue;
      }
      final id = p.basenameWithoutExtension(name);
      if (name != '$id.json' || !jobIdPattern.hasMatch(id)) continue;
      try {
        final job = _restore(id, await readJournalFile(entity));
        if (job.createdAt.isBefore(cutoff)) {
          await removePartial(entity);
        } else {
          jobs.add(job);
        }
      } on Exception {
        unreadable++;
      }
    }
    final byId = {for (final job in jobs) job.id: job};
    for (final retry in jobs) {
      if (retry.retrySource case final source?) {
        byId[source.jobId]?.registerRetry(retry);
      }
    }
    jobs.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return (jobs: jobs, unreadable: unreadable);
  }

  OutgoingTransfer _restore(String id, Object? value) {
    final fields = jsonObject(value);
    final createdAt = DateTime.parse(jsonString(fields, 'createdAt'));
    final endpoint = Endpoint.parse(jsonString(fields, 'endpoint'));
    final storedReceipt = jsonObject(fields['receipt']);
    final receipt = BatchReceipt.fromJson(storedReceipt);
    final entries = fields['offers'];
    if (endpoint == null ||
        receipt.id != id ||
        entries is! List<Object?> ||
        entries.length != receipt.itemCount) {
      throw const FormatException('无效的发送记录');
    }
    final offers = entries.map(ItemOffer.fromJson).toList();
    validateBatch(offers);
    final peer = _readPeer(fields['peer']);
    final ended = jsonBool(fields, 'ended');
    final wasWaitingForReceipt = jsonBool(fields, 'needsReceipt');
    final legacyComplete =
        receipt.complete && storedReceipt['complete'] == false;
    final needsReceipt = wasWaitingForReceipt && !legacyComplete;
    final onlyNextUnconfirmed = fields['onlyNextUnconfirmed'] ?? false;
    final failure = fields['failure'];
    if ((wasWaitingForReceipt &&
            (peer == null || (receipt.complete && !legacyComplete))) ||
        onlyNextUnconfirmed is! bool ||
        (onlyNextUnconfirmed && !wasWaitingForReceipt) ||
        (failure != null && failure is! String)) {
      throw const FormatException('无效的发送状态');
    }
    return OutgoingTransfer.restored(
      endpoint: endpoint,
      offers: offers,
      id: id,
      createdAt: createdAt,
      peer: peer,
      targetFingerprint: switch (fields['target']) {
        final String id when fingerprintPattern.hasMatch(id) => id,
        _ => null,
      },
      failure: legacyComplete && (wasWaitingForReceipt || !ended)
          ? null
          : ended
          ? failure as String?
          : needsReceipt
          ? '上次发送中断，请查询接收回执'
          : '上次发送在传输内容前中断',
      needsReceipt: needsReceipt,
      results: receipt.items,
      // Earlier active records may precede a failed write that did not stop sending.
      onlyNextUnconfirmed:
          needsReceipt &&
          onlyNextUnconfirmed &&
          (ended || fields['checkpointRequired'] == true),
      retrySource: _readRetrySource(fields['retryOf'], offers.length),
    );
  }

  RetrySource? _readRetrySource(Object? value, int itemCount) {
    if (value case {
      'id': final String id,
      'indices': final List<Object?> entries,
    } when jobIdPattern.hasMatch(id) && entries.length == itemCount) {
      final indices = <int>[];
      for (final entry in entries) {
        if (entry is! int ||
            entry < 0 ||
            entry >= maxBatchItems ||
            (indices.isNotEmpty && entry <= indices.last)) {
          return null;
        }
        indices.add(entry);
      }
      return (jobId: id, itemIndices: List.unmodifiable(indices));
    }
    return null;
  }

  PeerIdentity? _readPeer(Object? value) {
    if (value == null) return null;
    final fields = jsonObject(value);
    final name = jsonString(fields, 'name');
    final id = jsonString(fields, 'id');
    if (!validAlias(name) || !fingerprintPattern.hasMatch(id)) {
      throw const FormatException('无效的接收设备身份');
    }
    return PeerIdentity(name, id);
  }
}
