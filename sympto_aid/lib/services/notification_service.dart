import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

  static const String channelId = 'sympto_pill_chime_v6';
  static const String channelName = 'Medication & Recovery Reminders';
  static const String channelDesc =
      'High-priority medical alarm that rings when your recovery interval completes.';

  static const String checkInChannelId = 'sympto_checkin_v1';
  static const String checkInChannelName = 'Recovery Check-In Reminders';
  static const String checkInChannelDesc =
      'Notifies you when your symptom recovery check-in timer ends.';

  static bool _isInitialized = false;
  static bool _pendingHealthTrackLaunch = false;

  /// Consumes pending navigation flag when app was launched by tapping a check-in notification.
  static bool consumePendingHealthTrackLaunch() {
    final val = _pendingHealthTrackLaunch;
    _pendingHealthTrackLaunch = false;
    return val;
  }

  /// Android high-priority notification channel for symptom recovery check-in timers
  static const AndroidNotificationChannel _androidCheckInChannel =
      AndroidNotificationChannel(
    checkInChannelId,
    checkInChannelName,
    description: checkInChannelDesc,
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
    showBadge: true,
  );

  /// Android high-priority notification channel
  static final AndroidNotificationChannel _androidChannel =
      AndroidNotificationChannel(
    channelId,
    channelName,
    description: channelDesc,
    importance: Importance.max,
    playSound: true,
    sound: const RawResourceAndroidNotificationSound('pill_alarm'),
    enableVibration: true,
    vibrationPattern: Int64List.fromList([0, 600, 300, 600, 300, 600]),
    audioAttributesUsage: AudioAttributesUsage.alarm,
  );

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
      icon: 'app_icon',
      fullScreenIntent: true,
    ),
    iOS: const DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      sound: 'pill_alarm.mp3',
    ),
  );

  /// Initialize notification plugin, timezone database, and register OS-level channel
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
      matched ??= tz.getLocation('UTC');
      tz.setLocalLocation(matched);
      debugPrint('NotificationService local timezone set to: ${matched.name}');
    } catch (e) {
      debugPrint('Error setting timezone location: $e');
    }

    const androidSettings =
        AndroidInitializationSettings('ic_stat_symptoaid');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );

    try {
      final inited = await _notificationsPlugin.initialize(
        initSettings,
        onDidReceiveNotificationResponse: _onNotificationTapped,
      );
      _isInitialized = inited ?? true;
      debugPrint('NotificationService initialized successfully: $inited');

      final launchDetails =
          await _notificationsPlugin.getNotificationAppLaunchDetails();
      final payload = launchDetails?.notificationResponse?.payload;
      if ((launchDetails?.didNotificationLaunchApp ?? false) &&
          (payload == 'health_track' ||
              (payload != null && payload.startsWith('checkin:')))) {
        _pendingHealthTrackLaunch = true;
      }
    } catch (e) {
      debugPrint('Error during _notificationsPlugin.initialize: $e');
    }

    // CRITICAL: Explicitly register the Notification Channel in Android OS!
    await _registerAndroidChannel();
  }

  /// Explicitly registers notification channel in Android's NotificationManager
  static Future<void> _registerAndroidChannel() async {
    try {
      final android = _notificationsPlugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android != null) {
        await android.createNotificationChannel(_androidChannel);
        await android.createNotificationChannel(_androidCheckInChannel);
        // Clean up legacy stale channels to prevent OS audio confusion
        for (final stale in [
          'sympto_pill_chime_v1',
          'sympto_pill_chime_v2',
          'sympto_pill_chime_v3',
          'sympto_pill_chime_v4'
        ]) {
          try {
            await android.deleteNotificationChannel(stale);
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('Error creating Android notification channel: $e');
    }
  }

  /// Check whether notifications are enabled in Android OS settings
  static Future<bool> areNotificationsEnabled() async {
    try {
      final android = _notificationsPlugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android != null) {
        final enabled = await android.areNotificationsEnabled();
        return enabled ?? true;
      }
    } catch (e) {
      debugPrint('Error checking notification status: $e');
    }
    return true;
  }

  /// Check if exact alarms can be scheduled (Android 12+)
  static Future<bool> canScheduleExactAlarms() async {
    try {
      final android = _notificationsPlugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android != null) {
        final canExact = await android.canScheduleExactNotifications();
        return canExact ?? true;
      }
    } catch (_) {}
    return true;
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
      try {
        await android.requestFullScreenIntentPermission();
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
    final payload = response.payload;
    if (payload == 'health_track' ||
        (payload != null && payload.startsWith('checkin:'))) {
      if (navigatorKey.currentState != null) {
        navigatorKey.currentState?.push(
          MaterialPageRoute(builder: (_) => const HealthProgressScreen()),
        );
      } else {
        _pendingHealthTrackLaunch = true;
      }
    }
  }

  /// Deterministic, cross-restart stable notification ID per symptomKey
  static int checkInNotificationId(String symptomKey) {
    int hash = 2166136261;
    final normalized = symptomKey.toLowerCase().trim();
    for (int i = 0; i < normalized.length; i++) {
      hash ^= normalized.codeUnitAt(i);
      hash = (hash * 16777619) & 0x7FFFFFFF;
    }
    return 10000 + (hash % 80000);
  }

  /// Schedules a system notification for when a symptom's recovery check-in timer finishes.
  static Future<void> scheduleSymptomCheckInReminder({
    required String symptomKey,
    required String symptomName,
    required String personLabel,
    required DateTime scheduledTime,
    required Duration interval,
  }) async {
    try {
      if (!_isInitialized) {
        await initialize();
      }
      final duration = scheduledTime.difference(DateTime.now());
      if (duration.isNegative || duration.inSeconds < 2) return;

      await _registerAndroidChannel();

      final int id = checkInNotificationId(symptomKey);
      final String whoTag =
          (personLabel.isNotEmpty && personLabel != 'Myself')
              ? ' ($personLabel)'
              : '';
      final String intervalStr = interval.inHours >= 24
          ? '24h'
          : (interval.inHours >= 1
              ? '${interval.inHours}h'
              : '${interval.inMinutes}m');

      final String title = 'How is your $symptomName$whoTag now?';
      final String body =
          'Your $intervalStr recovery check-in timer has ended. Tap to open My Health Track and update how you feel.';

      final details = NotificationDetails(
        android: AndroidNotificationDetails(
          checkInChannelId,
          checkInChannelName,
          channelDescription: checkInChannelDesc,
          importance: Importance.max,
          priority: Priority.high,
          playSound: true,
          enableVibration: true,
          channelShowBadge: true,
          autoCancel: true,
          category: AndroidNotificationCategory.reminder,
          visibility: NotificationVisibility.public,
          ticker: 'Symptom recovery check-in ready',
          icon: 'ic_stat_symptoaid',
          color: const Color(0xFF0052CC),
          largeIcon: const DrawableResourceAndroidBitmap('app_icon'),
          styleInformation: BigTextStyleInformation(
            body,
            contentTitle: title,
          ),
        ),
        iOS: const DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      );

      final tzTime = tz.TZDateTime.now(tz.local).add(duration);
      final payload = 'checkin:$symptomKey';

      try {
        await _notificationsPlugin.zonedSchedule(
          id,
          title,
          body,
          tzTime,
          details,
          androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          payload: payload,
        );
      } catch (e) {
        debugPrint('Check-in exactAllowWhileIdle failed ($e), trying alarmClock...');
        try {
          await _notificationsPlugin.zonedSchedule(
            id,
            title,
            body,
            tzTime,
            details,
            androidScheduleMode: AndroidScheduleMode.alarmClock,
            uiLocalNotificationDateInterpretation:
                UILocalNotificationDateInterpretation.absoluteTime,
            payload: payload,
          );
        } catch (e2) {
          debugPrint('Check-in alarmClock failed ($e2), trying inexactAllowWhileIdle...');
          await _notificationsPlugin.zonedSchedule(
            id,
            title,
            body,
            tzTime,
            details,
            androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
            uiLocalNotificationDateInterpretation:
                UILocalNotificationDateInterpretation.absoluteTime,
            payload: payload,
          );
        }
      }
      debugPrint('Scheduled check-in notification #$id for $symptomName at $scheduledTime');
    } catch (e) {
      debugPrint('Error scheduling symptom check-in reminder: $e');
    }
  }

  /// Cancels the scheduled recovery check-in notification for a specific symptom.
  static Future<void> cancelSymptomCheckInReminder(String symptomKey) async {
    try {
      await _notificationsPlugin.cancel(checkInNotificationId(symptomKey));
    } catch (e) {
      debugPrint('Error canceling symptom check-in reminder: $e');
    }
  }

  /// Schedules background reminders:
  /// 1. ID 8887 at 5-minutes remaining warning.
  /// 2. ID 8888 at completion time (ready for next dose / check-in).
  static Future<void> scheduleBothDoseReminders({
    required String drugName,
    required int doseNumber,
    required DateTime scheduledTime,
    int? intervalMinutes,
  }) async {
    final now = DateTime.now();
    final intervalStr = intervalMinutes != null && intervalMinutes > 0
        ? (intervalMinutes >= 60 ? '${intervalMinutes ~/ 60}-hour' : '$intervalMinutes-minute')
        : 'safety';

    // 1. 5-Minute Warning (ID 8887)
    final fiveMinBefore = scheduledTime.subtract(const Duration(minutes: 5));
    if (fiveMinBefore.isAfter(now)) {
      await _scheduleSingle(
        id: 8887,
        title: '⏰ 5 Minutes Left — $drugName',
        body: 'Almost done! 5 minutes remaining on your $intervalStr recovery interval. Prepare for your Dose #$doseNumber check-in.',
        targetTime: fiveMinBefore,
      );
    }

    // 2. Final Completion Check-In (ID 8888)
    if (scheduledTime.isAfter(now)) {
      await _scheduleSingle(
        id: 8888,
        title: '🔔 Time for Dose #$doseNumber Check-In!',
        body: 'Safe $intervalStr interval for $drugName has finished. Tap to log your recovery check-in.',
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

      // Always ensure channel exists before scheduling
      await _registerAndroidChannel();

      // Calculate relative TZ time from current device local instant
      final tzTime = tz.TZDateTime.now(tz.local).add(duration);

      try {
        // Strategy 1: exactAllowWhileIdle (works with standard exact alarm permissions in Doze)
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
      } catch (e) {
        debugPrint('exactAllowWhileIdle failed ($e), trying alarmClock mode...');
        try {
          // Strategy 2: alarmClock (hardware RTC timer)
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
        } catch (e2) {
          debugPrint('alarmClock failed ($e2), falling back to inexactAllowWhileIdle...');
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

  /// Immediately fires the completion heads-up notification with sound & vibration
  /// Used when countdown expires in foreground or foreground service
  static Future<void> showDoseCompletionNotification({
    required String drugName,
    required int doseNumber,
  }) async {
    try {
      HapticFeedback.heavyImpact();
      await _registerAndroidChannel();
      await _notificationsPlugin.show(
        8888,
        '🔔 Time for Dose #$doseNumber Check-In!',
        'Safe interval for $drugName has finished. Tap to log your recovery check-in.',
        _notificationDetails,
        payload: 'health_track',
      );
    } catch (e) {
      debugPrint('Error firing dose completion notification: $e');
    }
  }

  /// Instantly displays a test notification to verify sound and vibration
  static Future<String?> showInstantTestNotification() async {
    try {
      HapticFeedback.heavyImpact();
      final notifGranted = await requestPermissions();
      if (!notifGranted) {
        return 'Notification permission denied. Please allow notifications in phone Settings.';
      }
      await _registerAndroidChannel();
      await _notificationsPlugin.show(
        9999,
        '🔔 SymptoAid Pill Alarm Test',
        'Pill alarm sound and vibration are working! Tap to open Health Track.',
        _notificationDetails,
        payload: 'health_track',
      );
      return null;
    } catch (e) {
      debugPrint('Error firing instant test notification: $e');
      return e.toString();
    }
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
