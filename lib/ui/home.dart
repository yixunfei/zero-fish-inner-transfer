import 'dart:io';

import 'package:flutter/material.dart';

import '../app/platform_bridge.dart';
import '../app/transfer_model.dart';
import '../core/discovery.dart';
import 'chat_page.dart';
import 'common.dart';
import 'job_cards.dart';
import 'settings_dialog.dart';

class TransferHome extends StatefulWidget {
  const TransferHome({super.key, required this.model, this.onOpenChat});

  final TransferModel model;
  final ValueChanged<String?>? onOpenChat;

  @override
  State<TransferHome> createState() => _TransferHomeState();
}

class _TransferHomeState extends State<TransferHome> {
  final _scroll = ScrollController();
  Approval? _lastApproval;
  bool _currentRoute = false;
  TransferModel get model => widget.model;

  void _openChat(String? peer) {
    if (widget.onOpenChat case final open?) {
      open(peer);
      return;
    }
    openChat(context, model, peer: peer);
  }

  @override
  void initState() {
    super.initState();
    model.addListener(_viewApproval);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _currentRoute = ModalRoute.isCurrentOf(context) == true;
    _viewApproval();
  }

  void _viewApproval() {
    final approval = model.approvals.lastOrNull;
    if (approval == null) {
      _lastApproval = null;
      return;
    }
    if (!_currentRoute || identical(approval, _lastApproval)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          ModalRoute.of(context)?.isCurrent != true ||
          !_scroll.hasClients ||
          !identical(approval, model.approvals.lastOrNull) ||
          identical(approval, _lastApproval)) {
        return;
      }
      _lastApproval = approval;
      if (_scroll.offset > 0) {
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    model.removeListener(_viewApproval);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Row(
        children: [
          Image(image: AssetImage('logo.webp'), width: 28, height: 28),
          SizedBox(width: 9),
          Flexible(
            child: Text('传输中心', maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      actions: [
        ListenableBuilder(
          listenable: model,
          builder: (context, _) => IconButton(
            onPressed: () => _openChat(null),
            icon: Badge(
              isLabelVisible: model.chat.unread.isNotEmpty,
              child: const Icon(Icons.chat_bubble_outline_rounded),
            ),
            tooltip: '聊天与群发',
          ),
        ),
        IconButton(
          onPressed: () => showSendHistory(context, model),
          icon: const Icon(Icons.history_rounded),
          tooltip: '发送历史',
        ),
        IconButton(
          onPressed: () => showSettings(context, model),
          icon: const Icon(Icons.tune_rounded),
          tooltip: '设备与接收设置',
        ),
        const SizedBox(width: 12),
      ],
    ),
    body: SafeArea(
      top: false,
      child: ListenableBuilder(
        listenable: model,
        builder: (context, _) => LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 790;
            return SingleChildScrollView(
              controller: _scroll,
              padding: EdgeInsets.fromLTRB(
                wide ? 32 : 16,
                12,
                wide ? 32 : 16,
                32,
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1070),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 16,
                    children: [
                      _DeviceHeader(model),
                      if (model.receiveDirectoryNeedsPermission)
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 8,
                            children: [
                              const Text('接收目录授权已失效，请重新选择接收目录'),
                              OutlinedButton(
                                onPressed: model.canChangeDirectory
                                    ? () => runAction(
                                        model,
                                        model.changeDirectory,
                                      )
                                    : null,
                                child: const Text('重新授权接收目录'),
                              ),
                            ],
                          ),
                        ),
                      if (model.notice case final String notice)
                        Panel(
                          child: Row(
                            children: [
                              const Icon(Icons.info_outline),
                              const SizedBox(width: 12),
                              Expanded(child: Text(notice)),
                              IconButton(
                                onPressed: model.dismissNotice,
                                icon: const Icon(Icons.close),
                                tooltip: '关闭提示',
                              ),
                            ],
                          ),
                        ),
                      for (final approval in model.approvals)
                        ApprovalCard(
                          key: ObjectKey(approval),
                          model: model,
                          approval: approval,
                        ),
                      if (model.incoming case final incoming?
                          when !incoming.ended &&
                              model.approvals
                                  .whereType<ReceiveApproval>()
                                  .isEmpty)
                        IncomingCard(model: model, job: incoming),
                      if (model.recoveredIncoming case final record?
                          when model.incoming == null)
                        RecoveredIncomingCard(
                          record: record,
                          peer: model
                              .profile
                              .paired[record.fingerprint]
                              ?.identity,
                          onViewFile: Platform.isWindows
                              ? (file) => runAction(
                                  model,
                                  () => model.platform.viewFile(file),
                                )
                              : null,
                        ),
                      if (model.outgoing.isNotEmpty &&
                          !model.outgoing.first.ended)
                        OutgoingCard(model: model, job: model.outgoing.first),
                      if (wide)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 16,
                          children: [
                            Expanded(
                              flex: 6,
                              child: _NetworkPanel(model, _openChat),
                            ),
                            Expanded(flex: 5, child: _DraftPanel(model)),
                          ],
                        )
                      else ...[
                        _NetworkPanel(model, _openChat),
                        _DraftPanel(model),
                      ],
                      if (Platform.isAndroid) _HotspotPanel(model),
                      if (model.incoming case final incoming?
                          when incoming.ended)
                        IncomingCard(
                          key: ValueKey(incoming.id),
                          model: model,
                          job: incoming,
                        ),
                      for (final job
                          in model.outgoing.where((job) => job.ended).take(5))
                        OutgoingCard(
                          key: ValueKey(job.id),
                          model: model,
                          job: job,
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
}

class _DeviceHeader extends StatelessWidget {
  const _DeviceHeader(this.model);

  final TransferModel model;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = model.profile.receiveEnabled;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                Platform.isWindows ? '本机 · Windows' : '本机 · Android',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Text(model.profile.name, style: theme.textTheme.headlineMedium),
              if (model.profile.alias.isNotEmpty &&
                  model.profile.alias != model.profile.deviceName)
                Text(model.profile.deviceName),
            ],
          ),
        ),
        const SizedBox(width: 8),
        FilterChip(
          label: Text(enabled ? '接收开启' : '接收关闭'),
          selected: enabled,
          onSelected: (value) =>
              runAction(model, () => model.setReceive(value)),
        ),
      ],
    );
  }
}

class _DraftPanel extends StatelessWidget {
  const _DraftPanel(this.model);

