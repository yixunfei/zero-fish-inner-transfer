import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../app/chat_history.dart';
import '../app/transfer_model.dart';
import '../core/models.dart';
import '../core/receipt_journal.dart';
import '../core/received_files.dart';
import '../core/transfer_service.dart';
import 'common.dart';
import 'job_cards.dart';
import 'received_files_dialog.dart';

enum AttachmentKind {
  image(Icons.image_outlined),
  video(Icons.movie_outlined),
  file(Icons.insert_drive_file_outlined);

  const AttachmentKind(this.icon);

  final IconData icon;

  static AttachmentKind fromName(String name) =>
      switch (p.extension(name).toLowerCase()) {
        '.png' ||
        '.jpg' ||
        '.jpeg' ||
        '.gif' ||
        '.webp' ||
        '.bmp' ||
        '.heic' ||
        '.heif' ||
        '.avif' => image,
        '.mp4' ||
        '.mov' ||
        '.webm' ||
        '.mkv' ||
        '.avi' ||
        '.m4v' ||
        '.wmv' ||
        '.3gp' ||
        '.mpeg' ||
        '.mpg' => video,
        _ => file,
      };
}

typedef _TimelineItem = ({String id, DateTime at, bool sent, Widget content});

class ConversationTimeline extends StatefulWidget {
  const ConversationTimeline({
    super.key,
    required this.model,
    required this.peer,
    required this.retryMessage,
  });

  final TransferModel model;
  final String peer;
  final ValueChanged<ChatEntry> retryMessage;

  @override
  State<ConversationTimeline> createState() => _ConversationTimelineState();
}

class _ConversationTimelineState extends State<ConversationTimeline> {
  final _scroll = ScrollController();
  _TimelineItem? _latest;
  bool _awayFromLatest = false;
  TransferModel get model => widget.model;
  String get peer => widget.peer;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  void _onScroll() {
    final away = _scroll.offset > 100;
    if (away != _awayFromLatest) setState(() => _awayFromLatest = away);
  }

