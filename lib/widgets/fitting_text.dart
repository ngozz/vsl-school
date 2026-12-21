import 'package:flutter/material.dart';

/// Text that picks the largest font size that still fits [maxLines].
///
/// It starts at [maxFontSize] and shrinks down to [minFontSize] in 0.5pt
/// steps. If the text still does not fit at [minFontSize], it is rendered at
/// that size with [overflow] applied, so a pathological title degrades
/// gracefully instead of overflowing its card.
///
/// Measurement uses the current [MediaQuery.textScalerOf], so the result stays
/// correct when the user changes the system text size or rotates the device.
/// It also measures the style [Text] actually renders: [style] merged over
/// the ambient [DefaultTextStyle], bold when [MediaQuery.boldTextOf] is on.
class FittingText extends StatefulWidget {
  final String text;
  final TextStyle? style;
  final int maxLines;
  final double minFontSize;
  final double maxFontSize;
  final TextAlign? textAlign;
  final TextOverflow overflow;

  const FittingText(
    this.text, {
    super.key,
    this.style,
    this.maxLines = 3,
    this.minFontSize = 12,
    this.maxFontSize = 15,
    this.textAlign,
    this.overflow = TextOverflow.ellipsis,
  });

  @override
  State<FittingText> createState() => _FittingTextState();
}

class _FittingTextState extends State<FittingText> {
  String? _lastText;
  TextStyle? _lastStyle;
  bool? _lastBold;
  double? _lastWidth;
  double? _lastScale;
  double? _lastSize;

  double _fit({
    required String text,
    required TextStyle style,
    required bool bold,
    required double width,
    required TextScaler scaler,
  }) {
    // Cheap cache: the list rebuilds when downloads land or updates change,
    // and re-measuring every visible title would be wasted work.
    final scaleKey = scaler.scale(widget.maxFontSize);
    final cached = _lastSize;
    if (cached != null &&
        _lastText == text &&
        _lastStyle == style &&
        _lastBold == bold &&
        _lastWidth == width &&
        _lastScale == scaleKey) {
      return cached;
    }

    bool fits(double size) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style.copyWith(fontSize: size)),
        maxLines: widget.maxLines,
        textAlign: widget.textAlign ?? TextAlign.start,
        textDirection: Directionality.of(context),
        textScaler: scaler,
        locale: Localizations.maybeLocaleOf(context),
      )..layout(maxWidth: width);
      final ok = !painter.didExceedMaxLines;
      painter.dispose();
      return ok;
    }

    double size;
    if (fits(widget.maxFontSize)) {
      size = widget.maxFontSize;
    } else if (!fits(widget.minFontSize)) {
      size = widget.minFontSize;
    } else {
      var low = widget.minFontSize;
      var high = widget.maxFontSize;
      for (var i = 0; i < 6; i++) {
        final mid = (low + high) / 2;
        if (fits(mid)) {
          low = mid;
        } else {
          high = mid;
        }
      }
      // Snap down to a half point so neighbouring cards do not show
      // imperceptibly different sizes.
      size = (low * 2).floorToDouble() / 2;
    }

    _lastText = text;
    _lastStyle = style;
    _lastBold = bold;
    _lastWidth = width;
    _lastScale = scaleKey;
    _lastSize = size;
    return size;
  }

  @override
  Widget build(BuildContext context) {
    final ambient = DefaultTextStyle.of(context).style;
    final style = widget.style ?? ambient.copyWith(fontSize: widget.maxFontSize);
    // What Text will render: the same merge and bold override it applies.
    final bold = MediaQuery.boldTextOf(context);
    var effective = ambient.merge(style);
    if (bold) {
      effective = effective.merge(const TextStyle(fontWeight: FontWeight.bold));
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final size = width.isFinite
            ? _fit(
                text: widget.text,
                style: effective,
                bold: bold,
                width: width,
                scaler: MediaQuery.textScalerOf(context),
              )
            : widget.maxFontSize;

        return Text(
          widget.text,
          maxLines: widget.maxLines,
          overflow: widget.overflow,
          textAlign: widget.textAlign,
          style: style.copyWith(fontSize: size),
        );
      },
    );
  }
}
