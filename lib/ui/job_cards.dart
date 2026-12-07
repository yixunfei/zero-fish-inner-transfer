import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../app/transfer_model.dart';
import '../core/models.dart';
import '../core/receipt_journal.dart';
import '../core/received_files.dart';
import '../core/transfer_service.dart';
import 'common.dart';
import 'received_files_dialog.dart';

class ApprovalCard extends StatelessWidget {
  const ApprovalCard({
    super.key,
    required this.model,
    required this.approval,
    this.onRespond,
  });

  final TransferModel model;
  final Approval approval;
  final ValueChanged<bool>? onRespond;

  @override
  Widget build(BuildContext context) => Panel(
    emphasis: true,
    child: switch (approval) {
      final PairApproval pair => _pair(context, pair),
      final ReceiveApproval request => _receive(context, request),
    },
  );

  Widget _pair(BuildContext context, PairApproval request) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        const PanelTitle('核对设备身份'),
        Text('${request.peer.name} · ${request.peer.shortId}'),
        const Text('请在两台设备上核对整组代码。代码一致时，两端都要确认。'),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: SelectableText(
            request.code,
            style: theme.textTheme.headlineSmall?.copyWith(
              color: theme.colorScheme.primary,
              fontFamily: Platform.isWindows ? 'Consolas' : 'monospace',
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        _buttons('不匹配', '代码一致'),
      ],
    );
  }

  Widget _receive(BuildContext context, ReceiveApproval request) {
    final job = request.job;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        const PanelTitle('接收申请'),
        Text('${job.peer.name} · ${job.peer.shortId}'),
        Text('${job.items.length} 项 · ${readableSize(batchSize(job.items))}'),
        if (job.items.any((item) => item.kind == ItemKind.file))
          Text('保存到  ${job.destination.label}'),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 146),
          child: ListView(
            primary: false,
            padding: EdgeInsets.zero,
            shrinkWrap: true,
            children: [
              for (final item in job.items)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    item.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Text(readableSize(item.size)),
                ),
            ],
          ),
        ),
        _buttons('拒绝', '接收'),
      ],
    );
  }

  Widget _buttons(String deny, String accept) => Wrap(
    spacing: 10,
    runSpacing: 8,
    children: [
      FilledButton(
        onPressed: () => onRespond == null
            ? model.respond(approval, true)
            : onRespond!(true),
        child: Text(accept),
      ),
      OutlinedButton(
        onPressed: () => onRespond == null
            ? model.respond(approval, false)
            : onRespond!(false),
        child: Text(deny),
      ),
    ],
  );
}

