import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

const protocolVersion = 1;
const maxBatchItems = 128;
const maxBatchBytes = 64 * 1024 * 1024 * 1024;
const maxTextBytes = 256 * 1024;
const maxOfferedFilenameBytes = 220;
const defaultTransferPort = 47591;

final _random = Random.secure();
final _unsafeCharacters = RegExp(
  r'[\x00-\x1f\x7f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]',
);
final _unsafeFilename = RegExp(r'[<>:"/\\|?*]');
final _reservedFilename = RegExp(
  r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$',
  caseSensitive: false,
);
final jobIdPattern = RegExp(r'^[0-9a-f]{32}$');
final fingerprintPattern = RegExp(r'^[0-9a-f]{64}$');
final partialFilePattern = RegExp(r'^\.zero-[0-9a-f]{32}\.part$');

Uint8List randomBytes(int count) =>
    Uint8List.fromList(List<int>.generate(count, (_) => _random.nextInt(256)));

String newJobId() => hexBytes(randomBytes(16));

String hexBytes(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

bool validAlias(String value) =>
    value.trim() == value &&
    value.isNotEmpty &&
    value.length <= 48 &&
    !_unsafeCharacters.hasMatch(value);

bool validFilename(String value, {int maxBytes = 240}) =>
    value.isNotEmpty &&
    utf8.encode(value).length <= maxBytes &&
    !value.endsWith('.') &&
    !value.endsWith(' ') &&
    !_unsafeCharacters.hasMatch(value) &&
    !_unsafeFilename.hasMatch(value) &&
    !_reservedFilename.hasMatch(value.split('.').first.trimRight()) &&
    !partialFilePattern.hasMatch(value.toLowerCase());

Map<String, Object?> jsonObject(Object? value) {
  if (value is! Map<String, Object?>) {
    throw const FormatException('无效的协议消息');
  }
  return value;
}

String jsonString(Map<String, Object?> fields, String key) {
  final value = fields[key];
  if (value is! String) throw const FormatException('协议字段缺失');
  return value;
}

bool jsonBool(Map<String, Object?> fields, String key) {
  final value = fields[key];
  if (value is! bool) throw const FormatException('协议字段缺失');
  return value;
}

class TransferException implements Exception {
  const TransferException(this.message);
  final String message;

  @override
  String toString() => message;
}

class Endpoint {
  const Endpoint(this.address, this.port);

  final InternetAddress address;
  final int port;

  static Endpoint? parse(String value) {
    final parts = value.trim().split(':');
    if (parts.length != 2) return null;
    final address = InternetAddress.tryParse(parts.first);
    final port = int.tryParse(parts.last);
    if (address == null ||
        address.type != InternetAddressType.IPv4 ||
        address.rawAddress.first == 0 ||
        address.rawAddress.first >= 224 ||
        port == null ||
        port < 1 ||
        port > 65535) {
      return null;
    }
    return Endpoint(address, port);
  }

  @override
  bool operator ==(Object other) =>
      other is Endpoint && other.address == address && other.port == port;

  @override
  int get hashCode => Object.hash(address, port);

  @override
  String toString() => '${address.address}:$port';
}

class PeerIdentity {
  const PeerIdentity(this.name, this.fingerprint, {this.device});

  final String name;
  final String fingerprint;
  final DeviceDescription? device;

  String get shortId => fingerprint.substring(0, 8).toUpperCase();
}

class DeviceDescription {
  const DeviceDescription(this.system, this.deviceName, {this.model});

  factory DeviceDescription.fromJson(Object? value) {
    final fields = jsonObject(value);
    final system = jsonString(fields, 'system');
    final name = jsonString(fields, 'name');
    final model = fields['model'];
    if (!validAlias(system) ||
        !validAlias(name) ||
        (model != null && (model is! String || !validAlias(model)))) {
      throw const FormatException('无效的设备资料');
    }
    return DeviceDescription(system, name, model: model as String?);
  }

  final String system;
  final String deviceName;
  final String? model;

  Map<String, String> toJson() => {
    'system': system,
    'name': deviceName,
    'model': ?model,
  };
}

enum ItemKind { file, text }

class ItemOffer {
  const ItemOffer(this.kind, this.name, this.size, {this.resumeKey});

  factory ItemOffer.fromJson(Object? value) {
    final fields = jsonObject(value);
    final kind = switch (fields['kind']) {
      'file' => ItemKind.file,
      'text' => ItemKind.text,
      _ => throw const FormatException('不支持的条目类型'),
    };
    final name = jsonString(fields, 'name');
    final size = fields['size'];
    final resume = fields['resumeKey'];
    if (size is! int ||
        size < 0 ||
        size > maxBatchBytes ||
        (resume != null &&
            (kind != ItemKind.file ||
                resume is! String ||
                !jobIdPattern.hasMatch(resume))) ||
        (kind == ItemKind.text && (size > maxTextBytes || name != '文本')) ||
        (kind == ItemKind.file &&
            !validFilename(name, maxBytes: maxOfferedFilenameBytes))) {
      throw const FormatException('文件名或条目大小无效');
    }
    return ItemOffer(kind, name, size, resumeKey: resume as String?);
  }

  final ItemKind kind;
  final String name;
  final int size;
  final String? resumeKey;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'name': name,
    'size': size,
    'resumeKey': ?resumeKey,
  };
}

