import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'connection.dart';
import 'models.dart';
import 'received_files.dart';
import 'resume_store.dart';

// Leave time to send the failed item trailer before the peer's idle timeout.
const _sourceReadTimeout = Duration(seconds: 20);

class ReceivedItem {
  const ReceivedItem(this.receipt, {this.file, this.text});

  final ItemReceipt receipt;
  final ReceivedFile? file;
  final String? text;
}

typedef ResumeCheckpoint = ({int offset, String? digest});

Future<String?> sendItem(
  SecureLink link,
  SendItem item,
  void Function(int) onBytes, {
  ResumeCheckpoint? checkpoint,
  void Function(int)? onResumed,
}) async {
  link.checkOpen();
  final digest = _DigestSink();
  final hash = sha256.startChunkedConversion(digest);
  final iterator = _source(item);
  void Function()? cancelRead;
  if (iterator != null) {
    // Canceling the iterator releases moveNext even if source cleanup is slow.
    cancelRead = () => iterator.cancel().ignore();
    unawaited(link.whenClosing.then<void>((_) => cancelRead?.call()));
  }
  var sent = 0;
  final resumeOffset = checkpoint?.offset ?? 0;
  var checked = resumeOffset == 0;
  final prefixDigest = _DigestSink();
  final prefixHash = checked
      ? null
      : sha256.startChunkedConversion(prefixDigest);
  var prefixClosed = false;
  var announced = false;
  Future<void> ready() async {
    if (checkpoint != null && !announced) {
      announced = true;
      await link.send('resumeReady');
    }
  }

  var readable = iterator != null;
  var resumeMismatch = false;
  var readTimedOut = false;
  try {
    if (checked) await ready();
    while (iterator != null && !link.isClosed) {
      try {
        final hasBytes = await iterator.moveNext().timeout(_sourceReadTimeout);
        if (!hasBytes || link.isClosed) break;
      } on FileSystemException {
        readable = false;
        break;
      } on TimeoutException {
        readable = false;
        readTimedOut = true;
        break;
      }
      final bytes = iterator.current;
      if (bytes.length > item.offer.size - sent) {
        readable = false;
        break;
      }
      var availableFrom = 0;
      if (!checked) {
        availableFrom = math.min(bytes.length, resumeOffset - sent);
        final prefix = bytes.sublist(0, availableFrom);
        prefixHash!.add(prefix);
        hash.add(prefix);
        sent += availableFrom;
        if (sent == resumeOffset) {
          prefixHash.close();
          prefixClosed = true;
          checked = true;
          if (prefixDigest.value != checkpoint!.digest) {
            resumeMismatch = true;
            break;
          }
          onResumed?.call(resumeOffset);
          onBytes(resumeOffset);
          await ready();
        }
      }
      for (
        var offset = availableFrom;
        offset < bytes.length;
        offset += link.maxBlockSize
      ) {
        final end = math.min(offset + link.maxBlockSize, bytes.length);
        final chunk = bytes is Uint8List
            ? Uint8List.sublistView(bytes, offset, end)
            : bytes.sublist(offset, end);
        hash.add(chunk);
        await link.writeBlock(chunk);
        sent += chunk.length;
        onBytes(chunk.length);
      }
    }
  } finally {
    cancelRead = null;
    if (!prefixClosed) prefixHash?.close();
    hash.close();
    final cleanup = iterator?.cancel();
    if (cleanup != null) {
      if (link.isClosed || readTimedOut) {
        cleanup.ignore();
      } else {
        await Future.any<void>([cleanup, link.whenClosing]);
      }
    }
  }
  link.checkOpen();
  await ready();
  final result =
      readable && checked && !resumeMismatch && sent == item.offer.size
      ? digest.value
      : null;
  await link.writeBlock(const []);
  await link.send('itemEnd', {
    'digest': result,
    if (resumeMismatch) 'resumeMismatch': true,
  });
  return result;
}

