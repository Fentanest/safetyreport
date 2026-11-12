import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/theme/sr_colors.dart';

void main() {
  for (final brightness in Brightness.values) {
    test(
      '${brightness.name} tappable off switches have a clear thumb and border',
      () {
        final theme = AppTheme.build(brightness);
        final off = theme.switchTheme.thumbColor!.resolve({})!;
        final border = theme.switchTheme.trackOutlineColor!.resolve({})!;
        expect(
          contrastRatio(off, theme.colorScheme.surfaceContainerHighest),
          greaterThanOrEqualTo(3),
        );
        expect(
          contrastRatio(border, theme.colorScheme.surfaceContainerHighest),
          greaterThanOrEqualTo(3),
        );
        expect(
          theme.switchTheme.thumbColor!.resolve({WidgetState.disabled}),
          isNull,
        );
        expect(
          theme.switchTheme.thumbColor!.resolve({WidgetState.selected}),
          isNull,
        );
        expect(
          theme.switchTheme.trackOutlineColor!.resolve({WidgetState.disabled}),
          isNot(border),
        );
      },
    );
  }
}
