import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets ||
        input.config.code.targetOS != OS.windows) {
      return;
    }
    await CBuilder.library(
      name: 'zero_receive_windows',
      assetName: 'core/windows_receive_io.dart',
      sources: ['windows/receive_io.c'],
    ).run(input: input, output: output);
  });
}
