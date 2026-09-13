import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;
import '../screens/health_progress_screen.dart';

class NotificationService {
  static final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();

  /// Global navigator key to navigate directly when notification is tapped
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  static const String channelId = 'sympto_pill_timer';
  static const String channelName = 'Medication & Recovery Reminders';
  static const String channelDesc =
      'Alerts you with sound when your safe medication interval has finished.';

  static final NotificationDetails _notificationDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      channelId,
      channelName,
      channelDescription: channelDesc,
      importance: Importance.max,
      priority: Priority.high,
      playSound: true,
      enableVibration: true,
      vibrationPattern: Int64List.fromList([0, 500, 250, 500, 250, 500]),
      styleInformation: const BigTextStyleInformation(''),
      icon: '@mipmap/ic_launcher',
    ),
    iOS: const DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    ),
  );

  /// Initialize notification plugin, timezone database, and tap listener
  static Future<void> initialize() async {
    tz.initializeTimeZones();

    const androidSettings =
        AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );

    await _notificationsPlugin.initialize(
      initSettings,
      onDidReceiveNotificationResponse: _onNotificationTapped,
    );
  }

  /// Request notification and exact alarm permissions (Android 13+)
  static Future<bool> requestPermissions() async {
    final android = _notificationsPlugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android != null) {
      final notifGranted = await android.requestNotificationsPermission();
      try {
        await android.requestExactAlarmsPermission();
      } catch (_) {}
      return notifGranted ?? false;
    }

    final ios = _notificationsPlugin.resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin>();
    if (ios != null) {
      final granted = await ios.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted ?? false;
    }

    return true;
  }

  /// Handles notification tap, routing user directly to Health Track
  static void _onNotificationTapped(NotificationResponse response) {
    if (response.payload == 'health_track') {
      navigatorKey.currentState?.push(
        MaterialPageRoute(builder: (_) => const HealthProgressScreen()),
      );
    }
  }

  /// Schedules background exact alarm when a dose interval finishes
  static Future<void> scheduleDoseReminder({
    required int id,
    required String drugName,
    required int doseNumber,
    required DateTime scheduledTime,
  }) async {
    try {
      final tzTime = tz.TZDateTime.from(scheduledTime, tz.local);
      final now = tz.TZDateTime.now(tz.local);

      if (tzTime.isBefore(now)) return;

      await _notificationsPlugin.zonedSchedule(
        id,
        '🔔 Time for Dose #$doseNumber Check-In!',
        'It has been 4 hours since your last dose of $drugName. Tap to check how you are feeling.',
        tzTime,
        _notificationDetails,
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
        payload: 'health_track',
      );
    } catch (e) {
      debugPrint('Error scheduling dose reminder: $e');
    }
  }

  /// Cancels scheduled reminder if dose/tracker is dismissed or resolved
  static Future<void> cancelDoseReminder(int id) async {
    try {
      await _notificationsPlugin.cancel(id);
    } catch (e) {
      debugPrint('Error canceling dose reminder: $e');
    }
  }
}