Future<void> showSendHistory(BuildContext context, TransferModel model) =>
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('发送历史'),
        content: SizedBox(
          width: 560,
          height: 480,
          child: ListenableBuilder(
            listenable: model,
            builder: (context, _) {
              final jobs = model.outgoing.where((job) => job.ended).toList();
              if (jobs.isEmpty) return const Center(child: Text('暂无发送记录'));
              return ListView.separated(
                itemCount: jobs.length,
                separatorBuilder: (_, _) => const SizedBox(height: 12),
                itemBuilder: (context, index) => OutgoingCard(
                  key: ValueKey(jobs[index].id),
                  model: model,
                  job: jobs[index],
                  closeHistory: () => Navigator.pop(context),
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );

class OutgoingCard extends StatelessWidget {
  const OutgoingCard({
    super.key,
    required this.model,
    required this.job,
    this.closeHistory,
  });

  final TransferModel model;
  final OutgoingTransfer job;
  final VoidCallback? closeHistory;

  @override
  Widget build(BuildContext context) {
    final available = !model.querying && !model.sending;
    final hasUnsent = job.retryableItems.isNotEmpty;
    final canRetry = hasUnsent && !job.nearbySelectionChanged;
    final canRestoreDraft = hasUnsent && job.canReselectDestination;
    final date = job.createdAt.toLocal();
    final labels = MaterialLocalizations.of(context);
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          PanelTitle(
            '发送至 ${job.peer?.name ?? job.endpoint}',
            trailing: !job.ended
                ? TextButton(
                    onPressed: job.cancellation.cancel,
                    child: const Text('取消'),
                  )
                : null,
          ),
          if (!job.ended) ...[
            Text(job.phase),
            _Progress(job.progress),
          ] else ...[
            Text(
              '${labels.formatShortDate(date)} '
              '${labels.formatTimeOfDay(TimeOfDay.fromDateTime(date))}'
              ' · ${job.offers.length} 项',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            Text(
              job.needsReceipt
                  ? '结果待确认'
                  : job.failure ?? _completed(job.results, receiving: false),
            ),
            if (job.needsReceipt) ...[
              if (job.failure case final String failure) Text(failure),
              if (job.onlyNextUnconfirmed)
                Text(switch (job.offers.elementAtOrNull(job.results.length)) {
                  final offer? => '待确认 · ${offer.name}',
                  null => '条目待核对',
                }),
              SelectableText('任务 ${job.id}'),
            ],
            if (job.retriedCount > 0) Text('${job.retriedCount} 项已转入重试任务'),
            if (job.resumedBytes > 0)
              Text('已复用接收端暂存的 ${readableSize(job.resumedBytes)}'),
            if (job.offers.isNotEmpty)
              Material(
                type: MaterialType.transparency,
                child: ExpansionTile(
                  key: PageStorageKey(job.id),
                  title: const Text('逐项结果'),
                  tilePadding: EdgeInsets.zero,
                  children: [
                    for (var index = 0; index < job.offers.length; index++)
                      _Result.outgoing(
                        job.offers[index],
                        index < job.results.length ? job.results[index] : null,
                        pending: job.isReceiptPending(index),
                        retried: job.wasRetried(index),
                      ),
                  ],
                ),
              ),
            if (canRetry ||
                canRestoreDraft ||
                job.needsReceipt ||
                job.canContinue)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (job.needsReceipt)
                    OutlinedButton(
                      onPressed: available
                          ? () => _followUp(context, query: true)
                          : null,
                      child: Text(model.querying ? '正在查询' : '查询回执'),
                    ),
                  if (job.canContinue)
                    FilledButton.tonal(
                      onPressed: available ? () => _continue(context) : null,
                      child: const Text('继续传输'),
                    )
                  else if (canRetry)
                    OutlinedButton(
                      onPressed: available
                          ? () => _followUp(context, query: false)
                          : null,
                      child: const Text('重试未送达项'),
                    ),
                  if (canRestoreDraft)
                    OutlinedButton(
                      onPressed: available
                          ? () async {
                              closeHistory?.call();
                              await runAction(
                                model,
                                () async => model.addToDraft(job),
                              );
                            }
                          : null,
                      child: const Text('加入草稿'),
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }

  Future<void> _continue(BuildContext context) async {
    final endpoint = await askEndpoint(
      context,
      title: '继续向原设备传输',
      submit: '继续传输',
      initial: job.peer == null
          ? job.endpoint
          : model.chatEndpoint(job.peer!.fingerprint) ?? job.endpoint,
    );
    if (endpoint == null || !context.mounted) return;
    closeHistory?.call();
    await runAction(model, () => model.continueTransfer(job, endpoint));
  }

  Future<void> _followUp(BuildContext context, {required bool query}) async {
    final endpoint = await askEndpoint(
      context,
      title: query ? '查询接收回执' : '重试到同一设备',
      submit: query ? '查询' : '重试',
      initial: job.endpoint,
    );
    if (endpoint == null || !context.mounted) return;
    if (query) {
      try {
        await model.query(job, endpoint);
      } on Exception catch (error) {
        if (!context.mounted) return;
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('回执查询'),
            content: Text(transferError(error)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      }
    } else {
      closeHistory?.call();
      await model.retry(job, endpoint);
    }
  }
}

class RecoveredIncomingCard extends StatelessWidget {
  const RecoveredIncomingCard({
    super.key,
    required this.record,
    this.peer,
    this.onViewFile,
    this.onAndroidLocation,
  });

  final RecordedIncoming record;
  final PeerIdentity? peer;
  final ValueChanged<ReceivedFile>? onViewFile;
  final void Function(String name, String location)? onAndroidLocation;

  @override
  Widget build(BuildContext context) {
    final sender = peer ?? PeerIdentity('发送设备', record.fingerprint);
    final receipt = record.receipt;
    final unresolved = receipt.itemCount - receipt.items.length;
    final locations = record.savedLocations.values.toSet();
    final labels = MaterialLocalizations.of(context);
    final date = record.updatedAt.toLocal();
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          const PanelTitle('上次接收'),
          Text(
            '${sender.name} · ${sender.shortId} · '
            '${labels.formatShortDate(date)} '
            '${labels.formatTimeOfDay(TimeOfDay.fromDateTime(date))}',
          ),
          if (!receipt.complete)
            Text(
              receipt.items.isEmpty && receipt.publishing == false
                  ? '接收未完成'
                  : '接收已中断',
            ),
          Text(_completed(receipt.items, receiving: true)),
          if (locations.length == 1) Text('保存位置  ${locations.single}'),
          if (unresolved > 0)
            Text(switch (receipt.publishing) {
              false => '其余 $unresolved 项未保存',
              true when unresolved > 1 =>
                '第 ${receipt.items.length + 1} 项需核对，'
                    '其余 ${unresolved - 1} 项未保存',
              true => '第 ${receipt.items.length + 1} 项需核对',
              null => '其余 $unresolved 项需核对',
            }),
          if (!receipt.complete) SelectableText('任务 ${receipt.id}'),
          if (record.offers.isNotEmpty || receipt.items.isNotEmpty)
            Material(
              type: MaterialType.transparency,
              child: ExpansionTile(
                key: PageStorageKey(receipt.id),
                title: const Text('逐项结果'),
                tilePadding: EdgeInsets.zero,
                children: [
                  for (var index = 0; index < receipt.itemCount; index++)
                    _entry(index, showLocation: locations.length > 1),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _entry(int index, {required bool showLocation}) {
    final receipt = record.receipt;
    final offer = record.offers.elementAtOrNull(index);
    final item = receipt.items.elementAtOrNull(index);
    final savedName = item?.savedName;
    final directory = record.savedLocations[index];
    final renamed =
        offer != null && savedName != null && savedName != offer.name;
    final pending =
        item == null &&
        (receipt.publishing == null ||
            (receipt.publishing == true && index == receipt.items.length));
    final (icon, status) = switch (item) {
      ItemReceipt(saved: true) when renamed => (
        Icons.check_circle_outline,
        '已保存 · 保存为 $savedName',
      ),
      ItemReceipt(saved: true) => (
        Icons.check_circle_outline,
        switch (offer) {
          ItemOffer(kind: ItemKind.text) => '已接收文本',
          ItemOffer(:final size) => '已保存 · ${readableSize(size)}',
          null => '已接收',
        },
      ),
      ItemReceipt(:final outcome) => (Icons.error_outline, outcome.label),
      null when pending => (Icons.help_outline, '保存结果待核对'),
      null => (Icons.remove_circle_outline, '未保存'),
    };
    Widget? trailing;
    final viewFile = onViewFile;
    if (viewFile != null &&
        item?.saved == true &&
        offer?.kind == ItemKind.file &&
        savedName != null &&
        validFilename(savedName) &&
        directory != null &&
        !directory.contains('\u0000') &&
        p.windows.isAbsolute(directory) &&
        !p.windows.isRootRelative(directory)) {
      final file = ReceivedFile(
        savedName,
        p.windows.join(directory, savedName),
      );
      trailing = TextButton(
        onPressed: () => viewFile(file),
        child: const Text('打开位置'),
      );
    } else if (onAndroidLocation case final open?
        when savedName != null &&
            item?.saved == true &&
            directory != null &&
            offer?.kind == ItemKind.file) {
      trailing = TextButton(
        onPressed: () => open(savedName, directory),
        child: const Text('打开位置'),
      );
    }
    return _resultTile(
      offer?.name ?? savedName ?? '第 ${index + 1} 项',
      icon,
      status,
      renamed: renamed,
      location: pending
          ? record.publishingLocation
          : (showLocation ? directory : null),
      checking: pending,
      trailing: trailing,
    );
  }
}

class IncomingCard extends StatelessWidget {
  const IncomingCard({super.key, required this.model, required this.job});

  final TransferModel model;
  final IncomingTransfer job;

  @override
  Widget build(BuildContext context) => Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        PanelTitle(
          '来自 ${job.peer.name}',
          trailing: !job.ended
              ? TextButton(
                  onPressed: job.cancellation.cancel,
                  child: const Text('取消'),
                )
              : null,
        ),
        if (!job.ended) ...[
          Text(job.phase),
          _Progress(job.progress),
        ] else
          Text(
            job.failure ??
                _completed(
                  job.received.map((item) => item.receipt),
                  receiving: true,
                ),
          ),
        for (final location in job.savedLocations.values.toSet())
          Text('保存位置  $location'),
        for (final item in job.received) ...[
          _Result(
            job.items[item.receipt.index],
            item.receipt,
            trailing: switch ((item.file, item.text)) {
              (final ReceivedFile file, _) => _receivedActions(
                context,
                model,
                job,
                file,
              ),
              (_, final String text) => TextButton(
                onPressed: () => copyText(context, text),
                child: const Text('复制文本'),
              ),
              _ => null,
            },
          ),
          if (item.text case final String text)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(10),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 170),
                child: SingleChildScrollView(
                  primary: false,
                  child: SelectableText(text),
                ),
              ),
            ),
        ],
        if (job.publishingLocation case final location? when job.ended)
          _resultTile(
            job.items.elementAtOrNull(job.received.length)?.name ?? '接收文件',
            Icons.help_outline,
            '保存结果待核对',
            renamed: false,
            location: location,
            checking: true,
          ),
      ],
    ),
  );
}

class _Progress extends StatelessWidget {
  const _Progress(this.progress);

  final TransferProgress? progress;

  @override
  Widget build(BuildContext context) {
    final item = progress;
    if (item == null) return const LinearProgressIndicator();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text('${item.itemName} · ${item.itemNumber}/${item.itemCount}'),
        LinearProgressIndicator(
          value: item.totalBytes == 0
              ? (item.itemNumber - 1) / item.itemCount
              : (item.bytes / item.totalBytes).clamp(0, 1),
        ),
        Text(
          '${readableSize(item.bytes)} / ${readableSize(item.totalBytes)}'
          ' · ${readableSize(item.bytesPerSecond)}/s',
        ),
      ],
    );
  }
}

Widget _receivedActions(
  BuildContext context,
  TransferModel model,
  IncomingTransfer job,
  ReceivedFile file,
) {
  void view() => runAction(model, () => model.platform.viewFile(file));
  if (Platform.isWindows) {
    return TextButton(onPressed: view, child: const Text('打开位置'));
  }
  return PopupMenuButton<String>(
    tooltip: '文件操作',
    itemBuilder: (_) => const [
      PopupMenuItem(value: 'open', child: Text('查看文件')),
      PopupMenuItem(value: 'location', child: Text('打开位置')),
    ],
    onSelected: (action) {
      if (action == 'open') {
        view();
      } else {
        showDialog<void>(
          context: context,
          builder: (_) => ReceivedFilesDialog(
            model: model,
            loadFiles: job.destination.listFiles,
            location: job.destination.label,
            focusName: file.name,
          ),
        );
      }
    },
  );
}

class _Result extends StatelessWidget {
  const _Result(this.offer, ItemReceipt this.receipt, {this.trailing})
    : outgoing = false,
      pending = false,
      retried = false;

  const _Result.outgoing(
    this.offer,
    this.receipt, {
    required this.pending,
    required this.retried,
  }) : outgoing = true,
       trailing = null;

  final ItemOffer offer;
  final ItemReceipt? receipt;
  final Widget? trailing;
  final bool outgoing;
  final bool pending;
  final bool retried;

  @override
  Widget build(BuildContext context) {
    final savedName = receipt?.savedName;
    final renamed = outgoing && savedName != null && savedName != offer.name;
    final (icon, status) = switch (receipt) {
      ItemReceipt(saved: true) when renamed => (
        Icons.check_circle_outline,
        '已送达 · 保存为 $savedName',
      ),
      ItemReceipt(saved: true) => (
        Icons.check_circle_outline,
        '${outgoing ? '已送达 · ' : ''}${readableSize(offer.size)}',
      ),
      ItemReceipt(:final outcome) => (Icons.error_outline, outcome.label),
      null when pending => (Icons.help_outline, '待核对回执'),
      null => (Icons.remove_circle_outline, '未送达'),
    };
    return _resultTile(
      outgoing ? offer.name : savedName ?? offer.name,
      icon,
      retried ? '$status · 已转入重试' : status,
      renamed: renamed,
      trailing: trailing,
    );
  }
}

Widget _resultTile(
  String name,
  IconData icon,
  String status, {
  required bool renamed,
  String? location,
  bool checking = false,
  Widget? trailing,
}) => ListTile(
  dense: true,
  isThreeLine: renamed || location != null,
  contentPadding: EdgeInsets.zero,
  leading: Icon(icon),
  title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
  subtitle: location == null
      ? Text(status)
      : Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(status),
            Text('${checking ? '核对位置' : '保存位置'}  $location'),
          ],
        ),
  trailing: trailing,
);

String _completed(Iterable<ItemReceipt> items, {required bool receiving}) {
  final saved = items.where((item) => item.saved).length;
  final failed = items.length - saved;
  final label = receiving ? '已接收' : '已送达';
  return '$label $saved 项${failed == 0 ? '' : '，$failed 项失败'}';
}
