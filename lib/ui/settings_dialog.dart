import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/transfer_model.dart';
import '../core/models.dart';
import 'appearance_dialog.dart';
import 'common.dart';
import 'contact_actions.dart';
import 'received_files_dialog.dart';

Future<void> showSettings(BuildContext context, TransferModel model) =>
    showDialog<void>(context: context, builder: (_) => _SettingsDialog(model));

class _SettingsDialog extends StatelessWidget {
  const _SettingsDialog(this.model);

  final TransferModel model;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) => AlertDialog(
      title: const Text('设备与接收设置'),
      scrollable: true,
      content: SizedBox(
        width: 475,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('应用内设备名称'),
              subtitle: Text(
                model.profile.alias.isEmpty
                    ? '使用系统设备名 ${model.profile.deviceName}'
                    : model.profile.alias,
              ),
              trailing: TextButton(
                onPressed: () => _rename(context),
                child: const Text('更改'),
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('本机身份指纹'),
              subtitle: SelectableText(model.profile.identity.key.fingerprint),
              trailing: IconButton(
                tooltip: '复制身份指纹',
                icon: const Icon(Icons.copy_rounded),
                onPressed: () =>
                    copyText(context, model.profile.identity.key.fingerprint),
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.palette_outlined),
              title: const Text('外观与聊天背景'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => showAppearance(context, model),
            ),
            if (Platform.isWindows)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('配置与传输记录目录'),
                subtitle: SelectableText(model.profile.support.path),
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('允许接收新任务'),
              value: model.profile.receiveEnabled,
              onChanged: (value) =>
                  runAction(model, () => model.setReceive(value)),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('收到请求时弹窗提醒'),
              subtitle: const Text('配对和接收申请仍可从会话或传输中心处理'),
              value: model.profile.requestPopups,
              onChanged: (value) =>
                  runAction(model, () => model.setRequestPopups(value)),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('接收位置'),
              subtitle: SelectableText(model.receiveLocation),
              trailing: TextButton(
                onPressed: model.canChangeDirectory
                    ? () => _locationAction(context, model.changeDirectory)
                    : null,
                child: const Text('更改'),
              ),
            ),
            if (model.usesCustomAndroidDirectory)
              TextButton(
                onPressed: model.canChangeDirectory
                    ? () => _locationAction(
                        context,
                        () => model.changeDirectory(useDefault: true),
                      )
                    : null,
                child: const Text('恢复应用接收目录'),
              ),
            if (Platform.isWindows || Platform.isAndroid)
              OutlinedButton.icon(
                onPressed: Platform.isWindows
                    ? () => _locationAction(
                        context,
                        () => model.platform.openDesktopDirectory(
                          model.profile.destination,
                        ),
                      )
                    : () => showDialog<void>(
                        context: context,
                        builder: (_) => ReceivedFilesDialog(model: model),
                      ),
                icon: const Icon(Icons.folder_open),
                label: Text(
                  Platform.isWindows || model.usesCustomAndroidDirectory
                      ? '查看接收目录'
                      : '查看已接收文件',
                ),
              ),
            const Divider(),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.delete_sweep_outlined),
              title: const Text('清空所有会话'),
              onTap: () => clearConversation(context, model),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.link_off_rounded),
              title: const Text('解除所有配对'),
              onTap: model.profile.paired.isEmpty
                  ? null
                  : () => removeContact(context, model, null),
            ),
            const Divider(),
            Text('已配对设备', style: Theme.of(context).textTheme.titleMedium),
            if (model.profile.paired.isEmpty) const Text('还没有配对设备。'),
            for (final device in model.profile.paired.values)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(model.peerName(device.identity.fingerprint)),
                    subtitle: Text(
                      '${device.identity.name} · 指纹 ${device.identity.shortId}',
                    ),
                    trailing: PopupMenuButton<String>(
                      tooltip: '设备操作',
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'note', child: Text('编辑本机备注')),
                        PopupMenuItem(
                          value: 'fingerprint',
                          child: Text('复制完整指纹'),
                        ),
                        PopupMenuItem(value: 'forget', child: Text('解除配对')),
                      ],
                      onSelected: (action) async {
                        final fingerprint = device.identity.fingerprint;
                        switch (action) {
                          case 'note':
                            final note = await editValue(
                              context,
                              title: '编辑本机备注',
                              initial: device.note,
                              submit: '保存',
                              hint: '留空可清除备注',
                              validate: _optionalNameError,
                            );
                            if (note != null) {
                              await runAction(
                                model,
                                () => model.setDeviceNote(fingerprint, note),
                              );
                            }
                          case 'fingerprint':
                            await copyText(context, fingerprint);
                          case 'forget':
                            await removeContact(context, model, fingerprint);
                        }
                      },
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('自动接收'),
                    value: device.autoAccept,
                    onChanged: (value) => runAction(
                      model,
                      () => model.setAutoReceive(
                        device.identity.fingerprint,
                        value,
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
      actions: [
        if (Platform.isWindows)
          TextButton(
            onPressed: () => runAction(model, model.platform.exitApplication),
            child: const Text('退出程序'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('完成'),
        ),
      ],
    ),
  );

  Future<void> _locationAction(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } on Exception catch (error) {
      if (!context.mounted) return;
      final message = switch (error) {
        PlatformException(:final message?) => message,
        TransferException(:final message) => message,
        _ => '无法访问所选目录，请检查存储和访问权限',
      };
      await showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('接收位置'),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _rename(BuildContext context) async {
    final name = await editValue(
      context,
      title: '更改应用内设备名称',
      initial: model.profile.alias,
      submit: '保存',
      hint: '留空则使用系统设备名',
      validate: _optionalNameError,
    );
    if (name != null) await runAction(model, () => model.setDeviceName(name));
  }
}

String? _optionalNameError(String? value) {
  final name = (value ?? '').trim();
  return name.isEmpty || validAlias(name) ? null : '最多 48 个字符，且不能包含控制字符';
}