  final TransferModel model;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final sharedText = model.pendingSharedText;
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 14,
        children: [
          PanelTitle(
            '发送内容',
            trailing: model.hasDraft || model.importing || sharedText != null
                ? TextButton(
                    onPressed: model.clearDraft,
                    child: const Text('清空'),
                  )
                : null,
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 22),
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Column(
              spacing: 12,
              children: [
                Icon(
                  Icons.file_upload_outlined,
                  color: colors.primary,
                  size: 31,
                ),
                if (Platform.isWindows) const Text('将文件拖到窗口'),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: model.importing ? null : model.chooseFiles,
                      icon: const Icon(Icons.folder_open),
                      label: Text(model.importing ? '正在读取' : '选择文件'),
                    ),
                    OutlinedButton.icon(
                      onPressed: model.importing ? null : model.chooseFolder,
                      icon: const Icon(Icons.folder_zip_outlined),
                      label: const Text('选择文件夹'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _editText(context),
                      icon: const Icon(Icons.notes_rounded),
                      label: Text(model.draftText.isEmpty ? '添加文本' : '编辑文本'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (sharedText != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('有一份分享文本待确认'),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: () => _reviewSharedText(context, sharedText),
                      child: const Text('查看分享文本'),
                    ),
                    TextButton(
                      onPressed: () =>
                          model.resolveSharedText(sharedText, replace: false),
                      child: const Text('忽略分享'),
                    ),
                  ],
                ),
              ],
            ),
          if (model.hasDraft)
            ExpansionTile(
              key: const PageStorageKey('draft'),
              tilePadding: EdgeInsets.zero,
              initiallyExpanded: true,
              title: Text(
                '${model.draftCount} 项 · ${readableSize(model.draftSize)}',
              ),
              children: [
                for (final item in model.files)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.insert_drive_file_outlined),
                    title: Text(
                      item.offer.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(readableSize(item.offer.size)),
                    trailing: IconButton(
                      onPressed: () => model.removeFile(item),
                      tooltip: '移除 ${item.offer.name}',
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ),
                if (model.draftText.isNotEmpty)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.notes_rounded),
                    title: Text(
                      model.draftText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => _editText(context),
                    trailing: IconButton(
                      onPressed: () => model.setText(''),
                      tooltip: '移除文本',
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Future<void> _reviewSharedText(BuildContext context, String text) async {
    final replace = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('分享文本'),
        scrollable: true,
        content: SelectableText(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('替换草稿文本'),
          ),
        ],
      ),
    );
    if (replace == true && context.mounted) {
      await runAction(
        model,
        () async => model.resolveSharedText(text, replace: true),
      );
    }
  }

  Future<void> _editText(BuildContext context) async {
    final value = await editValue(
      context,
      title: '发送文本',
      initial: model.draftText,
      hint: '输入或粘贴纯文本',
      submit: '加入本批',
      multiline: true,
    );
    if (value == null) return;
    await runAction(model, () async => model.setText(value));
  }
}

class _NetworkPanel extends StatelessWidget {
  const _NetworkPanel(this.model, this.openConversation);

