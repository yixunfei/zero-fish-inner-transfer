import 'dart:async';

import 'package:flutter/material.dart';

import '../app/transfer_model.dart';
import '../core/models.dart';
import 'contact_actions.dart';
import 'conversation_thread.dart';
import 'home.dart';
import 'job_cards.dart';
import 'settings_dialog.dart';

Future<void> openChat(
  BuildContext context,
  TransferModel model, {
  String? peer,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => ChatWorkspace(model: model, initialPeer: peer),
  ),
);

class ChatWorkspace extends StatefulWidget {
  const ChatWorkspace({super.key, required this.model, this.initialPeer});

  final TransferModel model;
  final String? initialPeer;

  @override
  State<ChatWorkspace> createState() => _ChatWorkspaceState();
}

enum _DirectoryView { chats, contacts }

class _ChatWorkspaceState extends State<ChatWorkspace> {
  final _drafts = <String, ConversationDraft>{};
  final _promptedApprovals = <Approval>{};
  final _searchController = TextEditingController();
  _DirectoryView _view = _DirectoryView.chats;
  bool _approvalPromptOpen = false;
  bool _directoryCollapsed = false;
  double _directoryWidth = 318;
  String? _peer;
  String _search = '';
  TransferModel get _model => widget.model;

  @override
  void initState() {
    super.initState();
    _peer = widget.initialPeer;
    _model.chat.markOpen(_peer);
    _model.addListener(_queueApprovalPrompt);
    _queueApprovalPrompt();
  }

  @override
  void dispose() {
    _model.chat.markOpen(null);
    _model.removeListener(_queueApprovalPrompt);
    _searchController.dispose();
    super.dispose();
  }

  void _select(String? peer) {
    setState(() => _peer = peer);
    _model.chat.markOpen(peer);
  }

