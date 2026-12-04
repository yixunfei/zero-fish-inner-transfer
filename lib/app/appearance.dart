import 'dart:convert';

const defaultAccent = 0xff166d83;

enum BackdropStyle { plain, gradient, dots, photo }

final wallpaperNamePattern = RegExp(r'^wallpaper-[0-9a-f]{32}\.image$');

class Appearance {
  const Appearance({
    this.accent = defaultAccent,
    this.style = BackdropStyle.plain,
    this.background,
    this.wallpaper,
    this.intensity = .35,
  });

  final int accent;
  final BackdropStyle style;
  final int? background;
  final String? wallpaper;
  final double intensity;

  static Appearance parse(String? stored) {
    if (stored == null) return const Appearance();
    try {
      final fields = jsonDecode(stored);
      if (fields is! Map<String, Object?>) return const Appearance();
      final opacity = fields['intensity'];
      return Appearance(
        accent: _color(fields['accent']) ?? defaultAccent,
        background: _color(fields['background']),
        style:
            BackdropStyle.values
                .where((style) => style.name == fields['style'])
                .firstOrNull ??
            BackdropStyle.plain,
        wallpaper: switch (fields['wallpaper']) {
          final String name when wallpaperNamePattern.hasMatch(name) => name,
          _ => null,
        },
        intensity: opacity is num && opacity.isFinite
            ? opacity.toDouble().clamp(.12, .6)
            : .35,
      );
    } on FormatException {
      return const Appearance();
    }
  }

  String encode() => jsonEncode({
    'accent': accent,
    'style': style.name,
    'background': ?background,
    'wallpaper': ?wallpaper,
    'intensity': intensity,
  });

  Appearance withWallpaper(String name) => Appearance(
    accent: accent,
    style: style,
    background: background,
    wallpaper: name,
    intensity: intensity,
  );
}

int? _color(Object? value) =>
    value is int && value >= 0xff000000 && value <= 0xffffffff ? value : null;
