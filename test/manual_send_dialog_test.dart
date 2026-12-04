import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zero_fish_inner_transfer/app/transfer_model.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/ui/common.dart';

void main() {
  testWidgets('手动地址确认遇到切网时保留输入并等待再次核对', (tester) async {
    final original = [SendItem.text('打开确认框时核对的草稿')];
    final draft = (items: original, networkGeneration: 1);
    final model = _ManualSendModel(draft);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showManualSendDialog(context, model, draft),
              child: const Text('手动输入地址'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('手动输入地址'));
    await tester.pumpAndSettle();
    const address = '192.168.1.24:47591';
    await tester.enterText(find.byType(TextFormField), address);

    final confirm = find.text('连接并发送');
    final input = find.byType(EditableText);
    for (final generation in [2, 3]) {
      model.current = (
        items: [SendItem.text('另一份草稿')],
        networkGeneration: generation,
      );
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.text('网络已更新，请核对地址后再次确认'), findsOneWidget);
      expect(tester.widget<EditableText>(input).controller.text, address);
      expect(model.requests, isEmpty);
    }

    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsNothing);
    expect(
      model.requests.single.$1,
      Endpoint(InternetAddress('192.168.1.24'), 47591),
    );
    expect(model.requests.single.$2, (items: original, networkGeneration: 3));
  });
}

class _ManualSendModel implements TransferModel {
  _ManualSendModel(this.current);

  DraftSnapshot current;
  final requests = <(Endpoint, DraftSnapshot?)>[];

  @override
  DraftSnapshot get draftSnapshot => current;

  @override
  Future<void> sendTo(
    Endpoint endpoint, {
    String? verifiedFingerprint,
    String? nearbyId,
    DraftSnapshot? reviewedDraft,
  }) async => requests.add((endpoint, reviewedDraft));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
