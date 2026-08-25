import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

/// A reusable avatar widget that displays the user's Gravatar profile picture
/// if one exists for their email, otherwise falls back to showing initials.
class UserAvatar extends StatelessWidget {
  /// The user's email address (used to fetch Gravatar).
  final String? email;

  /// The user's display name (used to generate initials as fallback).
  final String? name;

  /// The radius of the circle avatar.
  final double radius;

  /// Background color for the initials fallback.
  final Color backgroundColor;

  /// Text color for the initials.
  final Color foregroundColor;

  /// Font size for the initials text.
  final double? fontSize;

  /// Font weight for the initials text.
  final FontWeight fontWeight;

  const UserAvatar({
    super.key,
    this.email,
    this.name,
    this.radius = 26,
    this.backgroundColor = const Color(0xFFBBDEFB), // Colors.blue.shade100
    this.foregroundColor = const Color(0xFF1565C0), // Colors.blue.shade700
    this.fontSize,
    this.fontWeight = FontWeight.w800,
  });

  /// Generate the Gravatar URL from an email address.
  /// Uses a 404 default so we can detect missing avatars.
  String? _gravatarUrl() {
    final trimmed = email?.trim().toLowerCase();
    if (trimmed == null || trimmed.isEmpty || !trimmed.contains('@')) {
      return null;
    }
    final hash = md5.convert(utf8.encode(trimmed)).toString();
    final size = (radius * 4).toInt(); // 2x for high-DPI
    return 'https://www.gravatar.com/avatar/$hash?s=$size&d=404';
  }

  /// Generate initials from the user's name or email.
  String _initials() {
    // Try name first
    final trimmedName = name?.trim() ?? '';
    if (trimmedName.isNotEmpty && trimmedName.toLowerCase() != 'patient') {
      final parts = trimmedName.split(RegExp(r'\s+'));
      if (parts.length >= 2) {
        return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
      }
      return parts[0][0].toUpperCase();
    }

    // Fall back to email
    final trimmedEmail = email?.trim().toLowerCase() ?? '';
    if (trimmedEmail.isNotEmpty && trimmedEmail.contains('@')) {
      final localPart = trimmedEmail.split('@')[0];
      if (localPart.length >= 2) {
        return localPart.substring(0, 2).toUpperCase();
      }
      if (localPart.isNotEmpty) {
        return localPart[0].toUpperCase();
      }
    }

    return '';
  }

  @override
  Widget build(BuildContext context) {
    final gravatarUrl = _gravatarUrl();
    final initials = _initials();
    final effectiveFontSize = fontSize ?? (radius * 0.85);

    // Fallback widget: initials or generic icon
    Widget fallbackChild = initials.isEmpty
        ? Icon(Icons.person, color: foregroundColor, size: radius * 1.08)
        : Text(
            initials,
            style: TextStyle(
              color: foregroundColor,
              fontSize: effectiveFontSize,
              fontWeight: fontWeight,
            ),
          );

    if (gravatarUrl != null) {
      return CircleAvatar(
        radius: radius,
        backgroundColor: backgroundColor,
        backgroundImage: NetworkImage(gravatarUrl),
        onBackgroundImageError: (_, __) {
          // Gravatar returned 404 — no profile picture exists.
          // The fallback child will be shown automatically.
        },
        child: ClipOval(
          child: SizedBox(
            width: radius * 2,
            height: radius * 2,
            child: Image.network(
              gravatarUrl,
              fit: BoxFit.cover,
              errorBuilder: (context, error, stackTrace) {
                // Show initials when image fails to load
                return Center(child: fallbackChild);
              },
            ),
          ),
        ),
      );
    }

    // No email → just show initials
    return CircleAvatar(
      radius: radius,
      backgroundColor: backgroundColor,
      child: fallbackChild,
    );
  }
}