  final TransferModel model;
  final ValueChanged<String?> openConversation;

  @override
  Widget build(BuildContext context) {
    final draft = model.canSendDraft ? model.draftSnapshot : null;
    final addresses = model.discovery.addresses;
    final addressListReady = model.discovery.hasInterfaceSnapshot;
    final nearby = model.nearby;
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          PanelTitle(
            '附近设备',
            trailing: IconButton(
              onPressed: model.discovery.refresh,
              icon: const Icon(Icons.refresh_rounded),
              tooltip: '刷新附近设备',
            ),
          ),
          if (nearby.isEmpty && addressListReady)
            Text(
              model.discovery.multicastReady
                  ? '还没有发现设备。让对方打开应用并连接同一网络。'
                  : '当前无法自动发现。可以输入对方显示的地址。',
            ),
          for (final device in nearby) _deviceTile(context, device, draft),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                onPressed: model.pairing ? null : () => _manualPair(context),
                icon: const Icon(Icons.link_rounded),
                label: Text(model.pairing ? '正在连接' : '手动连接'),
              ),
              if (draft != null)
                TextButton.icon(
                  onPressed: () => showManualSendDialog(context, model, draft),
                  icon: const Icon(Icons.send_outlined),
                  label: const Text('按地址发送草稿'),
                ),
            ],
          ),
          const Divider(),
          Text('本机地址', style: Theme.of(context).textTheme.titleSmall),
          if (!addressListReady)
            const Text('正在更新本机地址。')
          else if (addresses.isEmpty)
            const Text('连接 Wi-Fi 或有线网络后会显示地址。'),
          for (final route in addresses.take(3))
            _copyRow(context, route.endpoint.toString()),
          if (addresses.length > 3)
            ExpansionTile(
              title: const Text('其他本机地址'),
              tilePadding: EdgeInsets.zero,
              children: [
                for (final route in addresses.skip(3))
                  _copyRow(context, route.endpoint.toString()),
              ],
            ),
        ],
      ),
    );
  }

  Future<void> _manualPair(BuildContext context) async {
    final endpoint = await askEndpoint(context, title: '手动连接设备', submit: '连接');
    if (endpoint != null && context.mounted) await model.pairAt(endpoint);
  }

  Widget _deviceTile(
    BuildContext context,
    NearbyDevice device,
    DraftSnapshot? draft,
  ) {
    final peer = model.identifiedNearby(device);
    final fingerprint = peer?.fingerprint;
    final details = peer?.device;
    final name = peer?.name ?? device.name;
    final isPaired =
        fingerprint != null && model.profile.paired.containsKey(fingerprint);
    final note = model.profile.paired[fingerprint]?.note;
    final hasNote = note != null && note.isNotEmpty;
    void send() => model.sendTo(
      device.endpoint,
      verifiedFingerprint: fingerprint,
      nearbyId: device.id,
      reviewedDraft: draft,
    );
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      leading: CircleAvatar(
        child: Icon(switch (details?.system) {
          'Windows' => Icons.computer_outlined,
          'Android' => Icons.smartphone_outlined,
          _ => Icons.devices_outlined,
        }, size: 20),
      ),
      title: Text(name),
      subtitle: Text(
        [
          [
            if (details != null && details.deviceName != name)
              details.deviceName,
            if (details?.model case final String model
                when model != name && model != details?.deviceName)
              model,
            if (details != null) details.system,
            device.endpoint.toString(),
          ].join(' · '),
          if (peer != null)
            '${isPaired ? '已配对' : '待配对'} · 指纹 ${peer.shortId}'
          else
            '等待核验',
          if (hasNote) '备注 $note',
        ].join('\n'),
      ),
      trailing: draft == null
          ? const Icon(Icons.chevron_right_rounded)
          : IconButton(
              tooltip: '发送草稿',
              icon: const Icon(Icons.send_outlined),
              onPressed: send,
            ),
      onTap: isPaired && peer!.device != null
          ? () => openConversation(fingerprint)
          : device.supportsIdentity && !model.pairing
          ? () => model.pairAt(
              device.endpoint,
              nearbyId: device.id,
              fingerprint: fingerprint,
            )
          : draft != null
          ? send
          : null,
    );
  }
}

