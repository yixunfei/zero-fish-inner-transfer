import 'dart:io';

import '../core/chat_message.dart';
import '../core/journal_file.dart';
import '../core/models.dart';

const _historyLimit = 100;
const maxChatRecipients = 8;

class ChatEntry {
  const ChatEntry({
    required this.peer,
    required this.message,
    required this.sent,
    required this.at,
    required this.delivered,
    this.failure,
  });

  factory ChatEntry.fromJson(Object? value) {
    final json = jsonObject(value);
    final peer = jsonString(json, 'peer');
    if (!fingerprintPattern.hasMatch(peer)) {
      throw const FormatException('无效的聊天设备记录');
    }
    return ChatEntry(
      peer: peer,
      message: ChatMessage.fromJson(json),
      sent: jsonBool(json, 'sent'),
      delivered: jsonBool(json, 'delivered'),
      at: DateTime.parse(jsonString(json, 'at')),
      failure: json['failure'] as String?,
    );
  }

  final String peer;
  final ChatMessage message;
  final bool sent;
  final DateTime at;
  final bool delivered;
  final String? failure;

  (String, bool, String) get key => (peer, sent, message.id);

  ChatEntry withResult(String? error) => ChatEntry(
    peer: peer,
    message: message,
    sent: sent,
    at: at,
    delivered: error == null,
    failure: error,
  );

  Map<String, Object?> toJson() => {
    ...message.toJson(),
    'peer': peer,
    'sent': sent,
    'at': at.toIso8601String(),
    'delivered': delivered,
    if (failure != null) 'failure': failure,
  };
}

class ChatHistory {
  ChatHistory(this.file);

  final File file;
  var _entries = <ChatEntry>[];
  DateTime? _clearedAt;
  var _clearedByPeer = <String, DateTime>{};
  Future<void> _writes = Future.value();
  bool _available = true;

  Future<void> load() async {
    try {
      final json = await readJournalFile(file, maxBytes: 2 * 1024 * 1024);
      final Object? entries;
      DateTime? clearedAt;
      var byPeer = <String, DateTime>{};
      if (json is Map<String, Object?>) {
        entries = json['entries'];
        final cleared = json['clearedAt'];
        if (cleared is String) clearedAt = DateTime.parse(cleared);
        if (json.containsKey('clearedByPeer')) {
          byPeer = jsonObject(json['clearedByPeer']).map((fingerprint, at) {
            if (!fingerprintPattern.hasMatch(fingerprint) || at is! String) {
              throw const FormatException('无效的清理记录');
            }
            return MapEntry(fingerprint, DateTime.parse(at));
          });
        }
      } else {
        entries = json;
      }
      if (entries is! List<Object?> || entries.length > _historyLimit) {
        throw const FormatException('无效的聊天记录');
      }
      _entries = entries.map(ChatEntry.fromJson).toList();
      _clearedAt = clearedAt;
      _clearedByPeer = byPeer;
      _available = true;
    } on PathNotFoundException {
      _entries = [];
      _clearedAt = null;
      _clearedByPeer = {};
      _available = true;
    } on Object {
      _available = false;
      rethrow;
    }
  }

  List<ChatEntry> forPeer(String fingerprint) =>
      _entries.where((entry) => entry.peer == fingerprint).toList();

  Map<String, ChatEntry> get latestByPeer => {
    for (final entry in _entries) entry.peer: entry,
  };

  bool showsActivity(String fingerprint, DateTime at) =>
      (_clearedAt == null || at.isAfter(_clearedAt!)) &&
      (_clearedByPeer[fingerprint] == null ||
          at.isAfter(_clearedByPeer[fingerprint]!));

  Future<void> clear({String? fingerprint}) => _queue(() async {
    if (fingerprint != null && !fingerprintPattern.hasMatch(fingerprint)) {
      throw const TransferException('请选择有效的联系人');
    }
    final now = DateTime.now().toUtc();
    final clearedAt = fingerprint == null ? now : _clearedAt;
    final byPeer = fingerprint == null
        ? <String, DateTime>{}
        : {..._clearedByPeer, fingerprint: now};
    final next = _entries
        .where((entry) => fingerprint != null && entry.peer != fingerprint)
        .toList();
    await _write(next, clearedAt, byPeer);
    _entries = next;
    _clearedAt = clearedAt;
    _clearedByPeer = byPeer;
    _available = true;
  }, allowUnreadable: fingerprint == null);

  Future<bool> save(ChatEntry entry) => _queue(() async {
    if (!showsActivity(entry.peer, entry.at)) return false;
    final next = [..._entries];
    final index = next.indexWhere((saved) => saved.key == entry.key);
    if (index >= 0) {
      if (!entry.sent) {
        if (next[index].message.text != entry.message.text) {
          throw const FormatException('聊天消息编号重复');
        }
        return false;
      }
      next[index] = entry;
    } else {
      next.add(entry);
      if (next.length > _historyLimit) next.removeAt(0);
    }
    await _write(next, _clearedAt, _clearedByPeer);
    _entries = next;
    return true;
  });

  Future<void> _write(
    List<ChatEntry> entries,
    DateTime? cleared,
    Map<String, DateTime> byPeer,
  ) => replaceJournalFile(file, {
    'entries': entries.map((row) => row.toJson()).toList(),
    if (cleared != null) 'clearedAt': cleared.toIso8601String(),
    'clearedByPeer': byPeer.map(
      (key, value) => MapEntry(key, value.toIso8601String()),
    ),
  });

  Future<T> _queue<T>(
    Future<T> Function() write, {
    bool allowUnreadable = false,
  }) {
    final result = _writes.then((_) async {
      if (!_available && !allowUnreadable) {
        throw const TransferException('无法写入本机聊天记录');
      }
      return write();
    });
    _writes = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }
}
