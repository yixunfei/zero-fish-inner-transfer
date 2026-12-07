import '../core/chat_message.dart';
import '../core/models.dart';
import '../core/transfer_service.dart';
import 'chat_history.dart';

class ChatController {
  ChatController({
    required this.history,
    required this.service,
    required this.endpointFor,
    required this.update,
  });

  final ChatHistory history;
  final TransferService service;
  final Endpoint? Function(String) endpointFor;
  final void Function() update;
  final unread = <String, int>{};
  String? _openPeer;
  TransferCancellation? _sending;
  bool get sending => _sending != null;
  bool get _canStart => !sending;
  Future<void>? pending;

  void markOpen(String? peer) {
    _openPeer = peer;
    if (unread.remove(peer) != null) update();
  }

  void resetNetwork() => _sending?.cancel(reason: '网络已更新，请重新连接设备');

  Future<void> receive(PeerIdentity peer, ChatMessage message) async {
    final saved = await history.save(
      ChatEntry(
        peer: peer.fingerprint,
        message: message,
        sent: false,
        at: DateTime.now().toUtc(),
        delivered: true,
      ),
    );
    if (!saved) return;
    markIncoming(peer.fingerprint);
    update();
  }

  void markIncoming(String fingerprint) {
    if (fingerprint != _openPeer) {
      unread.update(fingerprint, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  Future<List<ChatEntry>> send(Set<String> recipients, String text) async {
    if (recipients.isEmpty || recipients.length > maxChatRecipients) {
      throw TransferException('请选择 1 到 $maxChatRecipients 台设备');
    }
    final message = ChatMessage(newJobId(), text);
    final at = DateTime.now().toUtc();
    return _dispatch([
      for (final peer in recipients)
        ChatEntry(
          peer: peer,
          message: message,
          sent: true,
          at: at,
          delivered: false,
        ),
    ]);
  }

  Future<List<ChatEntry>> retry(ChatEntry entry) {
    if (!entry.sent || entry.delivered) return Future.value([]);
    return _dispatch([entry]);
  }

  Future<List<ChatEntry>> _dispatch(List<ChatEntry> entries) async {
    if (!_canStart) throw const TransferException('正在发送消息，请稍候');
    final cancellation = _sending = TransferCancellation();
    final operation = _deliver(entries, cancellation);
    pending = operation.then<void>((_) {}, onError: (_, _) {});
    update();
    try {
      return await operation;
    } finally {
      _sending = null;
      pending = null;
      update();
    }
  }

  Future<List<ChatEntry>> _deliver(
    List<ChatEntry> entries,
    TransferCancellation cancellation,
  ) async {
    final results = <ChatEntry>[];
    var recordedAny = false;
    for (final entry in entries) {
      try {
        await history.save(entry);
        recordedAny = true;
      } on Exception {
        results.add(entry.withResult('未发送，无法写入本机聊天记录'));
        continue;
      }
      update();
      String? failure;
      try {
        cancellation.check();
        final endpoint = endpointFor(entry.peer);
        if (endpoint == null) {
          throw const TransferException('设备离线或需要重新连接');
        }
        await service.sendChat(
          endpoint,
          entry.peer,
          entry.message,
          cancellation,
        );
      } on Exception catch (error) {
        failure = cancellation.reason ?? transferError(error);
      }
      var result = entry.withResult(failure);
      try {
        await history.save(result);
      } on Exception {
        result = ChatEntry(
          peer: result.peer,
          message: result.message,
          sent: result.sent,
          at: result.at,
          delivered: result.delivered,
          failure: '${failure ?? '已送达'}，但无法更新本机聊天记录',
        );
      }
      results.add(result);
      update();
    }
    if (!recordedAny) throw const TransferException('未发送，无法写入本机聊天记录');
    return results;
  }
}
