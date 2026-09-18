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

  static const String channelId = 'sympto_pill_chime_v4';
  static const String channelName = 'Medication & Recovery Reminders';
  static const String channelDesc =
      'High-priority medical alarm that rings when your recovery interval completes.';

  static final NotificationDetails _notificationDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      channelId,
      channelName,
      channelDescription: channelDesc,
      importance: Importance.max,
      priority: Priority.max,
      playSound: true,
      sound: const RawResourceAndroidNotificationSound('pill_alarm'),
      enableVibration: true,
      channelShowBadge: true,
      category: AndroidNotificationCategory.alarm,
      audioAttributesUsage: AudioAttributesUsage.alarm,
      ticker: 'Medication dose reminder',
      vibrationPattern: Int64List.fromList([0, 600, 300, 600, 300, 600]),
      styleInformation: const BigTextStyleInformation(''),
      icon: '@mipmap/ic_launcher',
    ),
    iOS: const DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      sound: 'pill_alarm.mp3',
    ),
  );

  /// Initialize notification plugin, timezone database, and tap listener
  static Future<void> initialize() async {
    tz.initializeTimeZones();

    // Auto-detect and match local device timezone offset
    try {
      final offsetMs = DateTime.now().timeZoneOffset.inMilliseconds;
      tz.Location? matched;
      // Default to Asia/Manila for UTC+8
      if (offsetMs == 8 * 3600 * 1000) {
        matched = tz.timeZoneDatabase.locations['Asia/Manila'];
      }
      if (matched == null) {
        for (final loc in tz.timeZoneDatabase.locations.values) {
          if (loc.currentTimeZone.offset == offsetMs) {
            matched = loc;
            break;
          }
        }
      }
      if (matched != null) {
        tz.setLocalLocation(matched);
        debugPrint('NotificationService local timezone set to: ${matched.name}');
      }
    } catch (e) {
      debugPrint('Error setting timezone location: $e');
    }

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

  /// Schedules background reminders:
  /// 1. ID 8887 at 5-minutes remaining warning.
  /// 2. ID 8888 at completion time (ready for next dose / check-in).
  static Future<void> scheduleBothDoseReminders({
    required String drugName,
    required int doseNumber,
    required DateTime scheduledTime,
  }) async {
    final now = DateTime.now();

    // 1. 5-Minute Warning (ID 8887)
    final fiveMinBefore = scheduledTime.subtract(const Duration(minutes: 5));
    if (fiveMinBefore.isAfter(now)) {
      await _scheduleSingle(
        id: 8887,
        title: '⏰ 5 Minutes Left — $drugName',
        body: 'Almost done! 5 minutes remaining on your 4-hour recovery interval. Prepare for your Dose #$doseNumber check-in.',
        targetTime: fiveMinBefore,
      );
    }

    // 2. Final Completion Check-In (ID 8888)
    if (scheduledTime.isAfter(now)) {
      await _scheduleSingle(
        id: 8888,
        title: '🔔 Time for Dose #$doseNumber Check-In!',
        body: 'Safe 4-hour interval for $drugName has finished. Tap to log your recovery check-in.',
        targetTime: scheduledTime,
      );
    }
  }

  static Future<void> _scheduleSingle({
    required int id,
    required String title,
    required String body,
    required DateTime targetTime,
  }) async {
    try {
      final duration = targetTime.difference(DateTime.now());
      if (duration.isNegative || duration.inSeconds < 2) return;

      // Calculate relative TZ time from current device local instant
      final tzTime = tz.TZDateTime.now(tz.local).add(duration);

      try {
        // Mode 1: alarmClock (highest priority in Android - wakes device in Doze mode)
        await _notificationsPlugin.zonedSchedule(
          id,
          title,
          body,
          tzTime,
          _notificationDetails,
          androidScheduleMode: AndroidScheduleMode.alarmClock,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          payload: 'health_track',
        );
      } catch (e) {
        debugPrint('alarmClock mode failed, falling back to exactAllowWhileIdle: $e');
        try {
          await _notificationsPlugin.zonedSchedule(
            id,
            title,
            body,
            tzTime,
            _notificationDetails,
            androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
            uiLocalNotificationDateInterpretation:
                UILocalNotificationDateInterpretation.absoluteTime,
            payload: 'health_track',
          );
        } catch (e2) {
          debugPrint('exactAllowWhileIdle failed, falling back to inexact: $e2');
          await _notificationsPlugin.zonedSchedule(
            id,
            title,
            body,
            tzTime,
            _notificationDetails,
            androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
            uiLocalNotificationDateInterpretation:
                UILocalNotificationDateInterpretation.absoluteTime,
            payload: 'health_track',
          );
        }
      }
    } catch (e) {
      debugPrint('Error scheduling single reminder #$id: $e');
    }
  }

  /// Schedules a 1-minute test background alarm to verify closed-app delivery
  static Future<void> scheduleOneMinuteTestReminder({required String drugName}) async {
    await requestPermissions();
    await cancelAllDoseReminders();
    final targetTime = DateTime.now().add(const Duration(minutes: 1));
    await _scheduleSingle(
      id: 8888,
      title: '🔔 [TEST] Time for $drugName Check-In!',
      body: '1-minute background test alarm finished! Tap to open Health Track.',
      targetTime: targetTime,
    );
  }

  /// Legacy compatibility wrapper
  static Future<void> scheduleDoseReminder({
    required int id,
    required String drugName,
    required int doseNumber,
    required DateTime scheduledTime,
  }) async {
    await scheduleBothDoseReminders(
      drugName: drugName,
      doseNumber: doseNumber,
      scheduledTime: scheduledTime,
    );
  }

  /// Instantly displays a test notification to verify sound and vibration
  static Future<void> showInstantTestNotification() async {
    try {
      await requestPermissions();
      await _notificationsPlugin.show(
        9999,
        '🔔 SymptoAid Pill Alarm Test',
        'Pill alarm sound and vibration are working! Tap to open Health Track.',
        _notificationDetails,
        payload: 'health_track',
      );
    } catch (e) {
      debugPrint('Error firing test notification: $e');
    }
  }

  /// Cancels specific scheduled reminder
  static Future<void> cancelDoseReminder(int id) async {
    try {
      await _notificationsPlugin.cancel(id);
    } catch (e) {
      debugPrint('Error canceling dose reminder: $e');
    }
  }

  /// Cancels all active dose reminders (both 8887 and 8888)
  static Future<void> cancelAllDoseReminders() async {
    try {
      await _notificationsPlugin.cancel(8887);
      await _notificationsPlugin.cancel(8888);
    } catch (e) {
      debugPrint('Error canceling all reminders: $e');
    }
  }
}
