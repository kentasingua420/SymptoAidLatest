import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Represents a user profile remembered on this device for Quick Profile Login.
class SavedProfile {
  final String email;
  final String name;
  final int lastLogin;

  SavedProfile({
    required this.email,
    required this.name,
    required this.lastLogin,
  });

  Map<String, dynamic> toJson() => {
        'email': email.trim().toLowerCase(),
        'name': name.trim(),
        'last_login': lastLogin,
      };

  factory SavedProfile.fromJson(Map<String, dynamic> json) {
    return SavedProfile(
      email: (json['email'] ?? '').toString().trim().toLowerCase(),
      name: (json['name'] ?? '').toString().trim(),
      lastLogin: (json['last_login'] is num)
          ? (json['last_login'] as num).toInt()
          : DateTime.now().millisecondsSinceEpoch,
    );
  }
}

/// Service managing the single last logged-in account on the local device for Quick Login.
class SavedProfilesService {
  static const int maxProfiles = 1;
  static const String _key = 'saved_login_profiles_v1';

  /// Loads the saved profile (only the single last logged-in account).
  static Future<List<SavedProfile>> getProfiles() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.trim().isEmpty) return [];

      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final list = decoded
            .map((item) => SavedProfile.fromJson(Map<String, dynamic>.from(item)))
            .where((p) => p.email.isNotEmpty)
            .toList();

        if (list.isNotEmpty) {
          list.sort((a, b) => b.lastLogin.compareTo(a.lastLogin));
          return [list.first]; // Strictly only 1 profile: the last logged-in account
        }
      }
    } catch (e) {
      debugPrint('Error loading saved profile: $e');
    }
    return [];
  }

  /// Always returns true because logging in as another user replaces the remembered account.
  static Future<bool> canAddNewProfile(String email) async => true;

  /// Returns 0 if an account is remembered, or 1 if none.
  static Future<int> getRemainingSlots() async {
    final profiles = await getProfiles();
    return profiles.isEmpty ? 1 : 0;
  }

  /// Saves the last logged-in account (replaces any previous account).
  static Future<bool> saveProfile({
    required String email,
    required String name,
  }) async {
    try {
      final normalizedEmail = email.trim().toLowerCase();
      if (normalizedEmail.isEmpty) return false;

      final prefs = await SharedPreferences.getInstance();

      String displayName = name.trim();
      if (displayName.isEmpty || displayName.contains('@')) {
        final part = normalizedEmail.split('@')[0];
        displayName = part.isNotEmpty
            ? part[0].toUpperCase() + part.substring(1).toLowerCase()
            : 'User';
      }

      final singleProfile = SavedProfile(
        email: normalizedEmail,
        name: displayName,
        lastLogin: DateTime.now().millisecondsSinceEpoch,
      );

      final encoded = jsonEncode([singleProfile.toJson()]);
      await prefs.setString(_key, encoded);
      return true;
    } catch (e) {
      debugPrint('Error saving profile: $e');
      return false;
    }
  }

  /// Deletes the saved profile from this device.
  static Future<bool> removeProfile(String email) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
      return true;
    } catch (e) {
      debugPrint('Error removing profile: $e');
      return false;
    }
  }

  /// Updates the display name of the remembered profile.
  static Future<void> updateProfileName(String email, String newName) async {
    if (newName.trim().isEmpty) return;
    try {
      final normalizedEmail = email.trim().toLowerCase();
      final prefs = await SharedPreferences.getInstance();
      final profiles = await getProfiles();

      if (profiles.isNotEmpty && profiles.first.email == normalizedEmail) {
        final updated = SavedProfile(
          email: normalizedEmail,
          name: newName.trim(),
          lastLogin: profiles.first.lastLogin,
        );
        await prefs.setString(_key, jsonEncode([updated.toJson()]));
      }
    } catch (e) {
      debugPrint('Error updating profile name: $e');
    }
  }
}
