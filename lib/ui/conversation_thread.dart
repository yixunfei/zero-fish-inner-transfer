import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/chat_history.dart';
import '../app/platform_bridge.dart';
import '../app/transfer_model.dart';
import '../core/chat_message.dart';
import '../core/models.dart';
import '../core/transfer_service.dart' show transferError;
import 'appearance_dialog.dart';
import 'common.dart';
import 'contact_actions.dart';
import 'conversation_timeline.dart';

typedef _Attachment = ({SendItem file, Uint8List? preview});

class ConversationDraft {
  String text = '';
  final attachments = <_Attachment>[];
  Future<void> drops = Future.value();
  int pendingDrops = 0;
  String? dropFeedback;
}

class ConversationThread extends StatefulWidget {
  const ConversationThread({
    super.key,
    required this.model,
    required this.peer,
    required this.draft,
    required this.onDraftUpdate,
    this.onBack,
  });

  final TransferModel model;
  final String peer;
  final ConversationDraft draft;
  final VoidCallback onDraftUpdate;
  final VoidCallback? onBack;

  @override
  State<ConversationThread> createState() => _ConversationThreadState();
}

class _ConversationThreadState extends State<ConversationThread> {
  late final _text = TextEditingController(text: widget.draft.text);
  var _importing = false;
  var _sendingAttachments = false;
  String? _feedback;
  TransferModel get _model => widget.model;
  String get _peer => widget.peer;
  List<_Attachment> get _attachments => widget.draft.attachments;

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) _model.conversationDropTargets.add(_receiveDrop);
  }

  @override
  void dispose() {
    _model.conversationDropTargets.remove(_receiveDrop);
    _text.dispose();
    super.dispose();
  }

  bool _receiveDrop(
    Offset physicalPosition,
    Future<ImportedContent> Function() load,
  ) {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return false;
    final box = context.findRenderObject();
    final position = physicalPosition / View.of(context).devicePixelRatio;
    if (box is! RenderBox ||
        !box.hasSize ||
        !(Offset.zero & box.size).contains(box.globalToLocal(position))) {
      return false;
    }
    final draft = widget.draft;
    final refresh = widget.onDraftUpdate;
    if (draft.pendingDrops >= 4) {
      draft.dropFeedback = '正在读取拖入的文件，请稍后再试';
      refresh();
      return true;
    }
    draft.pendingDrops++;
    final operation = draft.drops.then((_) async {
      try {
        final content = await load();
        draft.dropFeedback = _appendAttachments(draft, [
          for (final file in content.files) (file: file, preview: null),
        ], issues: content.issues);
      } on Exception {
        draft.dropFeedback = '无法读取拖入的文件';
      } finally {
        draft.pendingDrops--;
        refresh();
      }
    });
    draft.drops = operation;
    unawaited(operation);
    refresh();
    return true;
  }

  Future<void> _send(Set<String> recipients) async {
    final text = _text.text.trim();
    if (text.isEmpty || _model.chat.sending) return;
    try {
      final results = await _model.chat.send(recipients, text);
      if (!mounted) return;
      if (_text.text.trim() == text) {
        _text.clear();
        widget.draft.text = '';
      }
      setState(() => _feedback = results.singleOrNull?.failure);
      if (results.length > 1) await _showBroadcastResult(results);
    } on Exception catch (error) {
      _showError(error);
    }
  }

  Future<void> _showBroadcastResult(List<ChatEntry> results) =>
      showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('群发结果'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final row in results)
                ListTile(
                  title: Text(_model.peerName(row.peer)),
                  subtitle: Text(row.failure ?? '已送达'),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
          ],
        ),
      );

  Future<void> _retry(ChatEntry message) async {
    try {
      final results = await _model.chat.retry(message);
      if (mounted) setState(() => _feedback = results.singleOrNull?.failure);
    } on Exception catch (error) {
      _showError(error);
    }
  }

  Future<void> _broadcast() async {
    final selection = await showDialog<Set<String>>(
      context: context,
      builder: (_) => _BroadcastPicker(_model, _peer),
    );
    if (mounted && selection != null) await _send(selection);
  }

  void _showError(Exception error) {
    if (!mounted) return;
    setState(() {
      _feedback = error is PlatformException
          ? error.message ?? '系统操作失败，请重试'
          : transferError(error);
    });
  }

  Future<void> _choose(Future<ImportedContent> Function() open) async {
    if (_importing || _sendingAttachments) return;
    setState(() => _importing = true);
    try {
      final selection = await open();
      if (!mounted) return;
      setState(() {
        _feedback = _appendAttachments(widget.draft, [
          for (final file in selection.files) (file: file, preview: null),
        ], issues: selection.issues);
      });
    } on Exception catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  String? _appendAttachments(
    ConversationDraft draft,
    List<_Attachment> requested, {
    Map<ImportIssue, int> issues = const {},
  }) {
    final attachments = draft.attachments;
    var size = batchSize(attachments.map((item) => item.file.offer));
    var skipped = 0;
    for (final attachment in requested) {
      final bytes = attachment.file.offer.size;
      if (attachments.length >= maxBatchItems || size + bytes > maxBatchBytes) {
        skipped++;
        continue;
      }
      size += bytes;
      attachments.add(attachment);
    }
    final messages = [
      if (skipped > 0) '$skipped 项超过本次的数量或 64 GiB 上限',
      for (final entry in issues.entries) '${entry.key.label} ${entry.value} 项',
    ];
    return messages.isEmpty ? null : messages.join('、');
  }

  Future<void> _sendAttachments() async {
    if (_attachments.isEmpty ||
        _sendingAttachments ||
        _model.sending ||
        _importing ||
        widget.draft.pendingDrops > 0) {
      return;
    }
    final submitted = _attachments.toList(growable: false);
    final draft = widget.draft;
    setState(() {
      _sendingAttachments = true;
      _feedback = null;
    });
    try {
      await _model.sendConversationFiles(_peer, [
        for (final item in submitted) item.file,
      ]);
      draft.attachments.removeWhere(submitted.contains);
    } on Exception catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _sendingAttachments = false);
    }
  }

  Future<void> _screenshot() async {
    if (_importing || _sendingAttachments) return;
    setState(() => _importing = true);
    try {
      final png = await showDialog<Uint8List>(
        context: context,
        builder: (_) => _ScreenshotDialog(_model),
      );
      if (!mounted || png == null) return;
      _addClipboardImage(png);
    } on Exception catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _addClipboardImage(Uint8List png) {
    final name = 'Screenshot-${DateTime.now().millisecondsSinceEpoch}.png';
    final item = SendItem(
      ItemOffer(ItemKind.file, name, png.length),
      () => Stream.value(png),
    );
    setState(
      () => _feedback = _appendAttachments(widget.draft, [
        (file: item, preview: png),
      ]),
    );
  }

  Future<void> _pasteClipboard() async {
    if (_importing || _sendingAttachments) return;
    setState(() => _importing = true);
    try {
      final files = await _model.platform.clipboardFiles();
      if (!mounted) return;
      if (files.files.isNotEmpty || files.issues.isNotEmpty) {
        setState(() {
          _feedback = _appendAttachments(widget.draft, [
            for (final file in files.files) (file: file, preview: null),
          ], issues: files.issues);
        });
        return;
      }
      try {
        final image = await _model.platform.clipboardImage();
        if (mounted) _addClipboardImage(image);
        return;
      } on TransferException {
        // The clipboard may contain plain text instead of an image.
      }
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      if (data?.text case final text? when text.isNotEmpty) {
        _insertPastedText(text);
      } else {
        setState(() => _feedback = '剪贴板中没有可发送的文件、图片或文字');
      }
    } on Exception catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _insertPastedText(String text) {
    final current = _text.value;
    final selection = current.selection.isValid
        ? current.selection
        : TextSelection.collapsed(offset: current.text.length);
    final room =
        maxChatCharacters -
        current.text.length +
        selection.end -
        selection.start;
    if (room <= 0) return;
    var pasted = text.length > room ? text.substring(0, room) : text;
    if (pasted.isNotEmpty &&
        pasted.codeUnitAt(pasted.length - 1) >= 0xd800 &&
        pasted.codeUnitAt(pasted.length - 1) <= 0xdbff) {
      pasted = pasted.substring(0, pasted.length - 1);
    }
    final next = current.text.replaceRange(
      selection.start,
      selection.end,
      pasted,
    );
    _text.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(
        offset: selection.start + pasted.length,
      ),
    );
    widget.draft.text = next;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _threadHeader(context),
        const Divider(height: 1),
        Expanded(
          child: ConversationBackground(
            appearance: _model.profile.appearance,
            wallpaper: _model.profile.wallpaper,
            child: ConversationTimeline(
              model: _model,
              peer: _peer,
              retryMessage: _retry,
            ),
          ),
        ),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: constraints.maxHeight * .55),
          child: SingleChildScrollView(child: _composer(context)),
        ),
      ],
    ),
  );

  Widget _threadHeader(BuildContext context) {
    final name = _model.peerName(_peer);
    final online = _model.chatEndpoint(_peer) != null;
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surfaceContainerLowest,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          spacing: 9,
          children: [
            if (widget.onBack case final callback?)
              IconButton(
                onPressed: callback,
                icon: const Icon(Icons.arrow_back_rounded),
                tooltip: '返回会话列表',
              ),
            ContactAvatar(name, radius: 18),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                  Text(
                    online
                        ? '可连接'
                        : '离线 · ${_peer.substring(0, 8).toUpperCase()}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: online
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: () =>
                  writeEmail(context, _model, _peer, initialBody: _text.text),
              icon: const Icon(Icons.mail_outline_rounded),
              tooltip: '写邮件',
            ),
            PopupMenuButton<String>(
              tooltip: '联系人操作',
              onSelected: (value) => switch (value) {
                'edit' => editContact(context, _model, _peer),
                'reconnect' => reconnectContact(context, _model, _peer),
                'fingerprint' => copyText(context, _peer),
                'clear' => clearConversation(context, _model, id: _peer),
                _ => removeContact(context, _model, _peer),
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit', child: Text('编辑联系人')),
                PopupMenuItem(value: 'reconnect', child: Text('重新连接')),
                PopupMenuItem(value: 'fingerprint', child: Text('复制身份指纹')),
                PopupMenuItem(value: 'clear', child: Text('清空此会话')),
                PopupMenuItem(value: 'forget', child: Text('解除配对')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _composer(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLowest,
        border: Border(top: BorderSide(color: colors.outlineVariant)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            if ((_feedback ?? widget.draft.dropFeedback) case final text?)
              Text(text, style: TextStyle(color: colors.onSurfaceVariant)),
            if (_attachments.isNotEmpty) _attachmentTray(),
            _tools(),
            Row(
              spacing: 8,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: CallbackShortcuts(
                    bindings: {
                      const SingleActivator(
                        LogicalKeyboardKey.enter,
                        control: true,
                      ): () =>
                          _send({_peer}),
                      const SingleActivator(
                        LogicalKeyboardKey.numpadEnter,
                        control: true,
                      ): () =>
                          _send({_peer}),
                      if (Platform.isWindows)
                        const SingleActivator(
                          LogicalKeyboardKey.keyV,
                          control: true,
                        ): _pasteClipboard,
                    },
                    child: TextField(
                      controller: _text,
                      autofocus: Platform.isWindows,
                      minLines: 1,
                      maxLines: 3,
                      maxLength: maxChatCharacters,
                      onChanged: (value) => widget.draft.text = value,
                      decoration: InputDecoration(
                        hintText: Platform.isWindows
                            ? '输入消息 · Ctrl + Enter 发送'
                            : '输入消息',
                        counterText: '',
                      ),
                    ),
                  ),
                ),
                ValueListenableBuilder(
                  valueListenable: _text,
                  builder: (context, value, _) => IconButton.filled(
                    onPressed: value.text.trim().isEmpty || _model.chat.sending
                        ? null
                        : () => _send({_peer}),
                    icon: const Icon(Icons.send_rounded),
                    tooltip: '发送消息',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _tools() {
    final enabled = !_importing && !_sendingAttachments;
    return Wrap(
      spacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        IconButton(
          onPressed: enabled
              ? () => _choose(() => _model.platform.pickFiles(mediaOnly: true))
              : null,
          tooltip: '选择图片或视频',
          icon: const Icon(Icons.perm_media_outlined),
        ),
        IconButton(
          onPressed: enabled ? () => _choose(_model.platform.pickFiles) : null,
          tooltip: '添加文件',
          icon: const Icon(Icons.attach_file_rounded),
        ),
        IconButton(
          onPressed: enabled
              ? () => _choose(_model.pickFolderAttachment)
              : null,
          tooltip: '发送文件夹',
          icon: const Icon(Icons.folder_zip_outlined),
        ),
        if (Platform.isWindows) ...[
          IconButton(
            onPressed: enabled ? _screenshot : null,
            tooltip: '快速截图',
            icon: const Icon(Icons.screenshot_monitor_outlined),
          ),
          IconButton(
            onPressed: enabled ? _pasteClipboard : null,
            tooltip: '粘贴文件、图片或文字',
            icon: const Icon(Icons.content_paste_rounded),
          ),
        ],
        if (Platform.isAndroid)
          ValueListenableBuilder(
            valueListenable: _text,
            builder: (context, value, _) => PopupMenuButton<String>(
              tooltip: '更多发送选项',
              icon: const Icon(Icons.more_horiz_rounded),
              onSelected: (action) => action == 'video'
                  ? _choose(_model.platform.recordVideo)
                  : _broadcast(),
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'video',
                  enabled: enabled,
                  child: const Text('录制视频'),
                ),
                PopupMenuItem(
                  value: 'broadcast',
                  enabled: _canBroadcast(value.text),
                  child: const Text('群发消息'),
                ),
              ],
            ),
          ),
        if (!Platform.isAndroid)
          ValueListenableBuilder(
            valueListenable: _text,
            builder: (context, value, _) => IconButton(
              tooltip: '群发消息',
              icon: const Icon(Icons.groups_outlined),
              onPressed: _canBroadcast(value.text) ? _broadcast : null,
            ),
          ),
        if (_importing || widget.draft.pendingDrops > 0)
          const Padding(
            padding: EdgeInsets.all(10),
            child: SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
      ],
    );
  }

  bool _canBroadcast(String text) =>
      _model.profile.paired.length > 1 &&
      text.trim().isNotEmpty &&
      !_model.chat.sending;

  Widget _attachmentTray() => Column(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      SizedBox(
        height: 66,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: _attachments.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (context, index) {
            final attachment = _attachments[index];
            final offer = attachment.file.offer;
            return InputChip(
              avatar: attachment.preview != null
                  ? ClipOval(
                      child: Image.memory(
                        attachment.preview!,
                        cacheWidth: 80,
                        width: 28,
                        height: 28,
                        fit: BoxFit.cover,
                      ),
                    )
                  : Icon(AttachmentKind.fromName(offer.name).icon, size: 18),
              label: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 170),
                child: Text(
                  offer.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              onDeleted: _sendingAttachments
                  ? null
                  : () => setState(() => _attachments.removeAt(index)),
            );
          },
        ),
      ),
      FilledButton.tonalIcon(
        onPressed:
            _sendingAttachments ||
                _model.sending ||
                _importing ||
                widget.draft.pendingDrops > 0
            ? null
            : _sendAttachments,
        icon: const Icon(Icons.file_upload_outlined),
        label: Text(
          _sendingAttachments ? '附件发送中' : '发送 ${_attachments.length} 个附件',
        ),
      ),
    ],
  );
}

class _ScreenshotDialog extends StatefulWidget {
  const _ScreenshotDialog(this.model);
  final TransferModel model;

  @override
  State<_ScreenshotDialog> createState() => _ScreenshotDialogState();
}

class _ScreenshotDialogState extends State<_ScreenshotDialog> {
  int? _sequence;
  Uint8List? _image;
  String? _status;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _capture();
    });
  }

  Future<void> _capture() async {
    setState(() {
      _busy = true;
      _image = null;
      _status = null;
    });
    try {
      final sequence = await widget.model.platform.startScreenshot();
      if (mounted) setState(() => _sequence = sequence);
    } on PlatformException {
      if (mounted) setState(() => _status = '无法打开截图工具，可按 Win + Shift + S 截图');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _paste() async {
    setState(() => _busy = true);
    try {
      final image = await widget.model.platform.clipboardImage(
        after: _sequence,
      );
      if (mounted) {
        setState(() {
          _image = image;
          _status = null;
        });
      }
    } on Exception catch (error) {
      if (mounted) setState(() => _status = transferError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('快速截图'),
    scrollable: true,
    content: SizedBox(
      width: 470,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          const Text('打开 Windows 截图工具或按 Win + Shift + S，选区后回到这里粘贴。'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _busy ? null : _capture,
                icon: const Icon(Icons.crop_free_rounded),
                label: const Text('打开截图工具'),
              ),
              FilledButton.tonal(
                onPressed: _busy ? null : _paste,
                child: const Text('粘贴截图'),
              ),
            ],
          ),
          if (_status case final status?) Text(status),
          if (_image case final png?)
            Image.memory(
              png,
              cacheWidth: 900,
              height: 210,
              fit: BoxFit.contain,
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _image == null || _busy
            ? null
            : () => Navigator.pop(context, _image),
        child: const Text('加入附件'),
      ),
    ],
  );
}

class _BroadcastPicker extends StatefulWidget {
  const _BroadcastPicker(this.model, this.current);
  final TransferModel model;
  final String current;

  @override
  State<_BroadcastPicker> createState() => _BroadcastPickerState();
}

class _BroadcastPickerState extends State<_BroadcastPicker> {
  late final _selected = {widget.current};

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('选择群发联系人'),
    scrollable: true,
    content: SizedBox(
      width: 390,
      child: Column(
        children: [
          for (final peer in widget.model.profile.paired.keys)
            CheckboxListTile(
              title: Text(widget.model.peerName(peer)),
              value: _selected.contains(peer),
              onChanged:
                  _selected.length == maxChatRecipients &&
                      !_selected.contains(peer)
                  ? null
                  : (value) => setState(() {
                      if (value == true) {
                        _selected.add(peer);
                      } else {
                        _selected.remove(peer);
                      }
                    }),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _selected.length < 2
            ? null
            : () => Navigator.pop(context, _selected),
        child: Text('发送给 ${_selected.length} 位联系人'),
      ),
    ],
  );
}