class SendItem {
  const SendItem(this.offer, this.openRead) : textValue = null;

  const SendItem._withText(this.offer, this.openRead, this.textValue);

  factory SendItem.text(String text) {
    final bytes = utf8.encode(text);
    if (bytes.length > maxTextBytes) {
      throw const TransferException('单条文本最多 256 KiB');
    }
    return SendItem._withText(
      ItemOffer(ItemKind.text, '文本', bytes.length),
      () => Stream.value(bytes),
      text,
    );
  }

  final ItemOffer offer;
  final Stream<List<int>> Function() openRead;
  final String? textValue;
}

int batchSize(Iterable<ItemOffer> items) =>
    items.fold(0, (total, item) => total + item.size);

void validateBatch(List<ItemOffer> items) {
  if (items.isEmpty || items.length > maxBatchItems) {
    throw const TransferException('每批可传输 1 到 128 项');
  }
  if (items.where((item) => item.kind == ItemKind.text).length > 1) {
    throw const TransferException('每批可传输一条文本');
  }
  if (batchSize(items) > maxBatchBytes) {
    throw const TransferException('单批大小超过 64 GiB');
  }
}

enum ItemOutcome {
  saved('已接收'),
  source('来源读取失败或文件已变化'),
  integrity('长度或 SHA-256 校验失败'),
  resume('续传暂存与来源文件不一致，请重新发送该文件'),
  diskFull('接收空间不足'),
  write('无法保存到接收位置'),
  encoding('文本编码无效');

  const ItemOutcome(this.label);
  final String label;
}

class ItemReceipt {
  const ItemReceipt({
    required this.index,
    required this.outcome,
    this.savedName,
    this.digest,
  });

  factory ItemReceipt.fromJson(Object? value) {
    final fields = jsonObject(value);
    final outcome = ItemOutcome.values
        .where((value) => value.name == fields['outcome'])
        .firstOrNull;
    final index = fields['index'];
    final name = fields['name'];
    final digest = fields['digest'];
    if (outcome == null ||
        index is! int ||
        index < 0 ||
        index >= maxBatchItems ||
        (outcome == ItemOutcome.saved
            ? name is! String ||
                  !validFilename(name) ||
                  digest is! String ||
                  !fingerprintPattern.hasMatch(digest)
            : name != null || digest != null)) {
      throw const FormatException('无效的条目回执');
    }
    return ItemReceipt(
      index: index,
      outcome:
          outcome == ItemOutcome.integrity && fields['resumeMismatch'] == true
          ? ItemOutcome.resume
          : outcome,
      savedName: name as String?,
      digest: digest as String?,
    );
  }

  final int index;
  final ItemOutcome outcome;
  final String? savedName;
  final String? digest;

  bool get saved => outcome == ItemOutcome.saved;

  Map<String, Object?> toJson() => {
    'index': index,
    'outcome': outcome == ItemOutcome.resume
        ? ItemOutcome.integrity.name
        : outcome.name,
    if (outcome == ItemOutcome.resume) 'resumeMismatch': true,
    if (savedName != null) 'name': savedName,
    if (digest != null) 'digest': digest,
  };
}

class BatchReceipt {
  BatchReceipt({
    required this.id,
    required this.itemCount,
    required this.complete,
    required List<ItemReceipt> items,
    this.publishing,
    this.startedAt,
  }) : items = List.unmodifiable(items);

  // Local journal metadata. Transfer receipts keep their existing wire format.
  final DateTime? startedAt;

  factory BatchReceipt.fromJson(Object? value) {
    final fields = jsonObject(value);
    final id = jsonString(fields, 'id');
    final count = fields['count'];
    jsonBool(fields, 'complete');
    final records = fields['items'];
    final publishing = fields['publishing'];
    if (!jobIdPattern.hasMatch(id) ||
        count is! int ||
        count < 1 ||
        count > maxBatchItems ||
        records is! List<Object?> ||
        records.length > count ||
        (publishing != null && publishing is! bool)) {
      throw const FormatException('无效的任务回执');
    }
    final items = records.map(ItemReceipt.fromJson).toList();
    for (var index = 0; index < items.length; index++) {
      if (items[index].index != index) {
        throw const FormatException('无效的条目序号');
      }
    }
    return BatchReceipt(
      id: id,
      itemCount: count,
      // Earlier records can contain every outcome before the final marker.
      complete: items.length == count,
      items: items,
      publishing: items.length == count ? null : publishing as bool?,
    );
  }

  final String id;
  final int itemCount;
  final bool complete;
  final List<ItemReceipt> items;
  // Older receipts omit this field. Only the next item can be publishing.
  final bool? publishing;

  Map<String, Object?> toJson() => {
    'id': id,
    'count': itemCount,
    'complete': complete,
    'items': items.map((item) => item.toJson()).toList(),
    'publishing': ?publishing,
  };
}

class TransferProgress {
  const TransferProgress({
    required this.itemName,
    required this.itemNumber,
    required this.itemCount,
    required this.bytes,
    required this.totalBytes,
    required this.bytesPerSecond,
  });

  final String itemName;
  final int itemNumber;
  final int itemCount;
  final int bytes;
  final int totalBytes;
  final double bytesPerSecond;
}