  void _followLatest(_TimelineItem? head) {
    final previous = _latest;
    _latest = head;
    if (head == null ||
        previous == null ||
        head.id == previous.id ||
        head.at.isBefore(previous.at) ||
        (!head.sent && _awayFromLatest)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scrollToLatest();
    });
  }

  void _scrollToLatest() {
    if (_scroll.hasClients && _scroll.offset > 0) {
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current = {
      for (final job in model.recentReceives)
        if (job.peer.fingerprint == peer) job.id: job,
    };
    final rows =
        <_TimelineItem>[
          for (final message in model.chat.history.forPeer(peer))
            (
              id: 'chat-${message.sent}-${message.message.id}',
              at: message.at,
              sent: message.sent,
              content: _messageBubble(context, message),
            ),
          for (final job in model.outgoing)
            if ((job.peer?.fingerprint ?? job.expectedFingerprint) == peer &&
                model.chat.history.showsActivity(peer, job.createdAt) &&
                job.offers.any((offer) => offer.kind == ItemKind.file))
              (
                id: 'out-${job.id}',
                at: job.createdAt,
                sent: true,
                content: _outgoing(context, job),
              ),
          for (final job in current.values)
            if (model.chat.history.showsActivity(peer, job.createdAt) &&
                job.items.any((offer) => offer.kind == ItemKind.file))
              (
                id: 'in-${job.id}',
                at: job.createdAt,
                sent: false,
                content: _incoming(context, job),
              ),
          for (final record in model.recoveredReceipts)
            if (record.fingerprint == peer &&
                model.chat.history.showsActivity(peer, record.activityAt) &&
                !current.containsKey(record.receipt.id) &&
                (record.offers.any((offer) => offer.kind == ItemKind.file) ||
                    record.receipt.items.any(
                      (entry) => entry.savedName != null,
                    )))
              (
                id: 'in-${record.receipt.id}',
                at: record.activityAt,
                sent: false,
                content: _recovered(context, record),
              ),
        ]..sort((a, b) {
          final time = b.at.compareTo(a.at);
          return time == 0 ? b.id.compareTo(a.id) : time;
        });
    _followLatest(rows.firstOrNull);
    if (rows.isEmpty) {
      return const Center(child: Text('发送一条消息，开始聊天'));
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        ListView.builder(
          controller: _scroll,
          reverse: true,
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
          itemCount: rows.length,
          findChildIndexCallback: (key) {
            final index = rows.indexWhere((row) => ValueKey(row.id) == key);
            return index < 0 ? null : index;
          },
          itemBuilder: (context, index) {
            final row = rows[index];
            final older = rows.elementAtOrNull(index + 1);
            final date = row.at.toLocal();
            final showDate =
                older == null || !DateUtils.isSameDay(date, older.at.toLocal());
            final time = MaterialLocalizations.of(
              context,
            ).formatTimeOfDay(TimeOfDay.fromDateTime(date));
            return Column(
              key: ValueKey(row.id),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showDate)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      child: Text(
                        MaterialLocalizations.of(context).formatShortDate(date),
                      ),
                    ),
                  ),
                _Bubble(sent: row.sent, time: time, child: row.content),
              ],
            );
          },
        ),
        if (_awayFromLatest)
          Positioned(
            bottom: 10,
            right: 14,
            child: FilledButton.tonalIcon(
              onPressed: _scrollToLatest,
              icon: const Icon(Icons.keyboard_arrow_down_rounded),
              label: const Text('回到最新'),
            ),
          ),
      ],
    );
  }

  Widget _messageBubble(BuildContext context, ChatEntry message) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 5,
    children: [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Flexible(child: SelectableText(message.message.text)),
          IconButton(
            onPressed: () => copyText(context, message.message.text),
            tooltip: '复制消息',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.copy_rounded, size: 17),
          ),
        ],
      ),
      if (message.sent)
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                message.delivered ? '已送达' : message.failure ?? '待确认',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            if (!message.delivered)
              TextButton(
                onPressed: model.chat.sending
                    ? null
                    : () => widget.retryMessage(message),
                child: const Text('重试'),
              ),
          ],
        ),
    ],
  );

  Widget _outgoing(BuildContext context, OutgoingTransfer job) => _FileMessage(
    offers: job.offers,
    status: job.ended
        ? job.failure ??
              (job.results.length == job.offers.length &&
                      job.results.every((item) => item.saved) &&
                      !job.needsReceipt
                  ? '已送达'
                  : '查看发送结果')
        : job.phase,
    action: () =>
        _showTransfer(context, () => OutgoingCard(model: model, job: job)),
  );

  Widget _incoming(BuildContext context, IncomingTransfer job) {
    final approval = model.approvals
        .whereType<ReceiveApproval>()
        .where((item) => identical(item.job, job))
        .firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        _FileMessage(
          offers: job.items,
          status: job.ended ? job.failure ?? '查看接收结果' : job.phase,
          action: () => _showTransfer(
            context,
            () => IncomingCard(model: model, job: job),
          ),
          preview: job.received
              .where((item) => item.file != null)
              .firstOrNull
              ?.file,
        ),
        if (approval != null)
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              FilledButton.icon(
                onPressed: () => model.respond(approval, true),
                icon: const Icon(Icons.download_done_rounded, size: 18),
                label: const Text('接收'),
              ),
              OutlinedButton(
                onPressed: () => model.respond(approval, false),
                child: const Text('拒绝'),
              ),
            ],
          ),
      ],
    );
  }

  Widget _recovered(BuildContext context, RecordedIncoming record) {
    final offers = record.offers.any((offer) => offer.kind == ItemKind.file)
        ? record.offers
        : [
            for (final item in record.receipt.items)
              if (item.savedName case final name?)
                ItemOffer(ItemKind.file, name, 0),
          ];
    ReceivedFile? preview;
    if (Platform.isWindows) {
      for (final item in record.receipt.items) {
        final location = record.savedLocations[item.index];
        final name = item.savedName;
        if (location != null &&
            name != null &&
            validFilename(name) &&
            !location.contains('\u0000') &&
            p.windows.isAbsolute(location) &&
            !p.windows.isRootRelative(location)) {
          preview = ReceivedFile(name, p.windows.join(location, name));
          break;
        }
      }
    }
    return _FileMessage(
      offers: offers,
      status: record.receipt.complete ? '查看接收结果' : '接收未完成',
      preview: preview,
      action: () => _showTransfer(
        context,
        () => RecoveredIncomingCard(
          record: record,
          peer: model.profile.paired[peer]?.identity,
          onViewFile: Platform.isWindows
              ? (file) => runAction(model, () => model.platform.viewFile(file))
              : null,
          onAndroidLocation: Platform.isAndroid
              ? (name, location) =>
                    _openAndroidLocation(context, name, location)
              : null,
        ),
        androidSavedFiles: true,
      ),
    );
  }

  Future<void> _openAndroidLocation(
    BuildContext context,
    String name,
    String location,
  ) => showDialog<void>(
    context: context,
    builder: (dialog) => location == model.receiveLocation
        ? ReceivedFilesDialog(model: model, focusName: name, location: location)
        : AlertDialog(
            title: const Text('原接收位置'),
            content: SelectableText('$name\n$location'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('关闭'),
              ),
            ],
          ),
  );

  Future<void> _showTransfer(
    BuildContext context,
    Widget Function() card, {
    bool androidSavedFiles = false,
  }) => showDialog<void>(
    context: context,
    builder: (dialog) => ListenableBuilder(
      listenable: model,
      builder: (context, _) => AlertDialog(
        title: const Text('附件详情'),
        scrollable: true,
        content: SizedBox(width: 540, child: card()),
        actions: [
          if (Platform.isAndroid && androidSavedFiles)
            TextButton(
              onPressed: () => showDialog<void>(
                context: dialog,
                builder: (_) => ReceivedFilesDialog(model: model),
              ),
              child: const Text('查看接收文件'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('关闭'),
          ),
        ],
      ),
    ),
  );
}

