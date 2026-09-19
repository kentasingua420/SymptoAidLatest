import 'package:flutter/material.dart';

// ---------------------------------------------------------------------------
// SymptoAid Universal Responsive Engine
// ---------------------------------------------------------------------------

/// Helper utility for detecting screen breakpoints and adapting layout rules.
class Responsive {
  /// Breakpoint definitions (in logical pixels / dp)
  static const double compactBreakpoint = 360.0;
  static const double tabletBreakpoint = 600.0;
  static const double desktopBreakpoint = 1024.0;

  /// Returns true for compact/budget phones (width < 360dp, e.g. iPhone SE, Galaxy A03)
  static bool isCompact(BuildContext context) {
    return MediaQuery.of(context).size.width < compactBreakpoint;
  }

  /// Returns true for standard phones (360dp <= width < 600dp)
  static bool isMobile(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    return width >= compactBreakpoint && width < tabletBreakpoint;
  }

  /// Returns true for tablets and wide screens (width >= 600dp, e.g. iPad, Galaxy Tab)
  static bool isTablet(BuildContext context) {
    return MediaQuery.of(context).size.width >= tabletBreakpoint;
  }

  /// Screen width in logical pixels
  static double screenWidth(BuildContext context) {
    return MediaQuery.of(context).size.width;
  }

  /// Screen height in logical pixels
  static double screenHeight(BuildContext context) {
    return MediaQuery.of(context).size.height;
  }

  /// Adaptive horizontal padding for screen content
  static double horizontalPadding(BuildContext context) {
    if (isCompact(context)) return 14.0;
    if (isTablet(context)) return 32.0;
    return 20.0;
  }

  /// Value selector based on device form factor
  static T value<T>(
    BuildContext context, {
    required T mobile,
    T? compact,
    T? tablet,
  }) {
    if (isCompact(context) && compact != null) {
      return compact;
    }
    if (isTablet(context) && tablet != null) {
      return tablet;
    }
    return mobile;
  }
}

/// A container that centers its child and constrains its maximum width on tablets
/// and large screens. On mobile phones, it expands to full screen width.
class ResponsiveCenter extends StatelessWidget {
  final Widget child;
  final double maxWidth;
  final EdgeInsetsGeometry? padding;
  final double? heightFactor;

  const ResponsiveCenter({
    super.key,
    required this.child,
    this.maxWidth = 700.0,
    this.padding,
    this.heightFactor,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      heightFactor: heightFactor,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: padding != null ? Padding(padding: padding!, child: child) : child,
      ),
    );
  }
}
