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

/// Service managing saved login profiles on the local device.
/// Maximum limit: 5 profiles. A user cannot add a 6th profile without deleting an existing one.
class SavedProfilesService {
  static const int maxProfiles = 5;
  static const String _key = 'saved_login_profiles_v1';

  /// Loads all saved profiles sorted by most recent login first.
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

        // Sort descending by last login timestamp
        list.sort((a, b) => b.lastLogin.compareTo(a.lastLogin));
        return list;
      }
    } catch (e) {
      debugPrint('Error loading saved profiles: $e');
    }
    return [];
  }

  /// Checks if a new profile can be added (returns false if 5 profiles already exist).
  static Future<bool> canAddNewProfile(String email) async {
    final normalizedEmail = email.trim().toLowerCase();
    final profiles = await getProfiles();
    final exists = profiles.any((p) => p.email == normalizedEmail);
    if (exists) return true; // Updating an existing profile is always allowed
    return profiles.length < maxProfiles;
  }

  /// Returns how many profile slots are still available out of 5.
  static Future<int> getRemainingSlots() async {
    final profiles = await getProfiles();
    return (maxProfiles - profiles.length).clamp(0, maxProfiles);
  }

  /// Saves or updates a profile.
  /// Returns `true` if saved successfully.
  /// Returns `false` if the device already has 5 profiles and this is a new 6th email.
  static Future<bool> saveProfile({
    required String email,
    required String name,
  }) async {
    try {
      final normalizedEmail = email.trim().toLowerCase();
      if (normalizedEmail.isEmpty) return false;

      final prefs = await SharedPreferences.getInstance();
      final profiles = await getProfiles();

      final existingIndex =
          profiles.indexWhere((p) => p.email == normalizedEmail);

      String displayName = name.trim();
      if (displayName.isEmpty || displayName.contains('@')) {
        final part = normalizedEmail.split('@')[0];
        displayName = part.isNotEmpty
            ? part[0].toUpperCase() + part.substring(1).toLowerCase()
            : 'User';
      }

      if (existingIndex != -1) {
        // Update existing profile and bring to front
        profiles.removeAt(existingIndex);
        profiles.insert(
          0,
          SavedProfile(
            email: normalizedEmail,
            name: displayName,
            lastLogin: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      } else {
        // Enforce strict limit of 5 profiles
        if (profiles.length >= maxProfiles) {
          debugPrint('Cannot save profile: Maximum limit of $maxProfiles profiles reached.');
          return false;
        }

        profiles.insert(
          0,
          SavedProfile(
            email: normalizedEmail,
            name: displayName,
            lastLogin: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }

      final encoded = jsonEncode(profiles.map((p) => p.toJson()).toList());
      await prefs.setString(_key, encoded);
      return true;
    } catch (e) {
      debugPrint('Error saving profile: $e');
      return false;
    }
  }

  /// Deletes a saved profile from this device, freeing up a slot.
  static Future<bool> removeProfile(String email) async {
    try {
      final normalizedEmail = email.trim().toLowerCase();
      final prefs = await SharedPreferences.getInstance();
      final profiles = await getProfiles();

      profiles.removeWhere((p) => p.email == normalizedEmail);

      final encoded = jsonEncode(profiles.map((p) => p.toJson()).toList());
      await prefs.setString(_key, encoded);
      return true;
    } catch (e) {
      debugPrint('Error removing profile: $e');
      return false;
    }
  }

  /// Updates the display name of an existing profile (e.g. when profile is edited in dashboard).
  static Future<void> updateProfileName(String email, String newName) async {
    if (newName.trim().isEmpty) return;
    try {
      final normalizedEmail = email.trim().toLowerCase();
      final prefs = await SharedPreferences.getInstance();
      final profiles = await getProfiles();

      final idx = profiles.indexWhere((p) => p.email == normalizedEmail);
      if (idx != -1) {
        profiles[idx] = SavedProfile(
          email: normalizedEmail,
          name: newName.trim(),
          lastLogin: profiles[idx].lastLogin,
        );
        final encoded = jsonEncode(profiles.map((p) => p.toJson()).toList());
        await prefs.setString(_key, encoded);
      }
    } catch (e) {
      debugPrint('Error updating profile name: $e');
    }
  }
}