class _HotspotPanel extends StatelessWidget {
  const _HotspotPanel(this.model);

  final TransferModel model;

  @override
  Widget build(BuildContext context) {
    final status = model.hotspot;
    final ready = status.state == 'ready';
    final queued = status.state == 'queued';
    final starting = status.state == 'starting' || queued;
    final stopping = status.state == 'stopping';
    final waitingForSystem = status.state == 'waiting_system';
    final endpoints = model.hotspotAddresses.toList();
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 9,
        children: [
          const PanelTitle('临时连接'),
          if (ready) ...[
            Text(
              model.hotspotPeer == null
                  ? '等待 Windows 通过热点连接应用'
                  : '最近连接的设备  ${model.hotspotPeer}',
            ),
            if (status.ssid case final ssid? when ssid.isNotEmpty) ...[
              const Text('在 Windows 的 Wi-Fi 设置选择下方网络。系统显示无互联网时，保持连接。'),
              Text('网络  $ssid'),
            ] else
              const Text('无法读取网络名称，请在手机的系统网络设置中查看。'),
            if (status.password case final password? when password.isNotEmpty)
              Text('密码  $password')
            else
              const Text('无法读取热点密码，请在手机的系统网络设置中查看。'),
            if (endpoints.isEmpty)
              Text(
                '加入后可在设备列表传输。手动连接时，在 Windows 运行 ipconfig 查看该 Wi-Fi 的 IPv4 默认网关，并使用端口 ${model.port}。',
              )
            else
              const Text('加入后可在设备列表传输，也可输入下方地址。'),
            for (final route in endpoints)
              _copyRow(context, route.endpoint.toString()),
          ] else if (starting) ...[
            const LinearProgressIndicator(),
            Text(queued ? '上一次请求结束后将重新创建' : '正在向系统申请临时 Wi-Fi'),
          ] else if (stopping) ...[
            const LinearProgressIndicator(),
            const Text('正在结束上一次系统请求'),
          ] else
            Text(status.message ?? '两台设备没有共同的网络时，可从这台手机创建临时 Wi-Fi。'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (ready || starting)
                OutlinedButton(
                  onPressed: () => runAction(model, model.stopHotspot),
                  child: Text(switch (status.state) {
                    'queued' => '取消重建',
                    'starting' => '取消创建',
                    _ => '关闭临时连接',
                  }),
                )
              else if (!waitingForSystem)
                FilledButton.tonalIcon(
                  onPressed: () => _create(context),
                  icon: const Icon(Icons.wifi_tethering),
                  label: Text(
                    status.state == 'error' || stopping ? '重新创建' : '创建临时连接',
                  ),
                ),
              if (status.recovery case final recovery?)
                TextButton(
                  onPressed: () => runAction(model, switch (recovery) {
                    HotspotRecovery.permissions =>
                      model.platform.openAppSettings,
                    HotspotRecovery.location =>
                      model.platform.openLocationSettings,
                    HotspotRecovery.network =>
                      model.platform.openNetworkSettings,
                  }),
                  child: Text(switch (recovery) {
                    HotspotRecovery.permissions => '应用权限设置',
                    HotspotRecovery.location => '系统定位设置',
                    HotspotRecovery.network => '系统网络设置',
                  }),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _create(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('创建临时连接'),
        content: const Text('创建热点可能切换当前 Wi-Fi。Windows 需要在系统设置中加入新网络。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (confirmed == true) await runAction(model, model.startHotspot);
  }
}

Widget _copyRow(BuildContext context, String value) => Row(
  children: [
    Expanded(child: SelectableText(value)),
    IconButton(
      onPressed: () => copyText(context, value),
      icon: const Icon(Icons.copy_outlined, size: 17),
      tooltip: '复制地址',
    ),
  ],
);
