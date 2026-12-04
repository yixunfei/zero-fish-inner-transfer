import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/transfer_model.dart';
import '../core/models.dart';

class Panel extends StatelessWidget {
  const Panel({super.key, required this.child, this.emphasis = false});

  final Widget child;
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        border: Border.all(
          color: emphasis ? colors.primary : colors.outlineVariant,
        ),
        borderRadius: BorderRadius.circular(18),
      ),
      child: child,
    );
  }
}

class PanelTitle extends StatelessWidget {
  const PanelTitle(this.title, {super.key, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Text(title, style: Theme.of(context).textTheme.titleLarge),
      ),
      ?trailing,
    ],
  );
}

String readableSize(num bytes) {
  if (bytes < 1024) return '${bytes.round()} B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB';
}

Future<void> runAction(
  TransferModel model,
  Future<void> Function() action,
) async {
  try {
    await action();
  } on TransferException catch (error) {
    model.showNotice(error.message);
  } on PlatformException catch (error) {
    model.showNotice(error.message ?? '系统操作失败，请重试');
  } on Exception {
    model.showNotice('操作失败，请检查本机访问权限后重试');
  }
}

Future<void> copyText(BuildContext context, String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
    );
  }
}

Future<String?> editValue(
  BuildContext context, {
  required String title,
  required String initial,
  required String submit,
  String? hint,
  String? Function(String?)? validate,
  bool multiline = false,
}) async {
  var value = initial;
  final form = GlobalKey<FormState>();
  return showDialog<String>(
    context: context,
    builder: (dialog) {
      void confirm() {
        if (form.currentState!.validate()) Navigator.pop(dialog, value);
      }

      return AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 440,
          child: Form(
            key: form,
            child: TextFormField(
              initialValue: initial,
              onChanged: (text) => value = text,
              autofocus: true,
              keyboardType: multiline
                  ? TextInputType.multiline
                  : TextInputType.text,
              minLines: multiline ? 4 : 1,
              maxLines: multiline ? 8 : 1,
              decoration: InputDecoration(hintText: hint, errorMaxLines: 2),
              validator: validate,
              onFieldSubmitted: multiline ? null : (_) => confirm(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(onPressed: confirm, child: Text(submit)),
        ],
      );
    },
  );
}

Future<Endpoint?> askEndpoint(
  BuildContext context, {
  required String title,
  required String submit,
  Endpoint? initial,
  String? Function()? checkBeforeSubmit,
}) async {
  final value = await editValue(
    context,
    title: title,
    initial: initial?.toString() ?? '',
    hint: '192.168.1.24:47591',
    submit: submit,
    validate: (value) {
      if (Endpoint.parse(value ?? '') == null) return '请输入对方显示的 IPv4 地址和端口';
      return checkBeforeSubmit?.call();
    },
  );
  return value == null ? null : Endpoint.parse(value);
}

Future<void> showManualSendDialog(
  BuildContext context,
  TransferModel model,
  DraftSnapshot draft,
) async {
  var reviewed = draft;
  final endpoint = await askEndpoint(
    context,
    title: '输入对方地址',
    submit: '连接并发送',
    checkBeforeSubmit: () {
      final generation = model.draftSnapshot.networkGeneration;
      if (generation == reviewed.networkGeneration) return null;
      reviewed = (items: draft.items, networkGeneration: generation);
      return '网络已更新，请核对地址后再次确认';
    },
  );
  if (endpoint != null && context.mounted) {
    await model.sendTo(endpoint, reviewedDraft: reviewed);
  }
}