  void _queueApprovalPrompt() {
    _promptedApprovals.removeWhere(
      (approval) => !_model.approvals.contains(approval),
    );
    if (!mounted || !_model.profile.requestPopups || _approvalPromptOpen) {
      return;
    }
    final approval = _model.approvals
        .where((item) => !_promptedApprovals.contains(item))
        .firstOrNull;
    if (approval == null) return;
    _promptedApprovals.add(approval);
    _approvalPromptOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_model.profile.requestPopups ||
          !_model.approvals.contains(approval)) {
        _approvalPromptOpen = false;
        _queueApprovalPrompt();
        return;
      }
      unawaited(_openApprovalPrompt(approval));
    });
  }

  Future<void> _openApprovalPrompt(Approval approval) async {
    BuildContext? dialogContext;
    var closed = false;
    unawaited(
      approval.decision.answer.then((_) {
        if (!closed && dialogContext?.mounted == true) {
          final route = ModalRoute.of(dialogContext!);
          if (route != null) Navigator.of(dialogContext!).removeRoute(route);
        }
      }),
    );
    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialog) {
        dialogContext = dialog;
        if (!_model.approvals.contains(approval)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!closed && dialog.mounted) {
              final route = ModalRoute.of(dialog);
              if (route != null) Navigator.of(dialog).removeRoute(route);
            }
          });
        }
        return AlertDialog(
          title: const Text('收到待确认请求'),
          scrollable: true,
          content: SizedBox(
            width: (MediaQuery.sizeOf(dialog).width - 48).clamp(260.0, 520.0),
            child: ApprovalCard(
              model: _model,
              approval: approval,
              onRespond: (value) => Navigator.pop(dialog, value),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('稍后处理'),
            ),
          ],
        );
      },
    );
    closed = true;
    if (accepted != null && _model.approvals.contains(approval)) {
      _model.respond(approval, accepted);
    }
    _approvalPromptOpen = false;
    _queueApprovalPrompt();
  }

  Future<void> _transferCenter() async {
    _model.chat.markOpen(null);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (transfer) => TransferHome(
          model: _model,
          onOpenChat: (peer) {
            Navigator.pop(transfer);
            if (peer != null && mounted) _select(peer);
          },
        ),
      ),
    );
    if (mounted) _model.chat.markOpen(_peer);
  }

  Future<void> _requests() => showDialog<void>(
    context: context,
    builder: (dialog) => ListenableBuilder(
      listenable: _model,
      builder: (_, _) => AlertDialog(
        title: const Text('待处理请求'),
        scrollable: true,
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              if (_model.approvals.isEmpty) const Text('请求已处理。'),
              for (final approval in _model.approvals)
                ApprovalCard(
                  key: ObjectKey(approval),
                  model: _model,
                  approval: approval,
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('关闭'),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _model,
    builder: (context, _) => LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 740;
        final peer = _model.profile.paired.containsKey(_peer) ? _peer : null;
        final showDirectory = wide || peer == null;
        final thread = peer == null
            ? _emptyWorkspace(context)
            : ConversationThread(
                key: ValueKey(peer),
                model: _model,
                peer: peer,
                draft: _drafts.putIfAbsent(peer, ConversationDraft.new),
                onDraftUpdate: () {
                  if (mounted) setState(() {});
                },
                onBack: wide ? null : () => _select(null),
              );
        return PopScope(
          canPop: showDirectory,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && !showDirectory) _select(null);
          },
          child: Scaffold(
            appBar: showDirectory ? _appBar(wide) : null,
            body: SafeArea(
              top: !showDirectory,
              child: Column(
                children: [
                  if (_model.approvals.isNotEmpty) _approvalBanner(),
                  if (_model.notice case final notice?) _notice(notice),
                  Expanded(
                    child: wide
                        ? Row(
                            children: [
                              if (!_directoryCollapsed) ...[
                                SizedBox(
                                  width: _directoryWidth.clamp(
                                    240.0,
                                    constraints.maxWidth - 360,
                                  ),
                                  child: _directory(context),
                                ),
                                MouseRegion(
                                  cursor: SystemMouseCursors.resizeLeftRight,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onHorizontalDragUpdate: (details) =>
                                        setState(
                                          () => _directoryWidth =
                                              (_directoryWidth +
                                                      details.delta.dx)
                                                  .clamp(
                                                    240.0,
                                                    constraints.maxWidth - 360,
                                                  ),
                                        ),
                                    onDoubleTap: () =>
                                        setState(() => _directoryWidth = 318),
                                    child: const SizedBox(
                                      width: 8,
                                      child: VerticalDivider(width: 1),
                                    ),
                                  ),
                                ),
                              ],
                              Expanded(child: thread),
                            ],
                          )
                        : showDirectory
                        ? _directory(context)
                        : thread,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );

  PreferredSizeWidget _appBar(bool wide) => AppBar(
    titleSpacing: 14,
    title: const Row(
      spacing: 9,
      children: [
        Image(image: AssetImage('logo.webp'), width: 29, height: 29),
        Flexible(
          child: Text(
            'Zero Fish',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
    actions: [
      if (wide)
        IconButton(
          onPressed: () =>
              setState(() => _directoryCollapsed = !_directoryCollapsed),
          tooltip: _directoryCollapsed ? '展开会话侧栏' : '折叠会话侧栏',
          icon: Icon(
            _directoryCollapsed ? Icons.menu_rounded : Icons.menu_open_rounded,
          ),
        ),
      IconButton(
        onPressed: () => addContact(context, _model, onConnected: _select),
        tooltip: '添加联系人',
        icon: const Icon(Icons.person_add_alt_1_rounded),
      ),
      IconButton(
        onPressed: _transferCenter,
        tooltip: '传输中心',
        icon: Badge(
          isLabelVisible:
              _model.hasDraft ||
              _model.importing ||
              (_model.incoming?.ended == false) ||
              _model.sending,
          child: const Icon(Icons.folder_copy_outlined),
        ),
      ),
      IconButton(
        onPressed: () => showSettings(context, _model),
        tooltip: '设置',
        icon: const Icon(Icons.tune_rounded),
      ),
      const SizedBox(width: 4),
    ],
  );

  Widget _notice(String notice) => ColoredBox(
    color: Theme.of(context).colorScheme.surfaceContainerHigh,
    child: ListTile(
      dense: true,
      leading: const Icon(Icons.info_outline),
      title: Text(notice, maxLines: 3, overflow: TextOverflow.ellipsis),
      trailing: IconButton(
        onPressed: _model.dismissNotice,
        tooltip: '关闭提示',
        icon: const Icon(Icons.close_rounded),
      ),
    ),
  );

  Widget _approvalBanner() {
    final colors = Theme.of(context).colorScheme;
    final approval = _model.approvals.first;
    final (icon, title, name) = switch (approval) {
      PairApproval(:final peer) => (
        Icons.verified_user_outlined,
        '核对设备身份',
        peer.name,
      ),
      ReceiveApproval(:final job) => (
        Icons.file_download_outlined,
        '接收申请',
        job.peer.name,
      ),
    };
    return ColoredBox(
      color: colors.secondaryContainer,
      child: ListTile(
        dense: true,
        leading: Icon(icon, color: colors.onSecondaryContainer),
        title: Text(
          '$title · $name',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: FilledButton.tonal(
          onPressed: _requests,
          child: Text('处理 ${_model.approvals.length} 项'),
        ),
      ),
    );
  }

  Widget _directory(BuildContext context) {
    final theme = Theme.of(context);
    final previews = _latest();
    final peers = _model.profile.paired.keys.where(_matchesSearch).toList();
    peers.sort((a, b) {
      if (_view == _DirectoryView.chats) {
        final at = previews[a]?.at ?? DateTime(0);
        final bt = previews[b]?.at ?? DateTime(0);
        final recent = bt.compareTo(at);
        if (recent != 0) return recent;
      }
      return _model.peerName(a).compareTo(_model.peerName(b));
    });
    return Material(
      color: theme.colorScheme.surfaceContainerLowest,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 9,
              children: [
                SegmentedButton<_DirectoryView>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(
                      value: _DirectoryView.chats,
                      label: Text('会话'),
                      icon: Icon(Icons.chat_bubble_outline),
                    ),
                    ButtonSegment(
                      value: _DirectoryView.contacts,
                      label: Text('联系人'),
                      icon: Icon(Icons.people_outline),
                    ),
                  ],
                  selected: {_view},
                  onSelectionChanged: (value) =>
                      setState(() => _view = value.single),
                ),
                TextField(
                  controller: _searchController,
                  onChanged: (value) =>
                      setState(() => _search = value.trim().toLowerCase()),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜索姓名、备注或邮箱',
                    prefixIcon: const Icon(Icons.search_rounded, size: 19),
                    suffixIcon: _searchController.text.isEmpty
                        ? null
                        : IconButton(
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _search = '');
                            },
                            icon: const Icon(Icons.close_rounded, size: 18),
                            tooltip: '清除搜索',
                          ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: peers.isEmpty
                ? _emptyDirectory()
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 7),
                    itemCount: peers.length,
                    itemBuilder: (context, index) =>
                        _row(context, peers[index], previews[peers[index]]),
                  ),
          ),
          const Divider(height: 1),
          ListTile(
            dense: true,
            leading: ContactAvatar(_model.profile.name, radius: 16),
            title: Text(
              _model.profile.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(_model.profile.receiveEnabled ? '接收开启' : '接收关闭'),
            trailing: IconButton(
              onPressed: () => writeEmail(context, _model, null),
              tooltip: '撰写邮件',
              icon: const Icon(Icons.mail_outline_rounded),
            ),
          ),
        ],
      ),
    );
  }

  bool _matchesSearch(String id) {
    final contact = _model.profile.paired[id];
    if (contact == null) return false;
    return _search.isEmpty ||
        [
          _model.peerName(id),
          contact.identity.name,
          contact.email,
          id,
        ].any((value) => value.toLowerCase().contains(_search));
  }

  Map<String, ({DateTime at, String text})> _latest() {
    final rows = {
      for (final entry in _model.chat.history.latestByPeer.entries)
        entry.key: (at: entry.value.at, text: entry.value.message.text),
    };
    void include(String peer, DateTime time, Iterable<ItemOffer> offers) {
      if (!_model.chat.history.showsActivity(peer, time)) return;
      if (rows[peer] case (at: final at, text: _) when !time.isAfter(at)) {
        return;
      }
      final file = offers
          .where((item) => item.kind == ItemKind.file)
          .firstOrNull;
      if (file != null) rows[peer] = (at: time, text: file.name);
    }

    for (final job in _model.outgoing) {
      if ((job.peer?.fingerprint ?? job.expectedFingerprint) case final peer?) {
        include(peer, job.createdAt, job.offers);
      }
    }
    for (final job in _model.recentReceives) {
      include(job.peer.fingerprint, job.createdAt, job.items);
    }
    for (final record in _model.recoveredReceipts) {
      include(record.fingerprint, record.activityAt, record.offers);
    }
    return rows;
  }

  Widget _row(
    BuildContext context,
    String id,
    ({DateTime at, String text})? latest,
  ) {
    final contact = _model.profile.paired[id];
    if (contact == null) return const SizedBox.shrink();
    final name = _model.peerName(id);
    final unread = _model.chat.unread[id];
    final subtitle = switch (_view) {
      _DirectoryView.chats => latest?.text ?? '开始聊天',
      _DirectoryView.contacts => [
        if (contact.identity.name != name) contact.identity.name,
        contact.identity.shortId,
        if (contact.email.isNotEmpty) contact.email,
      ].join(' · '),
    };
    return ListTile(
      selected: id == _peer,
      selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
      leading: Badge(
        isLabelVisible: unread != null,
        label: unread == null ? null : Text('$unread'),
        child: ContactAvatar(name, radius: 19),
      ),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: _view == _DirectoryView.contacts
          ? IconButton(
              onPressed: () => editContact(context, _model, id),
              tooltip: '编辑联系人',
              icon: const Icon(Icons.edit_outlined, size: 20),
            )
          : latest == null
          ? null
          : Text(
              _activityLabel(context, latest.at.toLocal()),
              style: Theme.of(context).textTheme.labelSmall,
            ),
      onTap: () => _select(id),
    );
  }

  String _activityLabel(BuildContext context, DateTime at) {
    final labels = MaterialLocalizations.of(context);
    return DateUtils.isSameDay(at, DateTime.now())
        ? labels.formatTimeOfDay(TimeOfDay.fromDateTime(at))
        : labels.formatShortDate(at);
  }

  Widget _emptyDirectory() => Center(
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: _search.isNotEmpty
          ? const Text('没有找到匹配的联系人')
          : FilledButton.tonalIcon(
              onPressed: () =>
                  addContact(context, _model, onConnected: _select),
              icon: const Icon(Icons.person_add_alt_1_rounded),
              label: const Text('添加联系人'),
            ),
    ),
  );

  Widget _emptyWorkspace(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        Icon(
          Icons.forum_outlined,
          size: 40,
          color: Theme.of(context).colorScheme.primary,
        ),
        Text(
          _model.profile.paired.isEmpty ? '添加联系人后开始聊天' : '选择一个会话',
          style: Theme.of(context).textTheme.titleMedium,
        ),
      ],
    ),
  );
}