class _FileMessage extends StatelessWidget {
  const _FileMessage({
    required this.offers,
    required this.status,
    required this.action,
    this.preview,
  });

  final List<ItemOffer> offers;
  final String status;
  final VoidCallback action;
  final ReceivedFile? preview;

  @override
  Widget build(BuildContext context) {
    final files = offers.where((offer) => offer.kind == ItemKind.file).toList();
    final first = files.firstOrNull;
    if (first == null) {
      return InkWell(onTap: action, child: Text(status));
    }
    final kind = AttachmentKind.fromName(first.name);
    final image = preview;
    final showImage =
        Platform.isWindows &&
        files.length == 1 &&
        first.size > 0 &&
        first.size <= 16 * 1024 * 1024 &&
        image != null &&
        kind == AttachmentKind.image;
    return InkWell(
      onTap: action,
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: 285,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 7,
          children: [
            if (showImage)
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.file(
                  File(image.source),
                  cacheWidth: 560,
                  height: 140,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            Row(
              spacing: 9,
              children: [
                Icon(kind.icon),
                Expanded(
                  child: Text(
                    files.length == 1
                        ? first.name
                        : '${first.name} 等 ${files.length} 个附件',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const Icon(Icons.chevron_right_rounded, size: 18),
              ],
            ),
            Text(
              [
                if (batchSize(files) > 0) readableSize(batchSize(files)),
                status,
              ].join(' · '),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.sent, required this.time, required this.child});

  final bool sent;
  final String time;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Align(
      alignment: sent ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            crossAxisAlignment: sent
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            spacing: 3,
            children: [
              Material(
                color: sent
                    ? colors.primaryContainer
                    : colors.surfaceContainerLowest,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(16),
                    topRight: const Radius.circular(16),
                    bottomLeft: Radius.circular(sent ? 16 : 5),
                    bottomRight: Radius.circular(sent ? 5 : 16),
                  ),
                  side: sent
                      ? BorderSide.none
                      : BorderSide(color: colors.outlineVariant),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 9,
                  ),
                  child: DefaultTextStyle.merge(
                    style: TextStyle(
                      color: sent
                          ? colors.onPrimaryContainer
                          : colors.onSurface,
                    ),
                    child: child,
                  ),
                ),
              ),
              Text(time, style: theme.textTheme.labelSmall),
            ],
          ),
        ),
      ),
    );
  }
}
