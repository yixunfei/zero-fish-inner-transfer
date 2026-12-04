import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/contact_email.dart';
import '../app/transfer_model.dart';
import '../core/discovery.dart';
import '../core/models.dart';
import '../core/transfer_service.dart' show transferError;
import 'common.dart';

class ContactAvatar extends StatelessWidget {
  const ContactAvatar(this.name, {super.key, this.radius = 22});

  final String name;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return CircleAvatar(
      radius: radius,
      backgroundColor: colors.primaryContainer,
      foregroundColor: colors.onPrimaryContainer,
      child: Text(
        name.characters.firstOrNull?.toUpperCase() ?? '？',
        style: TextStyle(fontWeight: FontWeight.w700, fontSize: radius * .75),
      ),
    );
  }
}

Future<void> editContact(
  BuildContext context,
  TransferModel model,
  String id,
) async {
  final device = model.profile.paired[id];
  if (device == null) return;
  var note = device.note;
  var email = device.email;
  final form = GlobalKey<FormState>();
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('编辑联系人'),
      scrollable: true,
      content: SizedBox(
        width: 390,
        child: Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 14,
            children: [
              Text('${device.identity.name} · ${device.identity.shortId}'),
              TextFormField(
                initialValue: note,
                decoration: const InputDecoration(labelText: '本机备注名'),
                onChanged: (value) => note = value,
                validator: (value) {
                  final label = value?.trim() ?? '';
                  return label.isEmpty || validAlias(label)
                      ? null
                      : '备注最多 48 个字符，且不能包含控制字符';
                },
              ),
              TextFormField(
                initialValue: email,
                decoration: const InputDecoration(labelText: '邮箱'),
                keyboardType: TextInputType.emailAddress,
                onChanged: (value) => email = value,
                validator: (value) => _emailError(value, required: false),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (form.currentState!.validate()) Navigator.pop(dialog, true);
          },
          child: const Text('保存'),
        ),
      ],
    ),
  );
  if (saved == true && context.mounted) {
    await runAction(model, () => model.setContact(id, note, email));
  }
}

Future<void> writeEmail(
  BuildContext context,
  TransferModel model,
  String? peer, {
  String initialBody = '',
}) => showDialog<void>(
  context: context,
  builder: (_) => _EmailDialog(
    model: model,
    address: model.profile.paired[peer]?.email ?? '',
    initialBody: initialBody,
  ),
);

class _EmailDialog extends StatefulWidget {
  const _EmailDialog({
    required this.model,
    required this.address,
    required this.initialBody,
  });

  final TransferModel model;
  final String address;
  final String initialBody;

  @override
  State<_EmailDialog> createState() => _EmailDialogState();
}

class _EmailDialogState extends State<_EmailDialog> {
  final _form = GlobalKey<FormState>();
  late String _address = widget.address;
  late String _body = widget.initialBody;
  String _subject = '';
  String? _error;
  var _opening = false;

