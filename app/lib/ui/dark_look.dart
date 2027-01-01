import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _inversion = ColorFilter.matrix([
  ...[-1, 0, 0, 0, 255],
  ...[0, -1, 0, 0, 255],
  ...[0, 0, -1, 0, 255],
  ...[0, 0, 0, 1, 0],
]);

/// An AMOLED display keeps black pixels off.
class DarkLook extends StatelessWidget {
  const DarkLook({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.platformBrightnessOf(context) == Brightness.light) {
      return child;
    }
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light.copyWith(
        statusBarColor: const Color(0xFF000000),
        systemNavigationBarDividerColor: const Color(0xFF000000),
      ),
      child: ColorFiltered(
        colorFilter: _inversion,
        child: MediaQuery(
          // Image then undoes the filter.
          data: MediaQuery.of(context).copyWith(invertColors: true),
          child: child,
        ),
      ),
    );
  }
}
