import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/appearance.dart';
import '../app/transfer_model.dart';
import '../core/models.dart';

const _imageLimit = 12 * 1024 * 1024;
const _accents = [
  defaultAccent,
  0xff315d9e,
  0xff267552,
  0xff6855a3,
  0xff995220,
];

Future<void> showAppearance(BuildContext context, TransferModel model) =>
    showDialog<void>(
      context: context,
      builder: (_) => _AppearanceDialog(model),
    );

class ConversationBackground extends StatelessWidget {
  const ConversationBackground({
    super.key,
    required this.appearance,
    required this.child,
    this.wallpaper,
    this.preview,
  });

  final Appearance appearance;
  final Widget child;
  final File? wallpaper;
  final Uint8List? preview;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final base = colors.surface;
    final color = Color(appearance.background ?? appearance.accent);
    final tint = Color.alphaBlend(
      color.withValues(alpha: appearance.intensity * .53),
      base,
    );
    final photo = wallpaper;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: appearance.background == null ? base : tint,
                gradient: appearance.style == BackdropStyle.gradient
                    ? LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [tint, base],
                      )
                    : null,
              ),
              child: switch (appearance.style) {
                BackdropStyle.dots => CustomPaint(
                  painter: _Dots(
                    color.withValues(alpha: appearance.intensity * .40),
                  ),
                ),
                BackdropStyle.photo when preview != null || photo != null =>
                  Opacity(
                    opacity: appearance.intensity,
                    child: preview != null
                        ? Image.memory(
                            preview!,
                            fit: BoxFit.cover,
                            cacheWidth: 860,
                          )
                        : Image.file(
                            photo!,
                            fit: BoxFit.cover,
                            cacheWidth: 1400,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          ),
                  ),
                _ => null,
              },
            ),
          ),
        ),
        child,
      ],
    );
  }
}

