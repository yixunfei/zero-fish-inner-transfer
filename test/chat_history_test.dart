import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zero_fish_inner_transfer/app/chat_history.dart';
import 'package:zero_fish_inner_transfer/core/chat_message.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';

void main() {
  test('缺少联系人清理字段可以继续写入，损坏字段不会被覆盖', () async {
    final directory = await Directory.systemTemp.createTemp('chat-history-');
    addTearDown(() => directory.delete(recursive: true));
    final history = ChatHistory(File('${directory.path}/chat.json'));
    final peer = 'a' * 64;
    ChatEntry message(int day) => ChatEntry(
      peer: peer,
      message: ChatMessage(newJobId(), '消息 $day'),
      sent: false,
      at: DateTime.utc(2026, 12, day),
      delivered: true,
    );
    final original = message(2);
    final fields = {
      'entries': [original.toJson()],
      'clearedAt': DateTime.utc(2026, 12).toIso8601String(),
    };
    final broken = jsonEncode({...fields, 'clearedByPeer': []});
    await history.file.writeAsString(broken);
    await expectLater(history.load(), throwsFormatException);
    await expectLater(
      history.save(message(3)),
      throwsA(isA<TransferException>()),
    );
    expect(await history.file.readAsString(), broken);
    await history.file.writeAsString(jsonEncode(fields));
    await history.load();
    expect(history.showsActivity(peer, DateTime.utc(2026, 11)), isFalse);
    expect(await history.save(message(3)), isTrue);
    final restored = ChatHistory(history.file);
    await restored.load();
    expect(restored.forPeer(peer).map((row) => row.message.text), [
      '消息 2',
      '消息 3',
    ]);
  });
}
