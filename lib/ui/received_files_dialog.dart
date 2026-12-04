import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/transfer_model.dart';
import '../core/models.dart';
import '../core/received_files.dart';

class ReceivedFilesDialog extends StatefulWidget {
  const ReceivedFilesDialog({
    super.key,
    required this.model,
    this.loadFiles,
    this.focusName,
    this.location,
  });

  final TransferModel model;
  final Future<List<ReceivedFile>> Function()? loadFiles;
  final String? focusName;
  final String? location;

  @override
  State<ReceivedFilesDialog> createState() => _ReceivedFilesDialogState();
}

class _ReceivedFilesDialogState extends State<ReceivedFilesDialog> {
  static int _lastLookupId = 0;
  Future<List<ReceivedFile>>? _files;
  int? _lookupId;
  bool get _busy => _lookupId != null;
  String? _message;

  Future<List<ReceivedFile>> _readFiles() =>
      (widget.loadFiles ?? widget.model.savedFiles)().timeout(
        const Duration(seconds: 3),
      );

  Future<void> _open(ReceivedFile file, {required bool save}) async {
    final lookupId = ++_lastLookupId;
    setState(() {
      _lookupId = lookupId;
      _message = null;
    });
    String? message;
    try {
      if (save) {
        final exported = await widget.model.platform.saveFileAs(
          file,
          lookupId: lookupId,
        );
        if (exported != null) {
          message = exported.name == null ? '已另存文件' : '已另存 ${exported.name}';
        }
      } else {
        await widget.model.platform.viewFile(file, lookupId: lookupId);
      }
    } on PlatformException catch (error) {
      message = error.message ?? '无法访问此文件';
    } on Exception {
      message = '无法访问此文件';
    } finally {
      if (mounted && _lookupId == lookupId) {
        setState(() {
          _lookupId = null;
          _message = message;
        });
      }
    }
  }

  void _cancelLookup() {
    if (_lookupId case final int id) {
      _lookupId = null;
      unawaited(widget.model.platform.cancelReceivedFileLookup(id));
    }
  }

  @override
  void dispose() {
    _cancelLookup();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) _cancelLookup();
    },
    child: AlertDialog(
      title: Text(widget.model.usesCustomAndroidDirectory ? '接收目录' : '已接收文件'),
      content: SizedBox(
        width: 490,
        height: (MediaQuery.sizeOf(context).height * 0.46).clamp(120.0, 420.0),
        child: FutureBuilder<List<ReceivedFile>>(
          future: _files ??= _readFiles(),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (snapshot.error case final Object error) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(switch (error) {
                    TimeoutException() => '读取接收目录超时，请稍后重试',
                    TransferException(:final message) => message,
                    _ => '无法读取接收目录',
                  }),
                  TextButton(
                    onPressed: () => setState(() {
                      _files = null;
                    }),
                    child: const Text('重试'),
                  ),
                ],
              );
            }
            final files = [...snapshot.data!];
            final selected = files.indexWhere(
              (file) => file.name == widget.focusName,
            );
            if (selected > 0) files.insert(0, files.removeAt(selected));
            if (files.isEmpty) return const Text('此目录还没有文件。');
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.location case final location?) Text(location),
                if (widget.focusName != null && selected < 0)
                  const Text('此位置中找不到该文件，文件可能已移动。'),
                if (_busy) const LinearProgressIndicator(),
                if (_message case final String message)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(message),
                  ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: files.length,
                    itemBuilder: (context, index) {
                      final file = files[index];
                      return ListTile(
                        selected: file.name == widget.focusName,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          file.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: _busy ? null : () => _open(file, save: false),
                        trailing: TextButton(
                          onPressed: _busy
                              ? null
                              : () => _open(file, save: true),
                          child: const Text('另存为'),
                        ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('完成'),
        ),
      ],
    ),
  );
}