  Future<void> _open() async {
    if (_opening || !_form.currentState!.validate()) return;
    setState(() {
      _opening = true;
      _error = null;
    });
    try {
      final uri = composeEmailUri(_address.trim(), _subject.trim(), _body);
      await widget.model.platform.openEmail(uri);
      if (mounted) Navigator.pop(context);
    } on Exception catch (error) {
      if (mounted) {
        setState(() {
          _opening = false;
          _error = error is PlatformException
              ? error.message ?? '无法打开默认邮件应用'
              : transferError(error);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('写邮件'),
    scrollable: true,
    content: SizedBox(
      width: 480,
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            TextFormField(
              initialValue: _address,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: '收件人'),
              onChanged: (value) => _address = value,
              validator: (value) => _emailError(value, required: true),
            ),
            TextFormField(
              maxLength: 160,
              decoration: const InputDecoration(
                labelText: '主题',
                counterText: '',
              ),
              onChanged: (value) => _subject = value,
            ),
            TextFormField(
              initialValue: _body,
              minLines: 4,
              maxLines: 7,
              decoration: const InputDecoration(labelText: '正文'),
              onChanged: (value) => _body = value,
            ),
            if (_error case final error?) Text(error),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _opening ? null : _open,
        child: const Text('在邮件应用中打开'),
      ),
    ],
  );
}

String? _emailError(String? value, {required bool required}) {
  final email = (value ?? '').trim();
  return (!required && email.isEmpty) || validContactEmail(email)
      ? null
      : '请输入有效的邮箱地址';
}

Future<void> addContact(
  BuildContext context,
  TransferModel model, {
  ValueChanged<String>? onConnected,
}) async {
  final selection = await showDialog<({NearbyDevice? device, String? id})>(
    context: context,
    builder: (dialog) => ListenableBuilder(
      listenable: model,
      builder: (context, _) => AlertDialog(
        title: const Text('添加联系人'),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (model.nearby.isEmpty) const Text('附近暂无设备。请让对方在同一网络中打开应用。'),
              for (final device in model.nearby)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: ContactAvatar(
                    model.identifiedNearby(device)?.name ?? device.name,
                  ),
                  title: Text(
                    model.identifiedNearby(device)?.name ?? device.name,
                  ),
                  subtitle: Text(
                    [
                      ?model.identifiedNearby(device)?.device?.system,
                      '${device.endpoint}',
                      ?model.identifiedNearby(device)?.shortId,
                      if (model.verifiedNearby(device) != null) '已在联系人中',
                    ].join(' · '),
                  ),
                  onTap: model.pairing
                      ? null
                      : () => Navigator.pop(dialog, (
                          device: device,
                          id: model.identifiedNearby(device)?.fingerprint,
                        )),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: model.discovery.refresh,
            child: const Text('刷新'),
          ),
          FilledButton.tonal(
            onPressed: model.pairing
                ? null
                : () => Navigator.pop(dialog, (device: null, id: null)),
            child: const Text('输入地址'),
          ),
        ],
      ),
    ),
  );
  if (selection == null || !context.mounted) return;
  if (selection.device case final device?) {
    if (selection.id case final id? when model.profile.paired.containsKey(id)) {
      onConnected?.call(id);
      return;
    }
    final peer = await model.pairAt(
      device.endpoint,
      nearbyId: device.id,
      fingerprint: selection.id,
    );
    if (peer != null && context.mounted) onConnected?.call(peer.fingerprint);
    return;
  }
  final endpoint = await askEndpoint(context, title: '添加联系人', submit: '连接');
  if (endpoint != null && context.mounted) {
    final peer = await model.pairAt(endpoint);
    if (peer != null && context.mounted) onConnected?.call(peer.fingerprint);
  }
}

Future<void> clearConversation(
  BuildContext context,
  TransferModel model, {
  String? id,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(id == null ? '清空所有会话' : '清空此会话'),
      content: const Text('本机的文字和附件消息将从会话中清除。已保存的文件和传输回执会保留。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: const Text('取消'),
        ),
        FilledButton.tonal(
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('清空会话'),
        ),
      ],
    ),
  );
  if (confirmed == true && context.mounted) {
    await runAction(model, () => model.clearConversation(fingerprint: id));
  }
}

Future<void> removeContact(
  BuildContext context,
  TransferModel model,
  String? id,
) async {
  var clear = false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, refresh) => AlertDialog(
        scrollable: true,
        title: Text(id == null ? '解除所有配对' : '解除配对'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              id == null
                  ? '本机的所有联系人、备注和设备授权将被清除。再次连接时需要核对配对码。'
                  : '与 ${model.peerName(id)} 再次收发时，需要重新核对配对码。',
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(id == null ? '同时清空所有会话' : '同时清空此会话'),
              subtitle: const Text('已保存的文件会保留'),
              value: clear,
              onChanged: (value) => refresh(() => clear = value == true),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('解除配对'),
          ),
        ],
      ),
    ),
  );
  if (confirmed == true && context.mounted) {
    await runAction(model, () async {
      if (id == null) {
        await model.forgetAllContacts();
      } else {
        await model.forget(id);
      }
      if (clear) await model.clearConversation(fingerprint: id);
    });
  }
}

Future<void> reconnectContact(
  BuildContext context,
  TransferModel model,
  String id,
) async {
  final endpoint = await askEndpoint(
    context,
    title: '重新连接 ${model.peerName(id)}',
    submit: '连接',
    initial: model.chatEndpoint(id) ?? model.profile.paired[id]?.lastEndpoint,
  );
  if (endpoint != null && context.mounted) {
    await model.pairAt(endpoint, fingerprint: id);
  }
}
