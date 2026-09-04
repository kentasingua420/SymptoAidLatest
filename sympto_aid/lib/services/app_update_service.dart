import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:open_file/open_file.dart';
import 'package:path_provider/path_provider.dart';
import '../constants.dart';

class AppUpdateService {
  static bool _isChecking = false;
  static bool _hasPromptedThisSession = false;

  /// Notifier storing details of an available update for UI components (e.g. Dashboard banner).
  static final ValueNotifier<Map<String, dynamic>?> availableUpdateNotifier =
      ValueNotifier<Map<String, dynamic>?>(null);

  /// Check server for available updates.
  /// Set [silent] = true for background checks on app launch.
  /// Set [silent] = false when user taps "Check for Updates" manually.
  static Future<void> checkForUpdate(
    BuildContext context, {
    bool silent = true,
  }) async {
    if (_isChecking) return;

    _isChecking = true;

    try {
      final res = await http
          .get(Uri.parse('$backendUrl/api/app-version'))
          .timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final int serverVersionCode = data['version_code'] ?? 0;
        final String serverVersionName = data['version_name'] ?? '1.0.0';
        final String downloadPath = data['download_url'] ?? '/download/app';
        final bool forceUpdate = data['force_update'] ?? false;
        final String releaseNotes =
            data['release_notes'] ?? 'General performance and security improvements.';

        if (serverVersionCode > currentAppVersionCode) {
          final updateMap = {
            'version_name': serverVersionName,
            'version_code': serverVersionCode,
            'download_path': downloadPath,
            'release_notes': releaseNotes,
            'force_update': forceUpdate,
          };
          availableUpdateNotifier.value = updateMap;

          // Only show popup modal if not yet shown this session, or if manually triggered
          if (!silent || !_hasPromptedThisSession) {
            _hasPromptedThisSession = true;
            if (context.mounted) {
              _showUpdateDialog(
                context,
                versionName: serverVersionName,
                versionCode: serverVersionCode,
                downloadPath: downloadPath,
                releaseNotes: releaseNotes,
                forceUpdate: forceUpdate,
              );
            }
          }
        } else {
          availableUpdateNotifier.value = null;
          if (!silent && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'You are using the latest version (v$currentAppVersionName)!',
                ),
                backgroundColor: const Color(0xFF0052CC),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        }
      } else {
        if (!silent && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not check for updates. Please try again later.'),
              backgroundColor: Colors.grey,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    } catch (e) {
      if (!silent && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Server unreachable. Could not check for updates.'),
            backgroundColor: Colors.grey,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      _isChecking = false;
    }
  }

  /// Open the update dialog for the currently available update.
  static void promptAvailableUpdate(BuildContext context) {
    final info = availableUpdateNotifier.value;
    if (info == null) return;
    _showUpdateDialog(
      context,
      versionName: info['version_name'] ?? '',
      versionCode: info['version_code'] ?? 0,
      downloadPath: info['download_path'] ?? '/download/app',
      releaseNotes: info['release_notes'] ?? '',
      forceUpdate: info['force_update'] ?? false,
    );
  }

  /// Show the Update Dialog
  static void _showUpdateDialog(
    BuildContext context, {
    required String versionName,
    required int versionCode,
    required String downloadPath,
    required String releaseNotes,
    required bool forceUpdate,
  }) {
    showDialog(
      context: context,
      barrierDismissible: !forceUpdate,
      builder: (dialogContext) => PopScope(
        canPop: !forceUpdate,
        child: AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          contentPadding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFEBF5FF),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.system_update_rounded,
                  color: Color(0xFF0052CC),
                  size: 28,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Update Available!',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF0A2540),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'v$versionName (Build $versionCode)',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.blue.shade700,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'A new version of SymptoAid is ready to install. Update now for the latest fixes and improvements.',
                style: TextStyle(fontSize: 13.5, color: Colors.black87, height: 1.4),
              ),
              const SizedBox(height: 14),
              const Text(
                "What's New:",
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF0A2540),
                ),
              ),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Text(
                  releaseNotes,
                  style: const TextStyle(fontSize: 12.5, color: Color(0xFF475569), height: 1.35),
                ),
              ),
            ],
          ),
          actions: [
            if (!forceUpdate)
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Later', style: TextStyle(color: Colors.grey)),
              ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0052CC),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              ),
              onPressed: () {
                Navigator.pop(dialogContext);
                _startDownloadAndInstall(context, downloadPath: downloadPath);
              },
              child: const Text('Update Now', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  /// Download the APK with a live progress dialog, then open the installer.
  static void _startDownloadAndInstall(
    BuildContext context, {
    required String downloadPath,
  }) {
    final ValueNotifier<double> progressNotifier = ValueNotifier<double>(0.0);
    final ValueNotifier<String> statusNotifier = ValueNotifier<String>('Starting download...');
    bool isCancelled = false;
    http.Client? client;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (progressContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_download_rounded, color: Color(0xFF0052CC), size: 40),
              const SizedBox(height: 16),
              const Text(
                'Downloading Update',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
              ),
              const SizedBox(height: 8),
              ValueListenableBuilder<String>(
                valueListenable: statusNotifier,
                builder: (context, status, child) => Text(
                  status,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13, color: Colors.grey),
                ),
              ),
              const SizedBox(height: 18),
              ValueListenableBuilder<double>(
                valueListenable: progressNotifier,
                builder: (context, progress, child) => Column(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: LinearProgressIndicator(
                        value: progress > 0 ? progress : null,
                        minHeight: 10,
                        backgroundColor: const Color(0xFFE2E8F0),
                        valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF0052CC)),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      progress > 0 ? '${(progress * 100).toStringAsFixed(0)}%' : 'Connecting...',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0052CC)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () {
                  isCancelled = true;
                  client?.close();
                  Navigator.pop(progressContext);
                },
                child: const Text('Cancel', style: TextStyle(color: Colors.red)),
              ),
            ],
          ),
        ),
      ),
    );

    // Execute download asynchronously
    () async {
      try {
        client = http.Client();
        final downloadUrl = downloadPath.startsWith('http')
            ? downloadPath
            : '$backendUrl$downloadPath';

        final request = http.Request('GET', Uri.parse(downloadUrl));
        final response = await client!.send(request);

        if (response.statusCode != 200) {
          throw Exception('Server returned status ${response.statusCode}');
        }

        final contentLength = response.contentLength ?? 0;
        final tempDir = await getTemporaryDirectory();
        final filePath = '${tempDir.path}/SymptoAid_update.apk';
        final file = File(filePath);
        if (await file.exists()) {
          await file.delete();
        }

        final sink = file.openWrite();
        int downloadedBytes = 0;

        await for (final chunk in response.stream) {
          if (isCancelled) {
            await sink.close();
            if (await file.exists()) await file.delete();
            return;
          }
          sink.add(chunk);
          downloadedBytes += chunk.length;

          if (contentLength > 0) {
            final double p = downloadedBytes / contentLength;
            progressNotifier.value = p.clamp(0.0, 1.0);
            final downloadedMb = (downloadedBytes / (1024 * 1024)).toStringAsFixed(1);
            final totalMb = (contentLength / (1024 * 1024)).toStringAsFixed(1);
            statusNotifier.value = '$downloadedMb MB of $totalMb MB';
          } else {
            final downloadedMb = (downloadedBytes / (1024 * 1024)).toStringAsFixed(1);
            statusNotifier.value = '$downloadedMb MB downloaded';
          }
        }

        await sink.close();

        if (context.mounted && !isCancelled) {
          Navigator.pop(context); // Close download dialog
        }

        if (isCancelled) return;

        // Trigger Android package installer
        final openResult = await OpenFile.open(
          filePath,
          type: 'application/vnd.android.package-archive',
        );

        if (openResult.type != ResultType.done) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Could not open installer: ${openResult.message}'),
                backgroundColor: Colors.red,
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        }
      } catch (e) {
        if (context.mounted && !isCancelled) {
          Navigator.pop(context); // Close download dialog
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Download failed: $e'),
              backgroundColor: Colors.red,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      } finally {
        client?.close();
      }
    }();
  }
}