class _Dots extends CustomPainter {
  const _Dots(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (double y = 11; y < size.height; y += 22) {
      for (double x = 11; x < size.width; x += 22) {
        canvas.drawCircle(Offset(x, y), 1, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_Dots oldDelegate) => oldDelegate.color != color;
}

class _AppearanceDialog extends StatefulWidget {
  const _AppearanceDialog(this.model);
  final TransferModel model;

  @override
  State<_AppearanceDialog> createState() => _AppearanceDialogState();
}

class _AppearanceDialogState extends State<_AppearanceDialog> {
  late final _saved = widget.model.profile.appearance;
  late ThemeMode _mode = widget.model.profile.themeMode;
  late BackdropStyle _style = _saved.style;
  late final _accent = TextEditingController(text: _hex(_saved.accent));
  late final _background = TextEditingController(text: _hex(_saved.background));
  late double _intensity = _saved.intensity;
  String? _wallpaper;
  Uint8List? _photo;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _wallpaper = _saved.wallpaper;
  }

  @override
  void dispose() {
    _accent.dispose();
    _background.dispose();
    super.dispose();
  }

  Appearance get _preview => Appearance(
    accent: _parse(_accent.text) ?? defaultAccent,
    style: _style,
    background: _parse(_background.text),
    wallpaper: _wallpaper,
    intensity: _intensity,
  );

  Future<void> _pick() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final imported = await widget.model.platform.pickWallpaper();
      if (imported.files.isEmpty) return;
      if (imported.files.length != 1 ||
          imported.files.single.offer.size > _imageLimit) {
        throw const TransferException('请选择一张不超过 12 MiB 的图片');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in imported.files.single.openRead()) {
        if (builder.length + chunk.length > _imageLimit) {
          throw const TransferException('图片超过 12 MiB');
        }
        builder.add(chunk);
      }
      final photo = builder.takeBytes();
      final buffer = await ui.ImmutableBuffer.fromUint8List(photo);
      try {
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        try {
          if (descriptor.width * descriptor.height > 24 * 1024 * 1024) {
            throw const TransferException('请选择不超过约 2400 万像素的图片');
          }
        } finally {
          descriptor.dispose();
        }
      } finally {
        buffer.dispose();
      }
      if (mounted) {
        setState(() {
          _photo = photo;
          _style = BackdropStyle.photo;
        });
      }
    } on Exception catch (error) {
      if (mounted) {
        setState(
          () => _message = error is TransferException
              ? error.message
              : '无法读取所选图片，请选择有效的图片',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (_parse(_accent.text) == null ||
        (_background.text.trim().isNotEmpty &&
            _parse(_background.text) == null)) {
      setState(() => _message = '请输入六位十六进制颜色，例如 #166D83');
      return;
    }
    if (_style == BackdropStyle.photo && _wallpaper == null && _photo == null) {
      setState(() => _message = '请先选择一张背景图片');
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await widget.model.setAppearance(_preview, photo: _photo);
      await widget.model.setTheme(_mode);
      if (mounted) Navigator.pop(context);
    } on Exception {
      if (mounted) setState(() => _message = '无法保存外观设置，请检查本机存储');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 540;
    final wallpaper = _wallpaper == null
        ? null
        : widget.model.profile.wallpaper;
    return AlertDialog(
      insetPadding: compact
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 24)
          : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      contentPadding: EdgeInsets.fromLTRB(
        compact ? 16 : 24,
        16,
        compact ? 16 : 24,
        8,
      ),
      actionsPadding: EdgeInsets.fromLTRB(12, 8, compact ? 12 : 24, 12),
      title: const Text('外观与聊天背景'),
      scrollable: true,
      content: SizedBox(
        width: 455,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ConversationBackground(
                appearance: _preview,
                wallpaper: wallpaper,
                preview: _photo,
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Chip(
                      color: WidgetStatePropertyAll(
                        ColorScheme.fromSeed(
                          seedColor: Color(_preview.accent),
                          brightness: scheme.brightness,
                        ).primaryContainer,
                      ),
                      label: const Text('聊天背景预览'),
                    ),
                  ),
                ),
              ),
            ),
            DropdownButtonFormField<ThemeMode>(
              key: ValueKey(_mode),
              initialValue: _mode,
              decoration: const InputDecoration(labelText: '显示模式'),
              items: const [
                DropdownMenuItem(value: ThemeMode.system, child: Text('跟随系统')),
                DropdownMenuItem(value: ThemeMode.light, child: Text('浅色')),
                DropdownMenuItem(value: ThemeMode.dark, child: Text('深色')),
              ],
              onChanged: _busy
                  ? null
                  : (mode) {
                      if (mode != null) setState(() => _mode = mode);
                    },
            ),
            Wrap(
              spacing: 8,
              children: [
                for (final value in _accents)
                  ChoiceChip(
                    label: CircleAvatar(
                      radius: 8,
                      backgroundColor: Color(value),
                      child: _parse(_accent.text) == value
                          ? const Icon(
                              Icons.check_rounded,
                              size: 12,
                              color: Colors.white,
                            )
                          : null,
                    ),
                    tooltip: _hex(value),
                    selected: _parse(_accent.text) == value,
                    onSelected: _busy
                        ? null
                        : (_) => setState(() => _accent.text = _hex(value)),
                    showCheckmark: false,
                  ),
              ],
            ),
            _colorField(_accent, '主题主色', '#166D83'),
            Wrap(
              spacing: 7,
              children: [
                for (final (style, label) in const [
                  (BackdropStyle.plain, '纯色'),
                  (BackdropStyle.gradient, '渐变'),
                  (BackdropStyle.dots, '点纹'),
                  (BackdropStyle.photo, '照片'),
                ])
                  ChoiceChip(
                    label: Text(label),
                    selected: _style == style,
                    onSelected: _busy
                        ? null
                        : (_) => setState(() => _style = style),
                  ),
              ],
            ),
            _colorField(_background, '背景色', '留空使用主题默认色'),
            if (_style == BackdropStyle.photo)
              OutlinedButton.icon(
                onPressed: _busy ? null : _pick,
                icon: const Icon(Icons.photo_outlined),
                label: Text(
                  _photo != null || _wallpaper != null ? '更换背景图片' : '选择背景图片',
                ),
              ),
            if (_style != BackdropStyle.plain ||
                _preview.background != null) ...[
              Text('背景浓度 ${(_intensity * 100).round()}%'),
              Slider(
                value: _intensity,
                min: .12,
                max: .6,
                divisions: 12,
                label: '${(_intensity * 100).round()}%',
                semanticFormatterCallback: (value) =>
                    '背景浓度 ${(value * 100).round()}%',
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _intensity = value),
              ),
            ],
            if (_busy) const LinearProgressIndicator(),
            if (_message case final message?) Text(message),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : () => setState(() {
                  _mode = ThemeMode.system;
                  _style = BackdropStyle.plain;
                  _accent.text = _hex(defaultAccent);
                  _background.clear();
                  _photo = null;
                  _wallpaper = null;
                  _intensity = .35;
                  _message = null;
                }),
          child: const Text('恢复默认'),
        ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _busy ? null : _save, child: const Text('保存')),
      ],
    );
  }

  Widget _colorField(
    TextEditingController controller,
    String label,
    String hint,
  ) => TextField(
    controller: controller,
    enabled: !_busy,
    maxLength: 7,
    inputFormatters: [
      FilteringTextInputFormatter.allow(RegExp('[#A-Fa-f0-9]')),
    ],
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      counterText: '',
    ),
    onChanged: (_) => setState(() {}),
  );
}

String _hex(int? value) => value == null
    ? ''
    : '#${(value & 0xffffff).toRadixString(16).padLeft(6, '0').toUpperCase()}';

int? _parse(String raw) {
  final value = raw.trim().replaceFirst(RegExp(r'^#'), '');
  return value.length != 6
      ? null
      : switch (int.tryParse(value, radix: 16)) {
          final int rgb => 0xff000000 | rgb,
          _ => null,
        };
}