StreamIterator<List<int>>? _source(SendItem item) {
  try {
    return StreamIterator(item.openRead().where((bytes) => bytes.isNotEmpty));
  } on FileSystemException {
    return null;
  }
}

enum _FileActivity { idle, staging, writing, cleaning, publishing }

Future<ReceivedItem> receiveItem(
  SecureLink link,
  ItemOffer item,
  int index,
  ReceiveDestination destination,
  void Function(int) onBytes, {
  required Future<void> Function(String? location) recordPublishing,
  required void Function(Future<void>) holdFileCleanup,
  required Future<void> Function(ReceivedItem) settlePublication,
  Future<ResumeStagedFile> Function()? resume,
}) {
  var activity = _FileActivity.idle;
  var closing = false;
  final result = item.kind == ItemKind.text ? null : Completer<ReceivedItem>();
  late final Future<ReceivedItem> transfer;

  void detach(Object error, [StackTrace? stack]) {
    if (result == null || result.isCompleted) return;
    final publishing = activity == _FileActivity.publishing;
    // Hold the storage until the file operation and any publication receipt settle.
    holdFileCleanup(
      transfer.then<void>((item) async {
        if (publishing) await settlePublication(item);
      }, onError: (Object _) {}),
    );
    result.completeError(error, stack);
  }

  void detachIfClosing() {
    if (closing && activity != _FileActivity.idle) {
      try {
        link.checkOpen();
      } on TransferException catch (error, stack) {
        detach(error, stack);
      }
    }
  }

  transfer = _receiveItem(
    link,
    item,
    index,
    destination,
    onBytes,
    onActivity: (phase) {
      activity = phase;
      detachIfClosing();
    },
    onTerminalCleanup: detach,
    recordPublishing: recordPublishing,
    resume: resume,
  );
  if (result == null) return transfer;
  unawaited(
    transfer.then<void>(
      (item) {
        if (!result.isCompleted) result.complete(item);
      },
      onError: (Object error, StackTrace stack) {
        if (!result.isCompleted) result.completeError(error, stack);
      },
    ),
  );
  unawaited(
    link.whenClosing.then((_) {
      closing = true;
      detachIfClosing();
    }),
  );
  return result.future;
}

Future<ReceivedItem> _receiveItem(
  SecureLink link,
  ItemOffer item,
  int index,
  ReceiveDestination destination,
  void Function(int) onBytes, {
  required void Function(_FileActivity) onActivity,
  required void Function(Object, StackTrace) onTerminalCleanup,
  required Future<void> Function(String? location) recordPublishing,
  required Future<ResumeStagedFile> Function()? resume,
}) async {
  final text = item.kind == ItemKind.text ? BytesBuilder(copy: false) : null;
  final digest = _DigestSink();
  final hash = sha256.startChunkedConversion(digest);
  StagedFile? staged;
  ItemOutcome? storageError;
  (Object, StackTrace)? terminalError;
  var cleanupActivity = _FileActivity.cleaning;
  var discardCheckpoint = false;
  var size = 0;
  ReceivedItem failed(ItemOutcome outcome) =>
      ReceivedItem(ItemReceipt(index: index, outcome: outcome));

  try {
    if (text == null) {
      link.checkOpen();
      link.watchForPeerClose();
      try {
        onActivity(_FileActivity.staging);
        staged = resume == null ? await destination.stage() : await resume();
        if (staged case final ResumeStagedFile checkpoint
            when checkpoint.offset > 0) {
          final prefixDigest = _DigestSink();
          final prefixHash = sha256.startChunkedConversion(prefixDigest);
          try {
            await for (final bytes in checkpoint.readPrefix()) {
              link.checkOpen();
              prefixHash.add(bytes);
              hash.add(bytes);
              size += bytes.length;
            }
          } finally {
            prefixHash.close();
          }
          if (size != checkpoint.offset) {
            throw const TransferException('接收端暂存内容已变化，请重新发送该文件');
          }
          await link.send('checkpoint', {
            'offset': size,
            'digest': prefixDigest.value,
          });
          onBytes(size);
        } else if (resume != null) {
          await link.send('checkpoint', {'offset': 0});
        }
      } on FileSystemException catch (error) {
        if (size != 0) rethrow;
        storageError = _writeFailure(error);
        await staged?.discard();
        staged = null;
        if (resume != null) await link.send('checkpoint', {'offset': 0});
      } finally {
        onActivity(_FileActivity.idle);
      }
      if (resume != null) {
        await link.receive({
          'resumeReady',
        }, headerTimeout: resumePreparationTimeout);
      }
    }
    while (await link.readBlock(item.size - size, (chunk) async {
          hash.add(chunk);
          size += chunk.length;
          text?.add(chunk);
          if (staged case final target?) {
            try {
              link.watchForPeerClose();
              onActivity(_FileActivity.writing);
              await target.write(chunk);
            } on FileSystemException catch (error) {
              storageError = _writeFailure(error);
              await target.discard();
              staged = null;
            } finally {
              onActivity(_FileActivity.idle);
            }
          }
          link.checkOpen();
          onBytes(chunk.length);
        }) !=
        0) {}
    hash.close();
    final trailer = await link.receive({'itemEnd'});
    final expected = trailer['digest'];
    if (staged case final ResumeStagedFile checkpoint
        when expected == null &&
            trailer['resumeMismatch'] == true &&
            checkpoint.offset > 0 &&
            checkpoint.offset == size) {
      discardCheckpoint = true;
      return failed(ItemOutcome.resume);
    }
    if (expected == null) return failed(ItemOutcome.source);
    if (expected != digest.value || size != item.size) {
      return failed(ItemOutcome.integrity);
    }
    if (storageError case final failure?) return failed(failure);
    if (text != null) {
      try {
        return ReceivedItem(
          ItemReceipt(
            index: index,
            outcome: ItemOutcome.saved,
            savedName: '文本',
            digest: digest.value,
          ),
          text: utf8.decode(text.takeBytes()),
        );
      } on FormatException {
        return failed(ItemOutcome.encoding);
      }
    }
    final target = staged!;
    link.checkOpen();
    link.watchForPeerClose();
    try {
      onActivity(_FileActivity.writing);
      await target.finish();
    } on FileSystemException catch (error) {
      return failed(_writeFailure(error));
    } finally {
      onActivity(_FileActivity.idle);
    }
    link.checkOpen();
    // The journal must cover the interval when the filesystem may publish.
    await recordPublishing(target.location);
    if (link.isClosed) {
      await recordPublishing(null);
      link.checkOpen();
    }
    try {
      cleanupActivity = _FileActivity.publishing;
      onActivity(cleanupActivity);
      final file = await target.publish(item.name);
      staged = null;
      return ReceivedItem(
        ItemReceipt(
          index: index,
          outcome: ItemOutcome.saved,
          savedName: file.name,
          digest: digest.value,
        ),
        file: file,
      );
    } on FileSystemException catch (error) {
      return failed(_writeFailure(error));
    }
  } catch (error, stack) {
    terminalError = (error, stack);
    rethrow;
  } finally {
    if (staged case final target?) {
      if (terminalError case final failure?) {
        onTerminalCleanup(failure.$1, failure.$2);
      } else {
        link.watchForPeerClose();
        onActivity(cleanupActivity);
      }
      if (target is ResumeStagedFile &&
          !discardCheckpoint &&
          (link.isClosed ||
              terminalError?.$1 is SocketException ||
              terminalError?.$1 is TimeoutException ||
              terminalError?.$1 is TransferException &&
                  (terminalError!.$1 as TransferException).message == '连接中断')) {
        await target.preserve();
      } else {
        await target.discard();
      }
    }
  }
}

ItemOutcome _writeFailure(FileSystemException error) =>
    isDiskFull(error) ? ItemOutcome.diskFull : ItemOutcome.write;

class _DigestSink implements Sink<Digest> {
  late String value;

  @override
  void add(Digest data) => value = data.toString();

  @override
  void close() {}
}
