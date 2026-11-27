import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile_scanner/mobile_scanner.dart'; // 🆕 مكتبة مسح الباركود
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:livekit_client/livekit_client.dart' hide ConnectionState, Priority;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geolocator/geolocator.dart' as geolocator;
import 'package:vibration/vibration.dart';
import 'field_poster_delivery.dart';
import 'order_adjustments.dart'; // منصة بيتي: توزيع البوسترات - مستقل عن الطلبات

class BalanceManager {
  static int _balance = 0;
  static String _token = '';
  static bool _isInitialized = false;

  // للمراقبة في الواجهة
  static final ValueNotifier<int> balanceNotifier = ValueNotifier<int>(0);

  // للإشعارات المحلية
  static final _localParams = FlutterLocalNotificationsPlugin();
  static const _channel = AndroidNotificationChannel(
    'balance_channel',
    'تنبيهات الرصيد',
    description: 'تنبيهات رصيد النقاط',
    importance: Importance.high,
  );

  // ✅ دالة أمان: تحول أي نوع بيانات إلى رقم صحيح
  static int _safeInt(dynamic value) {
    if (value == null) return 0;
    if (value is int) return value;
    if (value is double) return value.toInt();
    if (value is String) {
      return int.tryParse(value.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
    }
    return 0;
  }

  // ✅ التهيئة الأولية
  static Future<bool> initialize(String token) async {
    _token = token;
    try { await _initLocalNotifications(); } catch (e) {}

    int maxAttempts = Platform.isIOS ? 4 : 2;
    int delayMs = Platform.isIOS ? 1200 : 600;

    for (int attempts = 0; attempts < maxAttempts; attempts++) {
      try {
        _balance = await getPointsV3(token);
        if (_balance >= 0) break; // ✅ نجاح حقيقي

        if (attempts < maxAttempts - 1) {
          await Future.delayed(Duration(milliseconds: delayMs * (attempts + 1)));
        }
      } catch (e) {
        if (attempts < maxAttempts - 1) {
          await Future.delayed(Duration(milliseconds: delayMs * (attempts + 1)));
        }
      }
    }

    _isInitialized = true;
    balanceNotifier.value = _balance;
    return _balance > 0;
  }

  // ✅ الدالة الأساسية لجلب الرصيد (معدلة لمنع الكاش وإجبار الآيفون على اتصال جديد)
  static Future<int> getPointsV3(String token) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final String url = '${ApiService.baseUrl}/taxi/v3/driver/hub?_t=$timestamp';

      final res = await http.get(
        Uri.parse(url),
        headers: {
          'Authorization': 'Bearer $token',
          'Cache-Control': 'no-store, no-cache, must-revalidate, max-age=0',
          'Pragma': 'no-cache',
          'Expires': '0',
          'Accept': 'application/json', // 👈 ضروري جداً لمنع حظر السيرفر للآيفون
          'Connection': 'close',        // 👈 السر هنا: يجبر الآيفون على تجاهل الاتصال الميت وفتح واحد جديد
        },
      ).timeout(const Duration(seconds: 15));

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          dynamic rawBalance = data['data']?['wallet_balance'] ?? data['wallet_balance'];
          final finalBalance = _safeInt(rawBalance);
          setCurrent(finalBalance);
          return finalBalance;
        }
      }
      return -1;
    } catch (e) {
      print("❌ [BalanceManager] getPointsV3 Error: $e");
      return -1;
    }
  }

  // ✅ تحديث الرصيد محلياً وتحديث الواجهة
  static void setCurrent(int newBalance) {
    if (_balance != newBalance) {
      _balance = newBalance;
      balanceNotifier.value = newBalance;
      _showBalanceAlert(newBalance);
    }
  }

  // ✅ خصم النقاط (تفاؤلي - يخصم فوراً في الواجهة)
  static Future<bool> deductOptimistic(int points) async {
    if (_balance >= points) {
      _balance -= points;
      balanceNotifier.value = _balance;
      return true;
    }
    return false;
  }

  // ✅ استرداد النقاط (في حال فشل الطلب)
  static void refund(int points) {
    _balance += points;
    balanceNotifier.value = _balance;
  }

  // ✅ تحديث الرصيد من السيرفر يدوياً (معدلة لترجع bool)
  static Future<bool> refresh() async {
    if (_token.isEmpty) return false;
    int fetchedBalance = await getPointsV3(_token);
    return fetchedBalance >= 0; // يرجع true إذا نجح الاتصال والسيرفر أرجع قيمة صالحة
  }

  // ✅ معالجة تحديث الرصيد القادم من الإشعارات الخلفية
  static Future<void> handleBalanceUpdate(Map<String, dynamic> data) async {
    // نبحث عن الرصيد الجديد في البيانات القادمة من الإشعار
    final newBalanceRaw = data['new_balance'] ?? data['current_balance'];

    if (newBalanceRaw != null) {
      final newBalance = _safeInt(newBalanceRaw);
      // نقبل حتى الصفر (لأنه قد يكون تحديث بانتهاء الرصيد)
      if (newBalance >= 0) {
        setCurrent(newBalance);
        print("✅ Balance updated via notification payload: $newBalance");
      }
    } else {
      // إذا لم يكن الرصيد موجوداً في الإشعار، نطلبه من السيرفر
      await refresh();
    }
  }

  // 🔔 إعداد الإشعارات المحلية
  static Future<void> _initLocalNotifications() async {
    // 1. إعدادات الأندرويد
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');

    // 2. 🔥 إضافة إعدادات الآيفون (iOS) الضرورية لمنع انهيار التطبيق
    const ios = DarwinInitializationSettings(
      requestSoundPermission: false,
      requestBadgePermission: false,
      requestAlertPermission: false,
    );

    // 3. دمج إعدادات النظامين في متغير واحد
    final initializationSettings = InitializationSettings(
      android: android,
      iOS: ios,
    );

    // 4. تهيئة مكتبة الإشعارات
    await _localParams.initialize(initializationSettings);

    // 5. إنشاء قناة الإشعارات (مخصصة للأندرويد فقط)
    if (Platform.isAndroid) {
      await _localParams
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(_channel);
    }
  }

  // 🔔 منطق التنبيه عند انخفاض الرصيد
  static void _showBalanceAlert(int points) {
    if (points == 10 || points == 5 || points == 1) {
      _showLocalBalanceNotification(points);
    }
  }

  static void _showLocalBalanceNotification(int points) {
    String title = 'تنبيه رصيد';
    String body = '';
    int id = 1000 + points; // ID مميز لكل تنبيه

    switch (points) {
      case 10:
        body = 'متبقي لديك 10 نقاط فقط.';
        break;
      case 5:
        title = '🚨 رصيد منخفض جداً';
        body = 'متبقي 5 نقاط! اشحن الآن.';
        break;
      case 1:
        title = '🔴 آخر نقطة!';
        body = 'رصيدك يكفي لطلب واحد فقط.';
        break;
      default:
        return;
    }

    _localParams.show(
      id,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          importance: Importance.max,
          priority: Priority.high,
        ),
      ),
    );
  }

  // 📤 Getters للوصول السريع
  static int get current => _balance;
  static bool get hasBalance => _balance > 0;
  static bool get isInitialized => _isInitialized;
}




// =============================================================================
// PermissionService - إدارة أذونات الموقع
// =============================================================================
class PermissionService {
  /// التحقق من إذن الموقع وطلبه إذا لزم الأمر
  /// Returns: true إذا تم منح الإذن، false إذا تم رفضه
  static Future<bool> handleLocationPermission(BuildContext context) async {
    // 1. التحقق من تفعيل خدمات الموقع (GPS)
    bool serviceEnabled = await geolocator.Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('يرجى تفعيل خدمات الموقع (GPS) من إعدادات الجهاز'),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return false;
    }

    // 2. التحقق من الإذن الحالي
    geolocator.LocationPermission permission = await geolocator.Geolocator.checkPermission();

    if (permission == geolocator.LocationPermission.denied) {
      // 3. طلب الإذن إذا كان مرفوضاً
      permission = await geolocator.Geolocator.requestPermission();
      if (permission == geolocator.LocationPermission.denied) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('تم رفض إذن الوصول للموقع. لا يمكن متابعة الخدمة بدون الموقع.'),
              backgroundColor: Colors.red,
            ),
          );
        }
        return false;
      }
    }

    // 4. التحقق من الرفض النهائي (Denied Forever)
    if (permission == geolocator.LocationPermission.deniedForever) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تم رفض إذن الموقع بشكل دائم. يرجى تفعيله من إعدادات التطبيق.'),
            backgroundColor: Colors.red,
          ),
        );
        // اختياري: فتح إعدادات التطبيق
        // await openAppSettings();
      }
      return false;
    }

    // 5. الإذن ممنوح بنجاح
    return true;
  }

  /// التحقق مما إذا كان لدينا إذن الموقع بالفعل
  static Future<bool> hasLocationPermission() async {
    final permission = await geolocator.Geolocator.checkPermission();
    return permission == geolocator.LocationPermission.whileInUse ||
        permission == geolocator.LocationPermission.always;
  }

  /// فتح إعدادات التطبيق لتمكين الإذن
  static Future<void> openLocationSettings() async {
    // ملاحظة: قد تحتاج لمكتبة مثل permission_handler لفتح الإعدادات
    print("يرجى فتح إعدادات الموقع يدوياً");
  }
}























// =============================================================================
// دوال مساعدة للوقت
// =============================================================================
String timeAgo(DateTime input) {
  final now = DateTime.now();
  final duration = now.difference(input);
  if (duration.inSeconds < 60) return 'الآن';
  if (duration.inMinutes < 60) return 'منذ ${duration.inMinutes} دقيقة';
  if (duration.inHours < 24) return 'منذ ${duration.inHours} ساعة';
  if (duration.inDays < 7) return 'منذ ${duration.inDays} يوم';
  if (duration.inDays < 30) {
    final weeks = (duration.inDays / 7).floor();
    return 'منذ $weeks أسبوع';
  }
  return '${input.day}/${input.month}/${input.year}';
}

String detailedTime(DateTime input) {
  return '${input.hour.toString().padLeft(2, '0')}:${input.minute.toString().padLeft(2, '0')} - ${input.day}/${input.month}';
}

// =============================================================================
// GLOBAL VARIABLES
// =============================================================================
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
final ValueNotifier<int> orderRefreshCounter = ValueNotifier(0);

// BEYTEI_REALTIME_V1: authenticated Pusher protocol over native WSS.
// Separate from the taxi Pusher singleton; Firebase remains the fallback.
class BeyteiDeliveryRealtimeSession {
  BeyteiDeliveryRealtimeSession({required this.token, required this.onEvent});

  final String token;
  final void Function(String, Map<String, dynamic>) onEvent;
  static final ValueNotifier<String> connectionStatus =
      ValueNotifier<String>('الاتصال اللحظي غير مفعّل؛ Firebase متاح');

  WebSocket? _socket;
  Timer? _reconnect;
  bool _active = false, _connecting = false, _subscribed = false;
  int _attempts = 0;
  String _channel = '';

  Future<void> start() async {
    _active = true;
    _reconnect?.cancel();
    await _connect();
  }

  Future<void> suspend() async {
    _active = false;
    _reconnect?.cancel();
    _subscribed = false;
    final current = _socket;
    _socket = null;
    if (current != null) {
      try { await current.close(); } catch (_) {}
    }
    connectionStatus.value = 'بالخلفية: إشعارات Firebase متاحة';
  }

  Future<void> stop() => suspend();

  void _retryLater() {
    if (!_active || _reconnect?.isActive == true) return;
    final seconds = [3, 6, 12, 24, 30][_attempts.clamp(0, 4)];
    _attempts++;
    _reconnect = Timer(Duration(seconds: seconds), _connect);
  }

  Future<void> _connect() async {
    if (!_active || _connecting || _subscribed) return;
    _connecting = true;
    connectionStatus.value = 'جاري الاتصال المباشر بسيرفر بيتي...';
    try {
      final res = await http.get(
        Uri.parse(ApiService.baseUrl + '/taxi/v3/driver/realtime/config'),
        headers: {
          'Authorization': 'Bearer $token', 'Accept': 'application/json',
          'Cache-Control': 'no-store',
        },
      ).timeout(const Duration(seconds: 7));
      if (!_active) return;
      if (res.statusCode != 200) {
        throw const SocketException('Realtime config unavailable');
      }
      final cfgRoot = json.decode(res.body);
      if (cfgRoot is! Map || cfgRoot['realtime'] is! Map) {
        throw const FormatException('Invalid realtime response');
      }
      final cfg = cfgRoot['realtime'] as Map;
      if (cfg['enabled'] != true) {
        connectionStatus.value = 'الاتصال اللحظي غير مفعّل؛ Firebase يعمل';
        return;
      }
      final host = (cfg['host'] ?? '').toString();
      final key = (cfg['app_key'] ?? '').toString();
      _channel = (cfg['channel'] ?? '').toString();
      final port = int.tryParse((cfg['port'] ?? 443).toString()) ?? 443;
      if (!RegExp(r'^[A-Za-z0-9.-]+
//final ValueNotifier<bool> refreshTrigger = ValueNotifier(false);

// =============================================================================
// MAIN ENTRY POINT
// ===


// =============================================================================
// MAIN ENTRY POINT
// =============================================================================
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();

  final storedAuth = await ApiService.getStoredAuthData();

  if (storedAuth != null) {
    // 🔥 تأخير 1.5 ثانية فقط على iOS
    if (Platform.isIOS) {
      print("🍎 [iOS] Adding network initialization delay...");
      await Future.delayed(const Duration(milliseconds: 1500));
    }

    final hasBalance = await BalanceManager.initialize(storedAuth.token);
    print("✅ BalanceManager initialized: ${BalanceManager.current} points");
  }

  await NotificationService.initialize();
  runApp(const DeliveryApp());
}
// =============================================================================
// 🔥 التطبيق الرئيسي مع DebugOverlay
// =============================================================================
class DeliveryApp extends StatelessWidget {
  const DeliveryApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'كابتن توصيل',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        primarySwatch: Colors.indigo,
        fontFamily: 'Cairo',
        scaffoldBackgroundColor: Colors.grey[100],
        useMaterial3: true,
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.indigo,
          foregroundColor: Colors.white,
          centerTitle: true,
          elevation: 0,
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.indigo,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            padding: const EdgeInsets.symmetric(vertical: 16),
            textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, fontFamily: 'Cairo'),
          ),
        ),
        cardTheme: CardThemeData(
          elevation: 3,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
          margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          color: Colors.white,
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
          filled: true,
          fillColor: Colors.white,
        ),
      ),
      // ✅ تم حذف builder: (context, child) => DebugOverlay(...)
      // الآن التطبيق يعمل بشكل مباشر ونظيف
      home: const AuthGate(),
    );
  }
}
// =============================================================================
// 🔍 أداة التشخيص العائمة (NotificationDebugger)
// =============================================================================
class NotificationDebugger {
  static bool _isInitialized = false;
  static OverlayEntry? _overlayEntry;
  static final ValueNotifier<bool> _isVisible = ValueNotifier(false);
  static final List<String> _logs = [];
  static String? _lastFcmToken;
  static bool _isTesting = false;

  static void initialize(BuildContext context) {
    if (_isInitialized) return;
    _isInitialized = true;
    _showFloatingButton(context);
    _refreshFcmToken();

    // الاستماع للإشعارات الواردة
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      _log('🔔 [Foreground] تلقى إشعار: ${message.notification?.title}');
      _log('📦 البيانات: ${message.data}');
      Vibration.vibrate(duration: 300);
    });
  }

  static void _showFloatingButton(BuildContext context) {
    if (_overlayEntry != null) return;

    _overlayEntry = OverlayEntry(
      builder: (context) => Positioned(
        bottom: 30,
        right: 20,
        child: ValueListenableBuilder<bool>(
          valueListenable: _isVisible,
          builder: (context, isVisible, child) {
            if (isVisible) return const SizedBox.shrink();

            return GestureDetector(
              onTap: () => _showDebuggerSheet(context),
              child: Container(
                width: 60,
                height: 60,
                decoration: BoxDecoration(
                  color: Colors.red.shade700,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.3),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: const Icon(Icons.bug_report, color: Colors.white, size: 32),
              ),
            );
          },
        ),
      ),
    );

    Overlay.of(context)?.insert(_overlayEntry!);
  }

  static void _showDebuggerSheet(BuildContext context) {
    _isVisible.value = true;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.grey[900],
      builder: (context) => ValueListenableBuilder<bool>(
        valueListenable: _isVisible,
        builder: (context, _, child) {
          if (!_isVisible.value) return const SizedBox.shrink();

          return Container(
            height: MediaQuery.of(context).size.height * 0.85,
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      '🔍 تشخيص الإشعارات',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      onPressed: () => _isVisible.value = false,
                    ),
                  ],
                ),
                const SizedBox(height: 15),

                // بطاقة التوكن
                _buildInfoCard(
                  title: 'FCM Token',
                  value: (_lastFcmToken != null && _lastFcmToken!.length > 15)
                      ? '${_lastFcmToken!.substring(0, 20)}...'
                      : (_lastFcmToken ?? 'غير موجود'),
                  status: _lastFcmToken != null ? 'success' : 'error',
                ),
                const SizedBox(height: 10),

                // بطاقة الرصيد
                _buildInfoCard(
                  title: 'الرصيد الحالي',
                  value: '${BalanceManager.current} نقطة',
                  status: BalanceManager.current > 0 ? 'success' : 'error',
                ),
                const SizedBox(height: 20),

                // أزرار الاختبار
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    _buildTestButton(context, '🧪 فحص التوكن', _testFcmToken),
                    _buildTestButton(context, '🔊 اختبار الصوت', _testSound),
                    _buildTestButton(context, '📡 فحص السيرفر', _testServer),
                    _buildTestButton(context, '🌙 اختبار الخلفية', _testBackground),
                    _buildTestButton(context, '🧹 مسح السجل', _clearLogs),
                  ],
                ),
                const SizedBox(height: 20),

                // سجل الأحداث
                Expanded(
                  child: ListView.builder(
                    itemCount: _logs.length,
                    itemBuilder: (context, index) {
                      final log = _logs[index];
                      final color = log.contains('✅') ? Colors.green :
                      log.contains('❌') ? Colors.red :
                      log.contains('⚠️') ? Colors.yellow : Colors.grey;

                      return Container(
                        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
                        margin: const EdgeInsets.only(bottom: 4),
                        decoration: BoxDecoration(
                          color: Colors.grey[850],
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          log,
                          style: TextStyle(
                            color: color,
                            fontFamily: 'monospace',
                            fontSize: 13,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ).then((_) => _isVisible.value = false);
  }

  static Widget _buildInfoCard({
    required String title,
    required String value,
    required String status,
  }) {
    Color statusColor;
    switch (status) {
      case 'success': statusColor = Colors.green; break;
      case 'warning': statusColor = Colors.yellow; break;
      default: statusColor = Colors.red;
    }

    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: Colors.grey[850],
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: statusColor, width: 2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(color: Colors.grey, fontSize: 14)),
          const SizedBox(height: 5),
          Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white)),
        ],
      ),
    );
  }

  static Widget _buildTestButton(BuildContext context, String label, VoidCallback onTap) {
    return SizedBox(
      width: (MediaQuery.of(context).size.width - 60) / 2,
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          backgroundColor: Colors.blue.shade800,
          padding: const EdgeInsets.symmetric(vertical: 14),
        ),
        onPressed: _isTesting ? null : onTap,
        child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 13)),
      ),
    );
  }

  static void _log(String message) {
    final timestamp = DateTime.now().toIso8601String().split('.').first;
    _logs.insert(0, '[$timestamp] $message');
    if (_logs.length > 50) _logs.removeLast();
    print('DEBUG: $message');
  }

  static Future<void> _refreshFcmToken() async {
    try {
      final token = await FirebaseMessaging.instance.getToken();
      _lastFcmToken = token;
      _log(token != null
          ? '✅ FCM Token: ${token.toString().substring(0, 20)}...'
          : '❌ فشل جلب التوكن');
    } catch (e) {
      _log('❌ خطأ في جلب التوكن: $e');
    }
  }

  static Future<void> _testFcmToken() async {
    _isTesting = true;
    _log('🧪 بدء فحص التوكن...');
    await _refreshFcmToken();

    if (_lastFcmToken == null) {
      _log('❌ التوكن غير موجود - الحل: اخرج من التطبيق وأعد الدخول');
      _isTesting = false;
      return;
    }

    // إرسال التوكن للسيرفر
    final storedAuth = await ApiService.getStoredAuthData();
    if (storedAuth != null) {
      try {
        await ApiService.updateFcmToken(storedAuth.token, _lastFcmToken!);
        _log('✅ تم إرسال التوكن للسيرفر بنجاح');
      } catch (e) {
        _log('❌ فشل إرسال التوكن: $e');
      }
    }
    _isTesting = false;
  }

  static Future<void> _testSound() async {
    _log('🔊 اختبار الصوت والاهتزاز...');
    try {
      final hasVib = await Vibration.hasVibrator();
      if (hasVib == true) Vibration.vibrate(duration: 500);
      _log('✅ نجاح: الصوت والاهتزاز يعملان');
    } catch (e) {
      _log('❌ فشل: $e');
    }
  }

  static Future<void> _testServer() async {
    _log('📡 فحص اتصال السيرفر...');
    try {
      final result = await InternetAddress.lookup('google.com');
      if (result.isNotEmpty) {
        _log('✅ اتصال الإنترنت يعمل');
      } else {
        _log('❌ لا يوجد اتصال بالإنترنت');
        return;
      }
    } catch (_) {
      _log('❌ خطأ في اتصال الإنترنت');
      return;
    }

    try {
      final res = await http.get(Uri.parse('${ApiService.baseUrl}/taxi/v3/driver/hub'));
      if (res.statusCode == 200) {
        _log('✅ سيرفر التطبيق يعمل (الكود: 200)');
      } else {
        _log('❌ سيرفر التطبيق أرجع خطأ (الكود: ${res.statusCode})');
      }
    } catch (e) {
      _log('❌ خطأ في الاتصال بالسيرفر: $e');
    }
  }

  static Future<void> _testBackground() async {
    _log('🌙 اختبار الإشعارات في الخلفية...');
    _log('⚠️ 1. اضغط زر الرئيسية لوضع التطبيق في الخلفية');
    _log('⚠️ 2. انتظر 10 ثوانٍ');
    _log('⚠️ 3. سيظهر إشعار تجريبي');

    final storedAuth = await ApiService.getStoredAuthData();
    if (storedAuth == null) {
      _log('❌ لم يتم العثور على بيانات اعتماد');
      return;
    }

    try {
      final response = await http.post(
        Uri.parse('${ApiService.baseUrl}/taxi/v3/test-notification'),
        headers: {
          'Authorization': 'Bearer ${storedAuth.token}',
          'Content-Type': 'application/json',
        },
        body: json.encode({
          'fcm_token': _lastFcmToken,
        }),
      );

      if (response.statusCode == 200) {
        _log('✅ تم إرسال طلب الإشعار التجريبي للسيرفر');
        _log('📱 انتظر 10-20 ثانية لوصول الإشعار (حتى لو كان التطبيق مغلقاً)');
      } else {
        _log('❌ فشل إرسال الطلب: ${response.statusCode}');
      }
    } catch (e) {
      _log('❌ خطأ: $e');
    }
  }

  static void _clearLogs() {
    _logs.clear();
    _log('🧹 تم مسح السجلات');
  }
}

// =============================================================================
// 🔌 غلاف التشغيل الآلي للزر العائم (DebugOverlay)
// =============================================================================
class DebugOverlay extends StatefulWidget {
  final Widget child;
  const DebugOverlay({super.key, required this.child});

  @override
  State<DebugOverlay> createState() => _DebugOverlayState();
}

class _DebugOverlayState extends State<DebugOverlay> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        NotificationDebugger.initialize(context);
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// =============================================================================
// باقي الكود الأصلي (BalanceManager, NotificationService, ApiService, etc.)
// =============================================================================
// ... (ضع هنا باقي الكود من ملفك الأصلي دون تغيير) ...
// =============================================================================
// SERVICES
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (المصدر الوحيد لاستقبال الإشعارات - احترافي V3)
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (التعديل الهام هنا)
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (تم الإصلاح: سريع وفوري مع نظام الرصيد V3)
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (المصدر الوحيد لاستقبال الإشعارات - احترافي V3)
// =============================================================================
class NotificationService {
  static final FlutterLocalNotificationsPlugin _localParams = FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'beytei_urgent_call',
    'طلبات التوصيل العاجلة',
    description: 'تنبيهات صوتية عالية للطلبات الجديدة',
    importance: Importance.max,
    playSound: true,
    sound: RawResourceAndroidNotificationSound('woo_sound'),
    enableVibration: true,
  );

  static Future<void> initialize() async {
    // 1️⃣ طلب أذونات الإشعارات
    await FirebaseMessaging.instance.requestPermission(
      alert: true,
      badge: true,
      sound: true,
      announcement: true,
      criticalAlert: true,
    );

    // 2️⃣ تهيئة الإشعارات المحلية
    const AndroidInitializationSettings androidSettings = AndroidInitializationSettings('@mipmap/ic_launcher');
    const DarwinInitializationSettings iosSettings = DarwinInitializationSettings(
      requestSoundPermission: true,
      requestBadgePermission: true,
      requestAlertPermission: true,
    );

    await _localParams.initialize(
      const InitializationSettings(android: androidSettings, iOS: iosSettings),
      onDidReceiveNotificationResponse: (payload) {
        if (payload.notificationResponseType == NotificationResponseType.selectedNotification) {
          _handleNotificationClick(payload);
        }
      },
    );

    // 3️⃣ إنشاء قناة أندرويد
    await _localParams
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(_channel);

    // 4️⃣ 🔥 الاستماع للإشعارات الواردة والتطبيق مفتوح (Foreground)
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      RemoteNotification? notification = message.notification;
      Map<String, dynamic> data = message.data;
      print("🔔 [NotificationService] Received: ${notification?.title} | Data: $data");

      // إظهار الإشعار المحلي فوراً (لضمان سماع الصوت والاهتزاز)
      String title = notification?.title ?? data['title'] ?? "🔔 تنبيه جديد!";
      String body = notification?.body ?? data['body'] ?? "يوجد تحديث في التطبيق.";
      // If (and only if) the server sends a note marker with the push,
      // show a warning on the lock-screen notification too.
      final noteFlag = (data['has_notes'] ?? data['has_customer_note'] ?? '').toString().toLowerCase();
      if ((data['type'] == 'new_delivery' || data['type'] == 'new_order') &&
          (noteFlag == '1' || noteFlag == 'true' || noteFlag == 'yes')) {
        body = '⚠️ يوجد ملاحظات مهمة من الزبون. $body';
      }
      int notifId = notification?.hashCode ?? DateTime.now().millisecond;

      _localParams.show(
        notifId,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            _channel.id,
            _channel.name,
            channelDescription: _channel.description,
            icon: '@mipmap/ic_launcher',
            importance: Importance.max,
            priority: Priority.high,
            fullScreenIntent: true,
            playSound: true,
            sound: const RawResourceAndroidNotificationSound('woo_sound'),
            enableVibration: true,
            styleInformation: BigTextStyleInformation(body),
          ),
          iOS: const DarwinNotificationDetails(
            presentSound: true,
            sound: 'woo_sound.caf',
          ),
        ),
      );

      // تشغيل الاهتزاز الفوري
      Vibration.hasVibrator().then((hasVib) {
        if (hasVib == true) Vibration.vibrate(duration: 500);
      });

      // ========================================================================
      // 🔥🔥🔥 المنطق الجديد الآمن: التعامل مع أوامر السيرفر الخاصة 🔥🔥🔥
      // ========================================================================

      // 1. إذا انتهى وقت الطلب وانتقل لسائق آخر
      if (data['type'] == 'request_expired_for_driver') {
        print("⏳ [EXPIRED] انتهى وقت الطلب لهذا السائق. جاري تحديث الواجهة...");

        // أ) إجبار الواجهة على إعادة جلب الطلبات (سيختفي الطلب المنتهي تلقائياً)
        orderRefreshCounter.value++;

        // ب) إ رسالة توضيحية للسائق (فقط إذا كان التطبيق مفتوحاً)
        if (navigatorKey.currentState?.overlay?.context != null) {
          ScaffoldMessenger.of(navigatorKey.currentState!.overlay!.context).showSnackBar(
            SnackBar(
              content: const Row(
                children: [
                  Icon(Icons.timer_off, color: Colors.white, size: 24),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'انتهى وقت القبول! انتقل الطلب إلى سائق آخر.',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                    ),
                  ),
                ],
              ),
              backgroundColor: Colors.orange.shade800,
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 4),
              margin: const EdgeInsets.only(bottom: 100, left: 20, right: 20),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
          );
        }
      }
      // 2. التحديث العادي للطلبات الجديدة أو طلب التحديث من السيرفر
      else if (data['type'] != 'driver_rank_changed' &&
          (data['force_refresh'] == 'true' || data['type'] == 'new_delivery')) {
        print("🔥 [SERVICE] السيرفر يطلب تحديث الشاشة الآن! جاري التحديث التلقائي...");
        orderRefreshCounter.value++;
      }

      // ========================================================================

      // Ranking push is informational; do not trigger a balance refresh or
      // zero-balance navigation when a driver gains or loses a rank.
      if (data['type'] != 'driver_rank_changed') {
        _handleBackgroundData(data);
      }
    });

    // 5️⃣ الاستماع عند فتح التطبيق من الإشعار (Background/Terminated)
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      print("🔔 [NotificationService] App opened from notification: ${message.data}");
      // يمكنك إضافة منطق التوجيه هنا لاحقاً إذا أردت
    });

    // ✅✅✅ الاستماع لتجديد توكن FCM تلقائيًا (موجود سابقاً وآمن) ✅✅✅
    FirebaseMessaging.instance.onTokenRefresh.listen((newToken) async {
      print("🔄 [TOKEN REFRESH] New FCM token generated: ${newToken.substring(0, 20)}...");

      final storedAuth = await ApiService.getStoredAuthData();
      if (storedAuth != null && storedAuth.token.isNotEmpty) {
        try {
          await ApiService.updateFcmToken(storedAuth.token, newToken);
          print("✅ [TOKEN REFRESH] New token saved to server successfully");
        } catch (e) {
          print("❌ [TOKEN REFRESH] Failed to update token: $e");
        }
      }
    });

    print("✅ NotificationService initialized successfully");
  }

  // ✅ دالة معالجة بيانات الرصيد في الخلفية (لم تتغير، تعمل كما هي)
  static Future<void> _handleBackgroundData(Map<String, dynamic> data) async {
    try {
      if (data['type'] == 'balance_update' || data['new_balance'] != null || data['current_balance'] != null) {
        await BalanceManager.handleBalanceUpdate(data);
      }

      await BalanceManager.refresh();

      // التحقق من الرصيد الصفري هنا (بعد أن ضمنّا أن الإشعار ظهر وعمل الصوت)
      if (BalanceManager.current == 0) {
        await Future.delayed(const Duration(seconds: 1));
        navigatorKey.currentState?.pushReplacement(
          MaterialPageRoute(
            builder: (_) => ZeroBalanceLockScreen(
              token: '',
              onRecharge: _recharge,
            ),
          ),
        );
      }
    } catch (e) {
      print("❌ [NotificationService] Background Error: $e");
    }
  }

  static void _handleNotificationClick(NotificationResponse response) {
    if (response.payload == 'recharge') {
      _recharge();
    }
  }

  static void _recharge() {
    try {
      launchUrl(
        Uri.parse("https://wa.me/+9647854076931"),
        mode: LaunchMode.externalApplication,
      );
    } catch (e) {
      print("Could not launch WhatsApp: $e");
    }
  }

  static Future<String?> getFcmToken() async {
    try {
      return await FirebaseMessaging.instance.getToken();
    } catch (e) {
      print("Error getting FCM token: $e");
      return null;
    }
  }
}
class Helper {
  static double safeDouble(dynamic value) {
    if (value == null) return 0.0;
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? 0.0;
    return 0.0;
  }

  static Future<bool> handleLocationPermission(BuildContext context) async {
    bool serviceEnabled = await geolocator.Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (context.mounted)
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يرجى تفعيل الموقع (GPS)')));
      return false;
    }
    var perm = await geolocator.Geolocator.checkPermission();
    if (perm == geolocator.LocationPermission.denied) {
      perm = await geolocator.Geolocator.requestPermission();
      if (perm == geolocator.LocationPermission.denied) return false;
    }
    return perm != geolocator.LocationPermission.deniedForever;
  }
}

class AuthResult {
  final String token, userId, displayName;
  final bool isDriver;
  final String? driverStatus;
  final int points;

  AuthResult({
    required this.token,
    required this.userId,
    required this.displayName,
    required this.isDriver,
    this.driverStatus,
    this.points = 0,
  });

  factory AuthResult.fromJson(Map<String, dynamic> json) {
    // سيرفر لارافل يضع البيانات داخل 'data' أو 'driver'
    final data = json['data'] ?? json;
    final driver = json['driver'] ?? data;

    return AuthResult(
      token: json['token'] ?? data['api_token'] ?? '',
      userId: driver['id']?.toString() ?? data['driver_id']?.toString() ?? json['user_id']?.toString() ?? '',
      displayName: driver['name'] ?? data['name'] ?? json['display_name'] ?? 'كابتن',
      isDriver: json['is_driver'] ?? data['is_driver'] ?? true, // في لارافل نعتبره دائماً سائق
      driverStatus: data['is_active'] == true ? 'approved' : (json['driver_status'] ?? 'approved'),
      points: driver['wallet_balance'] ?? data['wallet_balance'] ?? json['points'] ?? 0,
    );
  }
}
// ============================================================================
// Beytei V6 - Display delivery line-item choices WITHOUT recalculating prices.
// Compatible with both the old order payload and the V5 WooCommerce payload.
// ============================================================================
class BeyteiDeliveryItemDetailsV6 {
  static String _value(dynamic x) => x == null || x.toString() == 'null' ? '' : x.toString().trim();

  static String _weight(dynamic source) {
    final value = _value(source);
    if (value.isEmpty) return '';
    final number = double.tryParse(value);
    if (number == null) return value;
    if (number == 0.25) return 'ربع كيلو';
    if (number == 0.5) return 'نصف كيلو';
    if (number == 0.75) return 'ثلاثة أرباع كيلو';
    if (number == 1.0) return 'كيلو';
    if (number == 1.5) return 'كيلو ونصف';
    if (number == 2.0) return 'كيلوين';
    return '$value كيلو';
  }

  static String _selectedOptionNames(dynamic raw) {
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    if (raw is Map) {
      return _selectedOptionNames(raw['options'] ?? raw['selected_options'] ?? raw['name'] ?? raw['label'] ?? raw['value']);
    }
    if (raw is! List) return '';
    final parts = <String>[];
    for (final entry in raw) {
      if (entry is Map) {
        final group = _value(entry['group_name'] ?? entry['group'] ?? entry['name']);
        final options = entry['options'] ?? entry['selected'] ?? entry['values'];
        if (options is List) {
          final names = options.map((opt) => opt is Map ? _value(opt['name'] ?? opt['option_name'] ?? opt['label'] ?? opt['title'] ?? opt['value']) : _value(opt))
              .where((name) => name.isNotEmpty).toList();
          if (names.isNotEmpty) parts.add('${group.isEmpty ? 'الإضافات' : group}: ${names.join('، ')}');
        } else if (entry['name'] != null && entry['group_name'] == null) {
          final name = _value(entry['name']);
          if (name.isNotEmpty) parts.add(name);
        }
      } else if (_value(entry).isNotEmpty) {
        parts.add(_value(entry));
      }
    }
    return parts.join(' | ');
  }

  static List<String> details(Map<String, dynamic> item, {bool isMarket = false}) {
    final parts = <String>[];
    final summary = _value(item['options_summary'] ?? item['selected_options_summary']);
    if (summary.isNotEmpty) parts.add(summary);

    final weight = _weight(item['weight_label'] ?? item['weight'] ?? item['selected_weight_kg']);
    if (weight.isNotEmpty && !summary.contains(weight) &&
        !summary.contains('الوزن') && !summary.contains('الحجم')) {
      parts.add('الوزن: $weight');
    }
    final size = _value(item['size'] ?? item['size_label']);
    if (size.isNotEmpty && !summary.contains(size) && !summary.contains('الحجم')) {
      parts.add('الحجم: $size');
    }
    if (summary.isEmpty) {
      final options = _selectedOptionNames(item['selected_options'] ?? item['options']);
      if (options.isNotEmpty) parts.add(options);
    }
    // Old WooCommerce market orders used a fractional quantity for weight.
    if (isMarket && weight.isEmpty) {
      final quantity = double.tryParse(_value(item['quantity']));
      if (quantity != null && quantity > 0 && quantity % 1 != 0) {
        parts.add('الوزن: ${_weight(quantity)}');
      }
    }
    final meta = item['meta_data'];
    if (meta is List && summary.isEmpty && weight.isEmpty) {
      for (final entry in meta) {
        if (entry is! Map) continue;
        final key = _value(entry['display_key'] ?? entry['key']);
        final value = entry['display_value'] ?? entry['value'];
        if (key == '_beytei_selected_weight_kg') {
          final v = _weight(value);
          if (v.isNotEmpty) parts.add('الوزن: $v');
        } else if (!key.startsWith('_') && value != null && value is! Map && value is! List) {
          final v = _value(value);
          if (v.isNotEmpty) parts.add('$key: $v');
        }
      }
    }
    final note = _value(item['note'] ?? item['customer_note'] ?? item['notes']);
    if (note.isNotEmpty) parts.add('📝 ملاحظة: $note');
    else if (meta is List) {
      for (final entry in meta) {
        if (entry is! Map) continue;
        if (entry['key'] == '_beytei_customer_note') {
          final v = _value(entry['value']);
          if (v.isNotEmpty) parts.add('📝 ملاحظة: $v');
        }
      }
    }
    return parts.toSet().toList();
  }


  // V8: accept the JSON list and the legacy JSON-string order-item payload.
  static List<dynamic> orderItems(Map<String, dynamic> order) {
    dynamic raw = order['line_items'] ?? order['items'];
    if (raw is List && raw.isEmpty && order['items'] is List) raw = order['items'];
    if (raw is List) return raw;
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = json.decode(raw);
        if (decoded is List) return decoded;
      } catch (_) { /* Legacy string summary remains in items_description. */ }
    }
    return const [];
  }

  static String _cleanNote(dynamic raw) {
    if (raw == null || raw is Map || raw is List) return '';
    final result = raw.toString().trim();
    if (result.isEmpty ||
        ['null', 'غير محدد', 'لا يوجد', 'لا توجد ملاحظات', 'none', '-']
            .contains(result.toLowerCase())) return '';
    return result;
  }

  /// Real customer remarks only. Never mistake the full order-items description
  /// for a note. Item-specific remarks are labelled with their product name.
  static List<String> orderNotes(Map<String, dynamic> order) {
    final result = <String>[];
    final seen = <String>{};
    void add(dynamic raw, {String productName = ''}) {
      final note = _cleanNote(raw);
      if (note.isEmpty || !seen.add(note)) return;
      result.add(productName.isEmpty ? note : '$productName: $note');
    }
    add(order['notes']);
    add(order['customer_note']);
    add(order['order_note']);
    add(order['delivery_notes']);
    for (final raw in orderItems(order)) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final name = _value(item['name']);
      add(item['note'], productName: name);
      add(item['customer_note'], productName: name);
      add(item['notes'], productName: name);
      final meta = item['meta_data'];
      if (meta is List) {
        for (final value in meta) {
          if (value is! Map) continue;
          final key = _value(value['key'] ?? value['display_key']);
          if (key == '_beytei_customer_note' || key == 'customer_note' ||
              key == 'ملاحظة' || key == 'ملاحظات') {
            add(value['value'] ?? value['display_value'], productName: name);
          }
        }
      }
    }
    if (result.isEmpty) {
      // Older orders sometimes embedded an explicitly labelled note inside
      // the human-readable items summary. Never use the whole summary as a note.
      final summary = _value(order['order_items'] ?? order['items_description']);
      final pattern = RegExp(
        r'^\s*(?:📝\s*)?(?:ملاحظات الزبون|ملاحظة الزبون|ملاحظات|ملاحظة|Notes?)\s*[:：-]\s*(.+)$',
        caseSensitive: false,
      );
      for (final line in summary.split(RegExp(r'[\r\n|]+'))) {
        final match = pattern.firstMatch(line.trim());
        if (match != null) add(match.group(1));
      }
    }
    return result;
  }

  static bool hasNotes(Map<String, dynamic> order) => orderNotes(order).isNotEmpty;

  // The server provides already-calculated prices. We only display choices.
  static List<String> choicePreview(Map<String, dynamic> order, {int maxLines = 3}) {
    final lines = <String>[];
    for (final raw in orderItems(order)) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final product = _value(item['name']);
      final selections = details(item, isMarket: order['source_type'] == 'market')
          .where((line) => !line.startsWith('📝')).toList();
      if (selections.isNotEmpty) {
        lines.add('${product.isEmpty ? 'الوجبة' : product}: ${selections.join(' • ')}');
      }
      if (lines.length >= maxLines) break;
    }
    return lines;
  }

  // V12 presentation only: remarks come from the same saved order fields.
  // No new requests, no changes to notifications or order acceptance.
  static Widget notesBanner(Map<String, dynamic> order, {VoidCallback? onTap, bool compact = false}) {
    final notes = orderNotes(order);
    if (notes.isEmpty) return const SizedBox.shrink();

    final shown = compact ? notes.take(2).toList() : notes;
    final hiddenCount = notes.length - shown.length;
    const accent = Color(0xFFC45B16);
    const inkColor = Color(0xFF422C20);

    final content = Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 10, bottom: 8),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [Color(0xFFFFF7ED), Color(0xFFFFFFFF)],
        ),
        borderRadius: BorderRadius.circular(19),
        border: Border.all(color: const Color(0xFFF3D0AA), width: 1),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF9B6430).withOpacity(0.08),
            blurRadius: 15,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: const Color(0xFFFFE7CC),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: const Icon(Icons.sticky_note_2_outlined, color: accent, size: 23),
              ),
              const SizedBox(width: 11),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('ملاحظات الزبون',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: inkColor)),
                    SizedBox(height: 2),
                    Text('يرجى الانتباه للتفاصيل قبل تجهيز الطلب',
                        style: TextStyle(fontSize: 11.5, color: Color(0xFF946B51), height: 1.4)),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFE7CC),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text('${notes.length}',
                    style: const TextStyle(fontWeight: FontWeight.w800, color: accent, fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          for (var index = 0; index < shown.length; index++) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.94),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFF5E5D6)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 2),
                    child: Icon(Icons.format_quote_rounded, color: accent, size: 19),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      shown[index],
                      textDirection: ui.TextDirection.rtl,
                      textAlign: TextAlign.start,
                      maxLines: compact ? 2 : null,
                      overflow: compact ? TextOverflow.ellipsis : null,
                      style: const TextStyle(
                        color: inkColor,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        height: 1.55,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (index < shown.length - 1) const SizedBox(height: 7),
          ],
          if (hiddenCount > 0 || onTap != null) ...[
            const SizedBox(height: 11),
            Row(
              children: [
                const Icon(Icons.touch_app_outlined, color: accent, size: 17),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    hiddenCount > 0
                        ? 'يوجد $hiddenCount ملاحظات إضافية — اضغط لعرضها'
                        : 'اضغط لقراءة تفاصيل الطلب كاملة',
                    style: const TextStyle(color: accent, fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                ),
                if (onTap != null) const Icon(Icons.chevron_left_rounded, color: accent, size: 20),
              ],
            ),
          ],
        ],
      ),
    );

    if (onTap == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(19),
        onTap: onTap,
        child: content,
      ),
    );
  }

  static Widget choicesBanner(Map<String, dynamic> order) {
    final choices = choicePreview(order);
    if (choices.isEmpty) return const SizedBox.shrink();

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 7, bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF3F6FF),
        borderRadius: BorderRadius.circular(17),
        border: Border.all(color: const Color(0xFFDAE4FA)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.tune_rounded, color: Color(0xFF3957A6), size: 20),
              SizedBox(width: 8),
              Expanded(
                child: Text('تفاصيل الوجبات والإضافات',
                    style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF253C75), fontSize: 13)),
              ),
            ],
          ),
          const SizedBox(height: 9),
          for (final choice in choices)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: Icon(Icons.check_circle_rounded, size: 15, color: Color(0xFF4A69B2)),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(choice,
                        style: const TextStyle(fontSize: 12.5, color: Color(0xFF33415D), height: 1.55)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  // Merge details omitted from the accept/status response with the original
  // available-order snapshot (no mutation of driver balances or financial totals).
  static Map<String, dynamic> preserveDetails(dynamic response, Map<String, dynamic> original) {
    final result = <String, dynamic>{...original};
    if (response is Map) result.addAll(Map<String, dynamic>.from(response));
    for (final key in const [
      'line_items', 'items', 'notes', 'customer_note', 'order_note',
      'order_items', 'items_description', 'source_type',
      // V48.1: keep the server's signed display amounts in partial accept responses.
      'v47_promotion_campaign_id', 'v47_original_food_iqd',
      'v47_platform_food_discount_iqd', 'v47_merchant_food_discount_iqd',
      'v47_platform_delivery_subsidy_iqd', 'v47_merchant_delivery_subsidy_iqd',
      'v47_restaurant_payable_iqd', 'v47_customer_total_iqd',
    ]) {
      final value = result[key];
      if (value == null || (value is String && value.trim().isEmpty) ||
          (value is List && value.isEmpty)) {
        if (original.containsKey(key)) result[key] = original[key];
      }
    }
    return result;
  }

  static Widget itemTile(dynamic raw, {bool isMarket = false}) {
    if (raw is! Map) return const SizedBox.shrink();
    final item = Map<String, dynamic>.from(raw);
    final qty = _value(item['quantity']).isNotEmpty ? _value(item['quantity']) : '1';
    final total = double.tryParse(_value(item['total'] ?? item['line_total'])) ?? 0;
    final name = _value(item['name']).isNotEmpty ? _value(item['name']) : 'وجبة';
    final detailsList = details(item, isMarket: isMarket);
    final itemNotes = detailsList.where((line) => line.startsWith('📝')).toList();
    final selections = detailsList.where((line) => !line.startsWith('📝')).toList();

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: const Color(0xFFE5EAF2)),
        borderRadius: BorderRadius.circular(17),
        boxShadow: [BoxShadow(color: const Color(0xFF243452).withOpacity(0.045), blurRadius: 9, offset: const Offset(0, 3))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (!(isMarket && (double.tryParse(qty) ?? 1.0) % 1 != 0)) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEAF1FF),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text('${qty}x', style: const TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF365FB8), fontSize: 12)),
                ),
                const SizedBox(width: 9),
              ],
              Expanded(
                child: Text(name, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: Color(0xFF1F2D42))),
              ),
              const SizedBox(width: 6),
              Text('${NumberFormat('#,###').format(total)} د.ع',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: Color(0xFF16805D))),
            ],
          ),
          if (selections.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final selection in selections)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 3),
                      child: Icon(Icons.check_circle_outline_rounded, size: 16, color: Color(0xFF4A69B2)),
                    ),
                    const SizedBox(width: 7),
                    Expanded(child: Text(selection,
                        style: const TextStyle(fontSize: 12.5, height: 1.45, color: Color(0xFF475569)))),
                  ],
                ),
              ),
          ],
          for (final note in itemNotes)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(top: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF6EB),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: const Color(0xFFF6DFC5)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.sticky_note_2_outlined, size: 18, color: Color(0xFFB96023)),
                  const SizedBox(width: 7),
                  Expanded(child: Text(note.replaceFirst('📝 ملاحظة: ', ''),
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5, height: 1.5, color: Color(0xFF79441E)))),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class Order {
  final String id;
  final String? orderStatus;
  final String pickupLocationName;
  final String? pickupLat;
  final String? pickupLng;
  final String destinationAddress;
  final String? destinationLat;
  final String? destinationLng;
  final String dateCreated;
  final String itemsDescription;
  final List<dynamic> lineItems;
  final String? notes;
  final String? customerPhone;
  final String? pickupCode;
  final String? sourceType;
  final String? driver;

  // 🔥 التعديلات المالية الجديدة (السيرفر هو الذي يرسل القيم جاهزة)
  final int deliveryFee;
  final int orderTotal;
  final int platformMarkup;
  final int totalToCollect;

  // 🆕 الحقول الجديدة للمطعم (الباركود والهاتف)
  final String? restaurantBarcode;
  final String? restaurantPhone;
  final bool requiresBarcode;

  Order({
    required this.id,
    this.orderStatus,
    required this.pickupLocationName,
    this.pickupLat,
    this.pickupLng,
    required this.destinationAddress,
    this.destinationLat,
    this.destinationLng,
    required this.dateCreated,
    required this.itemsDescription,
    this.lineItems = const [],
    this.notes,
    this.customerPhone,
    this.pickupCode,
    this.sourceType,
    this.driver,
    required this.deliveryFee,
    required this.orderTotal,
    required this.platformMarkup,
    required this.totalToCollect,
    this.restaurantBarcode,
    this.restaurantPhone,
    this.requiresBarcode = false,
  });

  factory Order.fromJson(Map<String, dynamic> json) {
    return Order(
      id: json['id'].toString(),
      orderStatus: json['order_status'],
      pickupLocationName: json['pickup_location_name'] ?? '',
      pickupLat: json['pickup_lat']?.toString(),
      pickupLng: json['pickup_lng']?.toString(),
      destinationAddress: json['destination_address'] ?? '',
      destinationLat: json['destination_lat']?.toString(),
      destinationLng: json['destination_lng']?.toString(),
      dateCreated: json['date_created'] ?? '',
      itemsDescription: (json['items_description'] ?? json['order_items'] ?? '').toString(),
      lineItems: json['line_items'] is List ? json['line_items'] : (json['items'] is List ? json['items'] : const []),
      notes: json['notes']?.toString(),
      customerPhone: json['end_customer_phone']?.toString(),
      pickupCode: json['pickup_code']?.toString(),
      sourceType: json['source_type'],
      driver: json['driver'] != null ? json['driver'].toString() : null,

      // جلب المبالغ المالية الجديدة بأمان
      deliveryFee: (json['delivery_fee'] as num?)?.toInt() ?? 0,
      orderTotal: (json['order_total'] as num?)?.toInt() ?? 0,
      platformMarkup: (json['platform_markup'] as num?)?.toInt() ?? 0,
      totalToCollect: (json['total_to_collect'] as num?)?.toInt() ?? 0,

      // 🆕 جلب بيانات المطعم الجديدة
      restaurantBarcode: json['restaurant_barcode']?.toString(),
      restaurantPhone: json['restaurant_phone']?.toString(),
      requiresBarcode: json['requires_barcode'] == true || json['requires_barcode'] == '1',
    );
  }
}
class ApiService {
  static const String baseUrl = 'https://de.beytei.com/api';
  static const _storage = FlutterSecureStorage();

  // ===========================================================================
  // 🛡️ الهيدر الموحد (لضمان الحماية ومنع صفحات HTML في كل التطبيق)
  // ===========================================================================
  static Map<String, String> _secureHeaders(String token) {
    return {
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $token',
      'Accept': 'application/json', // 🔥 درع الحماية ضد الـ HTML
    };
  }

  static Map<String, String> _secureNoCacheHeaders(String token) {
    return {
      'Authorization': 'Bearer $token',
      'Accept': 'application/json', // 🔥 درع الحماية ضد الـ HTML
      'Cache-Control': 'no-store, no-cache, must-revalidate, max-age=0',
      'Pragma': 'no-cache',
    };
  }
  // ===========================================================================

  // جلب الملف المالي الكامل للسائق
  static Future<Map<String, dynamic>> getFinancialProfile(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/financial-profile'),
        headers: _secureHeaders(t),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال'};
    }
  }

  // جلب التعويضات المعلقة للمندوب (بانتظار مراجعة التيم ليدر)
  static Future<Map<String, dynamic>> getMyPendingCompensations(String token) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/my-pending-compensations?_t=$timestamp'),
        headers: _secureNoCacheHeaders(token),
      );
      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
      return {'success': false, 'message': 'فشل الاتصال (${res.statusCode})'};
    } catch (e) {
      print("❌ [API] getMyPendingCompensations Error: $e");
      return {'success': false, 'message': 'خطأ في الاتصال: $e'};
    }
  }

  // جلب سجل التعويضات (المعتمدة + المرفوضة)
  static Future<Map<String, dynamic>> getCompensationHistory(String token) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/compensation-history?_t=$timestamp'),
        headers: _secureNoCacheHeaders(token),
      );
      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
      return {'success': false, 'message': 'فشل الاتصال (${res.statusCode})'};
    } catch (e) {
      print("❌ [API] getCompensationHistory Error: $e");
      return {'success': false, 'message': 'خطأ في الاتصال: $e'};
    }
  }

  // جلب دليل المطاعم الكامل من السيرفر
  static Future<Map<String, dynamic>> getRestaurantsDirectory(String token) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/restaurants/directory?_t=$timestamp'),
        headers: _secureNoCacheHeaders(token),
      ).timeout(const Duration(seconds: 15));

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          return data;
        }
      }
      return {'success': false, 'message': 'فشل الاتصال (${res.statusCode})'};
    } catch (e) {
      print("❌ [API] getRestaurantsDirectory Error: $e");
      return {'success': false, 'message': 'خطأ في الاتصال: $e'};
    }
  }

  // تحويل الطلب لمطعم آخر
  static Future<Map<String, dynamic>> transferOrderToNewRestaurant(String token, String orderId, String newRestaurantName) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/transfer-store'),
        headers: _secureHeaders(token),
        body: json.encode({
          'order_id': orderId,
          'new_store_name': newRestaurantName,
        }),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال: $e'};
    }
  }

  // إلغاء الطلب مع السبب
  static Future<Map<String, dynamic>> cancelOrderWithReason(String token, String orderId, String reason) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/update-status'),
        headers: _secureHeaders(token),
        body: json.encode({
          'order_id': orderId,
          'status': 'cancelled',
          'cancellation_reason': reason,
        }),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال: $e'};
    }
  }

  static Future<void> storeAuthData(AuthResult auth) async {
    await _storage.write(key: 'token', value: auth.token);
    await _storage.write(key: 'uid', value: auth.userId);
    await _storage.write(key: 'name', value: auth.displayName);
    await _storage.write(key: 'status', value: auth.driverStatus);
    await _storage.write(key: 'points', value: auth.points.toString());
  }

  static Future<AuthResult?> getStoredAuthData() async {
    try {
      final t = await _storage.read(key: 'token');
      final u = await _storage.read(key: 'uid');
      final n = await _storage.read(key: 'name');
      final s = await _storage.read(key: 'status');
      final p = await _storage.read(key: 'points') ?? '0';
      if (t != null && u != null)
        return AuthResult(
          token: t,
          userId: u,
          displayName: n ?? '',
          isDriver: true,
          driverStatus: s,
          points: int.tryParse(p) ?? 0,
        );
    } catch (e) {
      await _storage.deleteAll();
    }
    return null;
  }

  static Future<void> logout() async {
    await _storage.deleteAll();
    await fb_auth.FirebaseAuth.instance.signOut();
  }

  static Future<Map<String, dynamic>> login(String phone, String password) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi-auth/v1/login'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json', // 👈 لا يحتاج توكن هنا لكن يحتاج Accept
        },
        body: json.encode({'phone_number': phone, 'password': password}),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': '$e'};
    }
  }

  // استخدام الإصدار 3 لقبول الطلب
  static Future<void> acceptOrderV3(String token, String orderId) async {
    final response = await http.post(
      Uri.parse('$baseUrl/taxi/v3/delivery/accept'),
      headers: _secureHeaders(token),
      body: json.encode({'order_id': orderId}),
    );

    if (response.statusCode != 200) {
      final error = json.decode(response.body);
      throw Exception(error['message'] ?? 'فشل في قبول الطلب');
    }

    final data = json.decode(response.body);
    if (data['success'] != true) {
      throw Exception(data['message'] ?? 'فشل في قبول الطلب');
    }
  }

  // مسار رفع الفاتورة للحصول على تعويض
  static Future<Map<String, dynamic>> uploadReceiptForCompensation(String t, String orderId, String base64Image, double collectedAmount) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/complete-order-with-receipt'),
        headers: _secureHeaders(t),
        body: json.encode({
          'order_id': orderId,
          'receipt_image': base64Image,
          'collected_amount': collectedAmount,
          'status': 'delivered'
        }),
      );

      if (res.body.trim().startsWith('<!DOCTYPE') || res.body.trim().startsWith('<html')) {
        return {'success': false, 'message': 'خطأ في السيرفر (استجابة HTML)'};
      }

      return json.decode(res.body);
    } catch (e) {
      print("Error uploading receipt: $e");
      return {'success': false, 'message': 'فشل في رفع الفاتورة.'};
    }
  }

  // مسار توليد الباركود لتصفية الذمة
  static Future<Map<String, dynamic>> generateSettlementBarcode(String t) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/driver/generate-settlement-barcode'),
        headers: _secureHeaders(t),
      );
      return json.decode(res.body);
    } catch (e) {
      print("Error generating barcode: $e");
      return {'success': false, 'message': 'فشل في توليد الباركود.'};
    }
  }

  // تبديل حالة السائق (متصل / غير متصل)
  static Future<Map<String, dynamic>> toggleDriverOnline(String token, bool isOnline) async {
    print("🔄 [API] جاري إرسال حالة الاتصال للسيرفر: ${isOnline ? 'متصل 🟢' : 'غير متاح 🔴'}");
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/driver/toggle-online'),
        headers: _secureHeaders(token),
        body: json.encode({'is_online': isOnline}),
      ).timeout(const Duration(seconds: 10));

      print("📡 [API] رد سيرفر الحالة: ${res.statusCode} - ${res.body}");
      return json.decode(res.body);
    } catch (e) {
      print("❌ [API] خطأ في تحديث الحالة: $e");
      return {'success': false, 'message': 'فشل الاتصال بالسيرفر'};
    }
  }

  static Future<List<Order>> getAvailableOrdersV3(String token) async {
    final response = await http.get(
      Uri.parse('$baseUrl/taxi/v3/delivery/available'),
      headers: _secureHeaders(token),
    );

    if (response.statusCode != 200) {
      throw Exception('فشل في جلب الطلبات');
    }

    final data = json.decode(response.body);
    if (data['success'] != true) {
      throw Exception(data['message'] ?? 'فشل في جلب الطلبات');
    }

    return (data['orders'] as List)
        .map((item) => Order.fromJson(item))
        .toList();
  }

  static Future<void> updateFcmToken(String token, String fcmToken) async {
    try {
      final response = await http.post(
        Uri.parse('$baseUrl/taxi-auth/v1/update-fcm-token'),
        headers: _secureHeaders(token),
        body: json.encode({'fcm_token': fcmToken}),
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        print("✅ تم تحديث توكن الإشعارات بنجاح في السيرفر!");
      } else {
        print("❌ السيرفر رفض التوكن، الكود: ${response.statusCode}");
      }
    } catch (e) {
      print("💥 حدث خطأ أثناء إرسال توكن الإشعارات: $e");
    }
  }

  static Future<Map<String, dynamic>> registerDriverV3(Map<String, String> fields, Map<String, XFile> files) async {
    try {
      var request = http.MultipartRequest('POST', Uri.parse('$baseUrl/taxi-auth/v3/register/driver'));

      request.headers.addAll({
        'Accept': 'application/json',
      });

      request.fields.addAll(fields);
      for (var entry in files.entries) {
        request.files.add(await http.MultipartFile.fromPath(entry.key, entry.value.path));
      }

      final streamedRes = await request.send();
      final res = await http.Response.fromStream(streamedRes);

      if (res.body.trim().startsWith('<!DOCTYPE') || res.body.trim().startsWith('<html')) {
        print('❌ [API ERROR] Server returned HTML: ${res.statusCode}');
        return {'success': false, 'message': 'خطأ في السيرفر الداخلي (${res.statusCode}). يرجى مراجعة لوحة التحكم.'};
      }

      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال: $e'};
    }
  }

  // دالة الطلبات فقط (أسرع - لا تطلب النقاط)
  static Future<Map<String, dynamic>> getAvailableDeliveriesOnly(String t) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/delivery/available?_t=$timestamp'),
        headers: _secureNoCacheHeaders(t),
      );

      print('📡 [API DEBUG] Status Code: ${res.statusCode}');

      if (res.body.trim().startsWith('<!DOCTYPE') || res.body.trim().startsWith('<html')) {
        print('❌ [API ERROR] Server returned HTML instead of JSON!');
        return {
          'success': false,
          'message': 'خطأ في السيرفر (استجابة HTML)',
          'orders': []
        };
      }

      final data = json.decode(res.body);

      if (res.statusCode == 403) {
        return {
          'success': false,
          'error': 'low_balance',
          'message': data['message'] ?? 'رصيد منخفض',
        };
      }

      if (res.statusCode == 200) {
        return {
          'success': true,
          'orders': data['orders'] ?? [],
        };
      }

      return {
        'success': false,
        'message': 'خطأ في الاتصال (${res.statusCode})',
        'orders': []
      };

    } catch (e) {
      print("❌ [API EXCEPTION] Error fetching orders: $e");
      return {
        'success': false,
        'message': 'فشل في الاتصال: ${e.toString()}',
        'orders': []
      };
    }
  }

  // BEYTEI_DRIVER_NOTICES_V1: additive endpoints; old app versions remain compatible.
  static Future<Map<String, dynamic>> sendDeliveryNotice(
      String token, String orderId, String kind) async {
    try {
      final endpoint = kind == 'restaurant_prepare'
          ? 'notify-restaurant-prepare'
          : 'notify-customer-near';
      final response = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/$endpoint'),
        headers: _secureHeaders(token),
        body: json.encode({'order_id': orderId}),
      ).timeout(const Duration(seconds: 12));
      final decoded = json.decode(response.body);
      return decoded is Map<String, dynamic>
          ? decoded
          : {'success': false, 'message': 'رد غير صالح من السيرفر'};
    } catch (e) {
      return {'success': false, 'message': 'تعذر الاتصال بالسيرفر لإرسال التنبيه'};
    }
  }

  static Future<Map<String, dynamic>> getDriverConnectionHealth(String token) async {
    try {
      final response = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/connection-health'),
        headers: _secureNoCacheHeaders(token),
      ).timeout(const Duration(seconds: 7));
      final decoded = json.decode(response.body);
      return decoded is Map<String, dynamic>
          ? decoded
          : {'success': false, 'message': 'رد غير صالح من السيرفر'};
    } catch (e) {
      return {'success': false, 'message': 'تعذر الاتصال بسيرفر بيتي'};
    }
  }

  static Future<Map<String, dynamic>> acceptDeliveryV3(String t, String id, {int fee = 1}) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/accept'),
        headers: _secureHeaders(t),
        body: json.encode({
          'order_id': id,
          'fee': fee,
          'driver_post_id': id,
          'supports_batch': true,
        }),
      );

      final decodedBody = json.decode(res.body);
      print("🔥 [API DEBUG] رد السيرفر على قبول الطلب: $decodedBody");
      return decodedBody;
    } catch (e) {
      print("❌ [API DEBUG] خطأ استثناء (Exception) في قبول الطلب: $e");
      return {
        'success': false,
        'code': 'NETWORK_UNCERTAIN',
        'message': 'تعذر التأكد من نتيجة قبول الطلب بسبب الاتصال. جار التحقق من الطلبات النشطة.'
      };
    }
  }

  static Future<List<dynamic>> getMyActiveDeliveriesList(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/my-active-delivery'),
        headers: _secureHeaders(t),
      );
      if (res.statusCode == 200) {
        final d = json.decode(res.body);
        if (d['success'] == true) {
          if (d['active_deliveries'] != null) {
            return d['active_deliveries'];
          } else if (d['delivery_order'] != null) {
            return [d['delivery_order']];
          }
        }
      }
    } catch (_) {}
    return [];
  }

  static Future<Map<String, dynamic>?> getMyActiveDelivery(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/my-active-delivery'),
        headers: _secureHeaders(t),
      );
      if (res.statusCode == 200) {
        final d = json.decode(res.body);
        if (d['success'] == true) return d['delivery_order'];
      }
    } catch (_) {}
    return null;
  }

  static Future<http.Response> updateDeliveryStatus(String t, String id, String s) => http.post(
    Uri.parse('$baseUrl/taxi/v3/delivery/update-status'),
    headers: _secureHeaders(t),
    body: json.encode({'order_id': id, 'status': s}),
  );

  static Future<void> updateDriverLocation(String t, double lat, double lng) async {
    try {
      await http.post(
        Uri.parse('$baseUrl/taxi/v3/driver/update-location'),
        headers: _secureHeaders(t),
        body: json.encode({'lat': lat, 'lng': lng}),
      );
    } catch (_) {}
  }

  static Future<int> getPoints(String t) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/hub?_t=$timestamp'),
        headers: _secureNoCacheHeaders(t),
      );

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          final val = data['data']['wallet_balance'];
          if (val is int) return val;
          if (val is double) return val.toInt();
          if (val is String) {
            return int.tryParse(val.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
          }
        }
      }
    } catch (e) {
      print("❌ Error: $e");
    }
    return 0;
  }

  static Future<List<dynamic>> getHistoryV3(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/history'),
        headers: _secureHeaders(t),
      );
      if (res.statusCode == 200) {
        final d = json.decode(res.body);
        return d['history'] ?? [];
      }
    } catch (_) {}
    return [];
  }

  static Future<Map<String, dynamic>> getDriverEarnings(String t) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/earnings?_t=$timestamp'),
        headers: _secureNoCacheHeaders(t),
      );

      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
      return {'success': false, 'message': 'خطأ في السيرفر'};
    } catch (e) {
      print("Error fetching earnings: $e");
      return {'success': false, 'message': 'فشل الاتصال'};
    }
  }
}
// =============================================================================
// 🎨 شاشة الفحص الأولى (عصري وحديث)
// =============================================================================
class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  AuthResult? _auth;
  bool _isLoading = true;
  bool _hasBalance = false;

  @override
  void initState() {
    super.initState();
    _initializeApp();

    // ✅ إضافة مستمع لتحديث الشاشة تلقائياً عند تغير الرصيد
    BalanceManager.balanceNotifier.addListener(_onBalanceChanged);
  }

  // دالة جديدة للتعامل مع تغير الرصيد
  void _onBalanceChanged() {
    if (mounted) {
      setState(() {
        _hasBalance = BalanceManager.hasBalance;
      });
      print("🔄 [AuthGate] Balance changed: $_hasBalance");
    }
  }

  @override
  void dispose() {
    // ✅ تنظيف المستمع لمنع تسرب الذاكرة
    BalanceManager.balanceNotifier.removeListener(_onBalanceChanged);
    super.dispose();
  }

  Future<void> _initializeApp() async {
    try {
      // 1. تسجيل الدخول المجهول (سريع جداً)
      if (fb_auth.FirebaseAuth.instance.currentUser == null) {
        try {
          await fb_auth.FirebaseAuth.instance.signInAnonymously().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }

      // 2. جلب بيانات التخزين المحلي
      final storedAuth = await ApiService.getStoredAuthData();
      if (storedAuth == null) {
        if (mounted) setState(() {
          _auth = null;
          _isLoading = false;
        });
        return;
      }

      // 3. 🔥 الفحص المركزي للرصيد (قبل عرض أي شاشة)
      _hasBalance = await BalanceManager.initialize(storedAuth.token);

      // ✅✅✅ 4. تحديث FCM Token فوراً (مع معالجة الأخطاء والتسجيل) ✅✅✅
      try {
        final fcm = await NotificationService.getFcmToken();
        if (fcm != null && fcm.isNotEmpty) {
          // تحديث التوكن في السيرفر مع الانتظار للتأكد من النجاح
          await ApiService.updateFcmToken(storedAuth.token, fcm);
          print("✅ [AuthGate] FCM Token updated successfully: ${fcm.substring(0, 20)}...");
        } else {
          print("⚠️ [AuthGate] FCM Token is null or empty, will retry later");
        }
      } catch (e) {
        print("❌ [AuthGate] Failed to update FCM Token: $e");
        // لا نوقف التطبيق إذا فشل تحديث التوكن
      }

      // 5. تخزين بيانات المصادقة وتحديث الواجهة
      if (mounted) setState(() {
        _auth = storedAuth;
        _isLoading = false;
      });

    } catch (e) {
      print("AuthGate initialization error: $e");
      if (mounted) setState(() {
        _auth = null;
        _isLoading = false;
      });
    }
  }

  void _recharge() {
    launchUrl(
      Uri.parse("https://wa.me/+9647854076931"),
      mode: LaunchMode.externalApplication,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 🔥 شاشة فحص عصري وحديث
    if (_isLoading) {
      return Scaffold(
        body: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF667eea), Color(0xFF764ba2), Color(0xFFf093fb)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                // 🔥 Spinner حديث ومتطور
                Container(
                  width: 120,
                  height: 120,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Colors.white, Colors.white.withOpacity(0.8)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Colors.white.withOpacity(0.4),
                        blurRadius: 20,
                        spreadRadius: 5,
                      ),
                    ],
                  ),
                  child: Center(
                    child: SizedBox(
                      width: 80,
                      height: 80,
                      child: CircularProgressIndicator(
                        valueColor: AlwaysStoppedAnimation<Color>(
                          const Color(0xFF667eea),
                        ),
                        strokeWidth: 4,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 40),
                // 🔥 نص عصري
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 30, vertical: 15),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: Colors.white.withOpacity(0.3),
                      width: 2,
                    ),
                  ),
                  child: const Text(
                    'جارٍ فحص حسابك...\nانتظر لحظات',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'Cairo',
                      height: 1.5,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 20),
                // 🔥 مؤشر تقدم بصري
                Container(
                  width: 200,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                  child: LinearProgressIndicator(
                    backgroundColor: Colors.transparent,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      Colors.white.withOpacity(0.8),
                    ),
                  ),
                ),
                const SizedBox(height: 30),
                Text(
                  'نعمل على توفير أفضل تجربة لك',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.7),
                    fontSize: 14,
                    fontFamily: 'Cairo',
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // حالة 1: لا يوجد بيانات اعتماد
    if (_auth == null) return const DriverAuthGate();

    // حالة 2: الحساب غير معتمد
    if (_auth!.driverStatus != 'approved')
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.access_time, size: 60, color: Colors.orange),
              const SizedBox(height: 20),
              const Text("الحساب قيد المراجعة"),
              const SizedBox(height: 20),
              TextButton(
                onPressed: () async {
                  await ApiService.logout();
                  setState(() => _auth = null);
                },
                child: const Text("خروج"),
              )
            ],
          ),
        ),
      );

    // 🔥 حالة 3: الرصيد = 0 → شاشة الإيقاف الفوري
    // ✅ الآن: إذا تغير الرصيد، _onBalanceChanged ستعيد بناء الشاشة فوراً
    if (!_hasBalance) {
      return ZeroBalanceLockScreen(
        token: _auth!.token,
        onRecharge: _recharge,
      );
    }

    // 🔥 حالة 4: كل شيء طبيعي → الواجهة الرئيسية
    return MainDeliveryLayout(
      authResult: _auth!,
      onLogout: () async {
        await ApiService.logout();
        setState(() => _auth = null);
      },
    );
  }
}













// =============================================================================
// 💬 شاشة الدردشة الفورية المُحسنة (نظام المستند الواحد - لتوفير استهلاك Firebase)
// =============================================================================
class DriverChatPage extends StatefulWidget {
  final String orderId;
  final String customerName;
  final String driverId;
  final String driverName;
  final String? customerFcmToken; // لم نعد نعتمد عليه للإرسال، السيرفر سيتولى ذلك

  const DriverChatPage({
    super.key,
    required this.orderId,
    required this.customerName,
    required this.driverId,
    required this.driverName,
    this.customerFcmToken,
  });

  @override
  State<DriverChatPage> createState() => _DriverChatPageState();
}

class _DriverChatPageState extends State<DriverChatPage> {
  final TextEditingController _msgController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  bool _isSending = false;

  Future<void> _sendMessage() async {
    final text = _msgController.text.trim();
    if (text.isEmpty) return;

    setState(() => _isSending = true);

    final cleanOrderId = widget.orderId.trim();
    final chatDoc = FirebaseFirestore.instance.collection('OrdersChat').doc(cleanOrderId);
    final messageData = {
      'text': text,
      'senderId': widget.driverId,
      'senderName': widget.driverName,
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    };

    try {
      // تحديث المستند بإضافة الرسالة للمصفوفة (يحسب كعملية كتابة واحدة فقط)
      await chatDoc.set({
        'messages': FieldValue.arrayUnion([messageData]),
        'order_id': cleanOrderId,
        'last_updated': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      _msgController.clear();

      // النزول لأسفل القائمة بسلاسة
      if (_scrollController.hasClients) {
        _scrollController.animateTo(0.0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
      }

      // 🔥 إرسال الإشعار للزبون عبر سيرفر بيتي (التوجيه الذكي للسيرفر)
      String notifyUrl = 'https://re.beytei.com/wp-json/beytei-chat/v1/notify';

      http.post(
        Uri.parse(notifyUrl),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'target': 'customer', // 👈 نخبر السيرفر أن الهدف هو الزبون
          'sender_name': widget.driverName,
          'message': text,
          'order_id': cleanOrderId,
        }),
      ).then((response) {
        if (response.statusCode == 200) {
          print("✅ تم إرسال طلب إشعار الدردشة للسيرفر بنجاح");
        } else {
          print("⚠️ فشل إرسال الإشعار من السيرفر: ${response.body}");
        }
      }).catchError((e) {
        print("❌ خطأ في الاتصال بسيرفر الإشعارات: $e");
      });

    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('فشل الإرسال: $e'), backgroundColor: Colors.red));
      }
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  String _formatTime(int? epoch) {
    if (epoch == null) return '';
    final date = DateTime.fromMillisecondsSinceEpoch(epoch);
    return DateFormat('hh:mm a').format(date);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F7FA), // لون خلفية عصري ومريح
      appBar: AppBar(
        title: Row(
          children: [
            Stack(
              children: [
                const CircleAvatar(
                  backgroundColor: Colors.white24,
                  child: Icon(Icons.person, color: Colors.white),
                ),
                Positioned(
                  bottom: 0,
                  right: 0,
                  child: Container(
                    width: 12, height: 12,
                    decoration: BoxDecoration(color: Colors.green, shape: BoxShape.circle, border: Border.all(color: Colors.indigo, width: 2)),
                  ),
                )
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.customerName, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  Text("طلب #${widget.orderId.trim()}", style: const TextStyle(fontSize: 12, color: Colors.white70)),
                ],
              ),
            ),
          ],
        ),
        backgroundColor: Colors.indigo,
        elevation: 0,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(bottom: Radius.circular(20))),
      ),
      body: Column(
        children: [
          // 📜 منطقة عرض الرسائل
          Expanded(
            child: StreamBuilder<DocumentSnapshot>(
              stream: FirebaseFirestore.instance.collection('OrdersChat').doc(widget.orderId.trim()).snapshots(),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }

                if (!snapshot.hasData || !snapshot.data!.exists) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.chat_bubble_outline, size: 80, color: Colors.grey.shade300),
                        const SizedBox(height: 15),
                        Text('ابدأ الدردشة مع الزبون الآن', style: TextStyle(color: Colors.grey.shade500, fontSize: 16)),
                      ],
                    ),
                  );
                }

                final data = snapshot.data!.data() as Map<String, dynamic>;
                List<dynamic> messages = data['messages'] ?? [];

                // ترتيب الرسائل من الأحدث للأقدم
                messages.sort((a, b) => (b['timestamp'] as int).compareTo(a['timestamp'] as int));

                return ListView.builder(
                  reverse: true,
                  controller: _scrollController,
                  padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 20),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final msg = messages[index] as Map<String, dynamic>;
                    final isMe = msg['senderId'] == widget.driverId;
                    return _buildMessageBubble(msg, isMe);
                  },
                );
              },
            ),
          ),

          // ⌨️ منطقة إدخال النص العصرية
          Container(
            padding: const EdgeInsets.only(left: 10, right: 10, bottom: 20, top: 10),
            decoration: BoxDecoration(
              color: Colors.white,
              boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 15, offset: const Offset(0, -5))],
              borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
            ),
            child: SafeArea(
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _msgController,
                      decoration: InputDecoration(
                        hintText: 'اكتب رسالة...',
                        hintStyle: TextStyle(color: Colors.grey.shade400),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(30), borderSide: BorderSide.none),
                        filled: true,
                        fillColor: Colors.grey.shade100,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                      ),
                      maxLines: null,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _sendMessage(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  GestureDetector(
                    onTap: _isSending ? null : _sendMessage,
                    child: Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(colors: [Colors.indigo, Colors.indigoAccent]),
                        shape: BoxShape.circle,
                        boxShadow: [BoxShadow(color: Colors.indigo.withOpacity(0.3), blurRadius: 8, offset: const Offset(0, 4))],
                      ),
                      child: _isSending
                          ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                          : const Icon(Icons.send_rounded, color: Colors.white, size: 24),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // 💬 تصميم فقاعة الرسالة
  Widget _buildMessageBubble(Map<String, dynamic> msg, bool isMe) {
    return Align(
      alignment: isMe ? Alignment.centerLeft : Alignment.centerRight,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
        decoration: BoxDecoration(
          gradient: isMe
              ? const LinearGradient(colors: [Colors.indigo, Color(0xFF5C6BC0)])
              : const LinearGradient(colors: [Colors.white, Colors.white]),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(20),
            topRight: const Radius.circular(20),
            bottomLeft: Radius.circular(isMe ? 0 : 20),
            bottomRight: Radius.circular(isMe ? 20 : 0),
          ),
          boxShadow: [
            BoxShadow(
                color: isMe ? Colors.indigo.withOpacity(0.2) : Colors.black.withOpacity(0.05),
                blurRadius: 8,
                offset: const Offset(0, 3)
            )
          ],
        ),
        child: Column(
          crossAxisAlignment: isMe ? CrossAxisAlignment.start : CrossAxisAlignment.end,
          children: [
            Text(
              msg['text'] ?? '',
              style: TextStyle(color: isMe ? Colors.white : Colors.black87, fontSize: 16, height: 1.3),
            ),
            const SizedBox(height: 6),
            Text(
              _formatTime(msg['timestamp'] as int?),
              style: TextStyle(color: isMe ? Colors.white70 : Colors.grey.shade500, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }
}










// =============================================================================
// شاشة إيقاف الحساب عند 0 نقاط (محسّنة وصحيحة)
// =============================================================================
// شاشة إيقاف الحساب عند 0 نقاط (مع زر تسجيل الخروج)
// =============================================================================
class ZeroBalanceLockScreen extends StatefulWidget {
  final String token;
  final VoidCallback onRecharge;
  const ZeroBalanceLockScreen({super.key, required this.token, required this.onRecharge});

  @override
  State<ZeroBalanceLockScreen> createState() => _ZeroBalanceLockScreenState();
}

class _ZeroBalanceLockScreenState extends State<ZeroBalanceLockScreen> {
  @override
  void initState() {
    super.initState();
    BalanceManager.balanceNotifier.addListener(_autoUnlock);
  }

  void _autoUnlock() {
    if (BalanceManager.current > 0 && mounted) {
      BalanceManager.balanceNotifier.removeListener(_autoUnlock);
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const AuthGate()),
            (route) => false,
      );
    }
  }

  @override
  void dispose() {
    BalanceManager.balanceNotifier.removeListener(_autoUnlock);
    super.dispose();
  }

  Future<void> _refreshBalance(BuildContext context) async {
    try {
      bool success = await BalanceManager.refresh();
      await Future.delayed(const Duration(milliseconds: 500));

      if (!context.mounted) return;

      if (success) {
        if (BalanceManager.hasBalance) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("✅ تم تحديث المحفظة بنجاح!"), backgroundColor: Colors.green),
          );
          Navigator.pushAndRemoveUntil(
            context,
            MaterialPageRoute(builder: (_) => const AuthGate()),
                (route) => false,
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("⚠️ الرصيد الفعلي لا يزال صفر. يرجى الشحن."), backgroundColor: Colors.orange),
          );
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("❌ فشل الاتصال بالسيرفر. تأكد من جودة الإنترنت وحاول مجدداً."), backgroundColor: Colors.red),
        );
      }
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("❌ حدث خطأ: ${e.toString()}"), backgroundColor: Colors.red),
      );
    }
  }

  // ✅ الدالة الجديدة لتسجيل الخروج
  Future<void> _logout(BuildContext context) async {
    await ApiService.logout(); // مسح البيانات من الذاكرة المحلية
    if (context.mounted) {
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const AuthGate()),
            (route) => false, // إزالة جميع الشاشات السابقة والعودة لبوابة الدخول
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(colors: [Color(0xFF667eea), Color(0xFF764ba2), Color(0xFFf093fb)], begin: Alignment.topLeft, end: Alignment.bottomRight),
        ),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.credit_card, size: 80, color: Colors.white),
              const SizedBox(height: 20),
              Text('رصيدك ${BalanceManager.current} نقطة', style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
              const SizedBox(height: 30),
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.1), borderRadius: BorderRadius.circular(15)),
                child: Column(
                  children: [
                    const Text("لقد نفذت نقاطك", style: TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 10),
                    const Text("للاستمرار في قبول الطلبات، عليك شحن محفظتك", textAlign: TextAlign.center, style: TextStyle(color: Colors.white, fontSize: 16)),
                    const SizedBox(height: 20),
                    OutlinedButton.icon(
                      onPressed: widget.onRecharge,
                      icon: const Icon(Icons.phone, color: Colors.green),
                      label: const Text("شحن عبر واتساب", style: TextStyle(color: Colors.white)),
                      style: OutlinedButton.styleFrom(side: const BorderSide(color: Colors.white, width: 2), padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), foregroundColor: Colors.white),
                    ),
                    const SizedBox(height: 15),

                    // زر التحديث
                    TextButton(
                      onPressed: () => _refreshBalance(context),
                      child: const Text("تم الشحن؟ اضغط للتحديث", style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                    ),

                    const Divider(color: Colors.white30, thickness: 1, height: 20),

                    // توزيع البوسترات لا يتطلب رصيد نقاط طلبات الدلفري.
                    TextButton.icon(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const PosterWorkerAccessPage()),
                      ),
                      icon: const Icon(Icons.map_outlined, color: Colors.white),
                      label: const Text('توزيع البوسترات — حساب مستقل',
                          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                    // ✅ زر تسجيل الخروج الجديد
                    TextButton.icon(
                      onPressed: () => _logout(context),
                      icon: const Icon(Icons.logout, color: Colors.redAccent, size: 20),
                      label: const Text("تسجيل الخروج", style: TextStyle(color: Colors.redAccent, fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// AUTH SYSTEM
// =============================================================================
class DriverAuthGate extends StatefulWidget {
  const DriverAuthGate({super.key});

  @override
  State<DriverAuthGate> createState() => _DriverAuthGateState();
}

class _DriverAuthGateState extends State<DriverAuthGate> {
  bool _isLogin = true;
  void _toggle() => setState(() => _isLogin = !_isLogin);

  void _onSuccess(AuthResult a) {
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => MainDeliveryLayout(
          authResult: a,
          onLogout: () async {
            await ApiService.logout();
            setState(() {});
          },
        ),
      ),
          (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) =>
      _isLogin ? DriverLogin(onToggle: _toggle, onSuccess: _onSuccess) : DriverRegisterV3(onToggle: _toggle);
}

class DriverLogin extends StatefulWidget {
  final VoidCallback onToggle;
  final Function(AuthResult) onSuccess;
  const DriverLogin({super.key, required this.onToggle, required this.onSuccess});

  @override
  State<DriverLogin> createState() => _DriverLoginState();
}

class _DriverLoginState extends State<DriverLogin> {
  final p = TextEditingController(), pass = TextEditingController();
  bool _load = false;

  Future<void> _go() async {
    setState(() => _load = true);

    try {
      final res = await ApiService.login(p.text, pass.text);

      setState(() => _load = false);

      if (res['success'] == true) {
        final a = AuthResult.fromJson(res);

        if (true) { // تم الإلغاء لأن لارافل يتعامل مع السائقين حصراً {
          // 1. حفظ بيانات المصادقة محلياً
          await ApiService.storeAuthData(a);

          // ✅✅✅ 2. تحديث FCM Token فوراً بعد تسجيل الدخول (مع معالجة الأخطاء) ✅✅✅
          try {
            final fcm = await NotificationService.getFcmToken();

            if (fcm != null && fcm.isNotEmpty) {
              // استخدام await لضمان اكتمال التحديث قبل المتابعة
              await ApiService.updateFcmToken(a.token, fcm);
              print("✅ [Login] FCM Token updated successfully: ${fcm.substring(0, 20)}...");
            } else {
              print("⚠️ [Login] FCM Token is null or empty, will retry on next app start");
            }
          } catch (e) {
            // لا نوقف التطبيق إذا فشل تحديث التوكن، لكن نسجل الخطأ
            print("❌ [Login] Failed to update FCM Token: $e");
          }

          // 3. الانتقال للشاشة الرئيسية
          widget.onSuccess(a);

        } else {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('ليس حساب سائق'))
          );
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(res['message'] ?? 'فشل تسجيل الدخول'))
        );
      }
    } catch (e) {
      setState(() => _load = false);
      print("❌ [Login] Exception: $e");
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('حدث خطأ: ${e.toString()}'))
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.local_shipping, size: 80, color: Colors.indigo),
            const SizedBox(height: 30),
            TextField(
              controller: p,
              decoration: const InputDecoration(labelText: "رقم الهاتف", prefixIcon: Icon(Icons.phone)),
              keyboardType: TextInputType.phone,
            ),
            const SizedBox(height: 15),
            TextField(
              controller: pass,
              decoration: const InputDecoration(labelText: "كلمة المرور", prefixIcon: Icon(Icons.lock)),
              obscureText: true,
            ),
            const SizedBox(height: 30),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _load ? null : _go,
                child: _load
                    ? const CircularProgressIndicator(color: Colors.white)
                    : const Text("دخول"),
              ),
            ),
            TextButton(
                onPressed: widget.onToggle,
                child: const Text("ليس لديك حساب؟ سجل الآن")
            ),
            const Divider(height: 28),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const PosterWorkerAccessPage(),
                ),
              ),
              icon: const Icon(Icons.route_outlined),
              label: const Text('توزيع البوسترات — تسجيل أو دخول مستقل'),
            ),
          ],
        ),
      ),
    );
  }
}
class DriverRegisterV3 extends StatefulWidget {
  final VoidCallback onToggle;
  const DriverRegisterV3({super.key, required this.onToggle});

  @override
  State<DriverRegisterV3> createState() => _DriverRegisterV3State();
}

class _DriverRegisterV3State extends State<DriverRegisterV3> {
  final _formKey = GlobalKey<FormState>();
  final name = TextEditingController(),
      phone = TextEditingController(),
      pass = TextEditingController(),
      model = TextEditingController(),
      color = TextEditingController();
  String vType = 'Car';
  XFile? imgReg, imgId, imgSelfie, imgRes;
  bool _load = false;
  final ImagePicker _picker = ImagePicker();

  Future<void> _pick(String type) async {
    final f = await _picker.pickImage(
      source: type == 'selfie' ? ImageSource.camera : ImageSource.gallery,
      imageQuality: 60,
    );
    if (f != null)
      setState(() {
        if (type == 'reg') imgReg = f;
        if (type == 'id') imgId = f;
        if (type == 'selfie') imgSelfie = f;
        if (type == 'res') imgRes = f;
      });
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (imgReg == null || imgId == null || imgSelfie == null || imgRes == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يجب رفع جميع الصور الأربعة')));
      return;
    }
    setState(() => _load = true);
    final fields = {
      'name': name.text,
      'phone': phone.text,
      'password': pass.text,
      'vehicle_type': vType,
      'car_model': model.text,
      'car_color': color.text
    };
    final files = {
      'vehicle_registration_image': imgReg!,
      'personal_id_image': imgId!,
      'selfie_image': imgSelfie!,
      'residence_card_image': imgRes!
    };
    final res = await ApiService.registerDriverV3(fields, files);
    setState(() => _load = false);
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('تم التسجيل بنجاح! انتظر الموافقة.'),
        backgroundColor: Colors.green,
      ));
      widget.onToggle();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(res['message'] ?? 'فشل'),
        backgroundColor: Colors.red,
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("تسجيل سائق جديد (V3)")),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Form(
          key: _formKey,
          child: Column(
            children: [
              TextFormField(
                controller: name,
                decoration: const InputDecoration(labelText: "الاسم الكامل"),
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: phone,
                decoration: const InputDecoration(labelText: "الهاتف"),
                keyboardType: TextInputType.phone,
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: pass,
                decoration: const InputDecoration(labelText: "كلمة المرور"),
                obscureText: true,
                validator: (v) => v!.length < 6 ? "قصيرة جداً" : null,
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField(
                value: vType,
                items: const [
                  DropdownMenuItem(value: 'Car', child: Text('دراجة')),
                  DropdownMenuItem(value: 'Tuktuk', child: Text('تكتك')),
                ],
                onChanged: (v) => setState(() => vType = v!),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: model,
                decoration: const InputDecoration(labelText: "موديل المركبة"),
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: color,
                decoration: const InputDecoration(labelText: "اللون"),
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 20),
              const Text(
                "المستمسكات المطلوبة",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 10),
              GridView.count(
                shrinkWrap: true,
                crossAxisCount: 2,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.5,
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  _imgBtn("السنوية", imgReg, () => _pick('reg')),
                  _imgBtn("الهوية", imgId, () => _pick('id')),
                  _imgBtn("السيلفي", imgSelfie, () => _pick('selfie')),
                  _imgBtn("بطاقة السكن", imgRes, () => _pick('res')),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _load ? null : _submit,
                  child: _load ? const CircularProgressIndicator(color: Colors.white) : const Text("إرسال الطلب"),
                ),
              ),
              TextButton(onPressed: widget.onToggle, child: const Text("لديك حساب؟ سجل دخول")),
            ],
          ),
        ),
      ),
    );
  }

  Widget _imgBtn(String t, XFile? f, VoidCallback tap) => InkWell(
    onTap: tap,
    child: Container(
      decoration: BoxDecoration(
        color: f != null ? Colors.green[100] : Colors.grey[200],
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.grey),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            f != null ? Icons.check_circle : Icons.camera_alt,
            color: f != null ? Colors.green : Colors.grey,
          ),
          Text(t),
        ],
      ),
    ),
  );
}

// =============================================================================
// MAIN LAYOUT
// =============================================================================
// =============================================================================
// MAIN LAYOUT
// =============================================================================
// =============================================================================
// MAIN LAYOUT - الإصدار النهائي (مع orderRefreshCounter)
// =============================================================================

class DriverActiveOrdersPager extends StatelessWidget {
  final List<dynamic> orders;
  final AuthResult authResult;
  final VoidCallback onDeliveryFinished;
  final VoidCallback onDataChanged;
  final VoidCallback onGoToAvailableOrders;

  const DriverActiveOrdersPager({
    super.key,
    required this.orders,
    required this.authResult,
    required this.onDeliveryFinished,
    required this.onDataChanged,
    required this.onGoToAvailableOrders,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        PageView.builder(
          itemCount: orders.length,
          itemBuilder: (context, index) {
            return DriverCurrentDeliveryScreen(
              key: ValueKey('active_order_${orders[index]['id']}'),
              initialDelivery: orders[index],
              authResult: authResult,
              onDeliveryFinished: onDeliveryFinished,
              onDataChanged: onDataChanged,
            );
          },
        ),

        // مؤشر يوضح للمندوب أنه يمتلك أكثر من طلب
        if (orders.length > 1)
          Positioned(
            top: 10,
            left: 0,
            right: 0,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(orders.length, (index) => Container(
                margin: const EdgeInsets.symmetric(horizontal: 4),
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.indigo.withOpacity(0.8),
                  border: Border.all(color: Colors.white, width: 2),
                ),
              )),
            ),
          ),

        // زر إضافي للعودة لشاشة الطلبات المتاحة إذا أراد دمج طلب آخر
        if (orders.length < 3) // بناءً على الحد الأقصى
          Positioned(
            bottom: 20,
            left: 20,
            child: FloatingActionButton.extended(
              onPressed: onGoToAvailableOrders,
              backgroundColor: Colors.amber,
              icon: const Icon(Icons.add_shopping_cart, color: Colors.black87),
              label: const Text("دمج طلب", style: TextStyle(color: Colors.black87, fontWeight: FontWeight.bold)),
            ),
          ),
      ],
    );
  }
}
// =============================================================================
// الشاشة الرئيسية للمندوب (Main Delivery Layout) - الإصدار النهائي
// =============================================================================
class MainDeliveryLayout extends StatefulWidget {
  final AuthResult authResult;
  final VoidCallback onLogout;

  const MainDeliveryLayout({
    super.key,
    required this.authResult,
    required this.onLogout,
  });

  @override
  State<MainDeliveryLayout> createState() => _MainDeliveryLayoutState();
}

class _MainDeliveryLayoutState extends State<MainDeliveryLayout> with WidgetsBindingObserver {
  int _idx = 0;
  List<dynamic> _activeOrders = [];
  Timer? _locationTimer;
  bool _isRefreshingOrders = false;
  bool _isViewingAvailableWhileActive = false;
  Map<String, dynamic>? _realCompetitionSummary;
  DateTime? _lastCompetitionRead;
  bool _competitionLoading = false;

  static const _deliveriesKey = ValueKey('deliveries_screen');
  static const _earningsKey = ValueKey('earnings_screen');
  static const _historyKey = ValueKey('history_screen');
  static const _pointsKey = ValueKey('points_screen');
  static const _currentDeliveryKey = ValueKey('current_delivery_screen');

  @override
  void initState() {
    super.initState();
    print("🔹 [MAIN-LAYOUT] initState: تهيئة الواجهة الرئيسية");

    // إضافة مراقب دورة حياة التطبيق
    WidgetsBinding.instance.addObserver(this);

    _chk();
    _loadCompetitionSummary();
    _startLocationTracking();
    orderRefreshCounter.addListener(_handleGlobalRefresh);

    // 🔥 فحص حالة الاتصال عند الدخول وإظهار التنبيه إذا كان مغلقاً
    _checkInitialOnlineStatus();
  }

  @override
  void dispose() {
    _locationTimer?.cancel();
    orderRefreshCounter.removeListener(_handleGlobalRefresh);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // 🔥 التنبيه عند الدخول إذا كان السائق غير متصل
  Future<void> _checkInitialOnlineStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final isOnline = prefs.getBool('driver_is_online') ?? true;

    if (!isOnline && mounted) {
      Future.delayed(const Duration(milliseconds: 800), () {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Row(
                children: [
                  Icon(Icons.wifi_off, color: Colors.white, size: 28),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'أنت غير متصل حالياً!\nقم بتفعيل زر "متصل" في الأعلى لاستقبال الطلبات الجديدة.',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                    ),
                  ),
                ],
              ),
              backgroundColor: Colors.orange.shade800,
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 6),
              margin: const EdgeInsets.only(bottom: 100, left: 20, right: 20),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
            ),
          );
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      print("📱 [APP] عاد التطبيق للواجهة (استيقظ)! جاري التحديث التلقائي...");
      orderRefreshCounter.value++;
      _loadCompetitionSummary();
    }
  }

  void _handleGlobalRefresh() {
    if (mounted) _chk();
  }

  void _startLocationTracking() {
    _locationTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (_activeOrders.isNotEmpty && _idx == 0) {
        try {
          final position = await geolocator.Geolocator.getCurrentPosition(
            desiredAccuracy: geolocator.LocationAccuracy.high,
          );
          ApiService.updateDriverLocation(widget.authResult.token, position.latitude, position.longitude);
        } catch (_) {}
      }
    });
  }

  Future<void> _chk() async {
    final orders = await ApiService.getMyActiveDeliveriesList(widget.authResult.token);
    if (mounted) {
      if (_activeOrders.isEmpty && orders.isEmpty) return;
      setState(() {
        _activeOrders = orders;
        if (_activeOrders.isEmpty) {
          _isViewingAvailableWhileActive = false;
        }
      });
    }
  }

  void _onDeliveryAccepted(Map<String, dynamic> order) {
    setState(() {
      _isViewingAvailableWhileActive = false;
      _idx = 0;
    });
    _chk();
    BalanceManager.refresh();
  }

  void _handleDeliveryFinished() {
    _chk();
    BalanceManager.refresh();
    orderRefreshCounter.value++;
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      // الصفحة الأولى: الطلبات
      (_activeOrders.isNotEmpty && !_isViewingAvailableWhileActive)
          ? DriverActiveOrdersPager(
        key: _currentDeliveryKey,
        orders: _activeOrders,
        authResult: widget.authResult,
        onDeliveryFinished: _handleDeliveryFinished,
        onDataChanged: _chk,
        onGoToAvailableOrders: () {
          setState(() => _isViewingAvailableWhileActive = true);
        },
      )
          : Column(
        children: [
          // 🔥 هنا يتم عرض مفتاح الاتصال العصري + الرصيد في الأعلى بشكل أنيق
          ModernOnlineToggle(token: widget.authResult.token),
          _buildCompactBalanceHeader(),
          _buildCompetitionSummaryHeader(),
          // حساب بوسترات مستقل، لا يستخدم توكن الطلبات أو محفظة الدلفري.
          const PosterDistributionEntry(),

          Expanded(
            child: Stack(
              children: [
                DriverAvailableDeliveriesV3Screen(
                  key: _deliveriesKey,
                  authResult: widget.authResult,
                  activeOrdersCount: _activeOrders.length,
                  onDeliveryAccepted: _onDeliveryAccepted,
                  onRefresh: _chk,
                ),
                if (_isViewingAvailableWhileActive)
                  Positioned(
                    bottom: 20,
                    right: 20,
                    child: FloatingActionButton.extended(
                      onPressed: () => setState(() => _isViewingAvailableWhileActive = false),
                      backgroundColor: Colors.indigo,
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      label: const Text(
                        "العودة لطلباتي",
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),

      // الصفحات الأخرى
      EarningsTab(key: _earningsKey, token: widget.authResult.token),
      HistoryTabV3(
        key: _historyKey,
        token: widget.authResult.token,
        onOpenActive: (order) {
          setState(() {
            if (!_activeOrders.any((o) => o['id'] == order['id'])) {
              _activeOrders.add(order);
            }
            _isViewingAvailableWhileActive = false;
            _idx = 0;
          });
        },
      ),
      PointsTab(key: _pointsKey, token: widget.authResult.token, onLogout: widget.onLogout),
    ];

    return Scaffold(
      backgroundColor: Colors.grey.shade50, // خلفية عامة أنيقة
      appBar: AppBar(
        title: Text(
          _idx == 0
              ? ((_activeOrders.isNotEmpty && !_isViewingAvailableWhileActive)
              ? "طلبات جارية (${_activeOrders.length})"
              : "الطلبات المتاحة")
              : (_idx == 1 ? "أرباحي" : (_idx == 2 ? "السجل" : "حسابي")),
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        centerTitle: true,
        elevation: 0,
        actions: [
          if (_idx == 0 && (_activeOrders.isEmpty || _isViewingAvailableWhileActive))
            IconButton(
              icon: _isRefreshingOrders
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                  : const Icon(Icons.refresh),
              onPressed: () async {
                setState(() => _isRefreshingOrders = true);
                orderRefreshCounter.value++;
                await Future.delayed(const Duration(seconds: 2));
                if (mounted) setState(() => _isRefreshingOrders = false);
              },
            ),
          if (_idx != 0 || (_activeOrders.isNotEmpty && !_isViewingAvailableWhileActive))
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: () {
                if (_idx == 0) _chk();
              },
            ),
        ],
      ),
      body: pages[_idx],
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _idx,
        type: BottomNavigationBarType.fixed,
        selectedItemColor: Colors.indigo,
        unselectedItemColor: Colors.grey,
        backgroundColor: Colors.white,
        elevation: 10,
        onTap: (i) => setState(() => _idx = i),
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.home_rounded), label: "الرئيسية"),
          BottomNavigationBarItem(icon: Icon(Icons.account_balance_wallet_rounded), label: "أرباحي"),
          BottomNavigationBarItem(icon: Icon(Icons.history_rounded), label: "السجل"),
          BottomNavigationBarItem(icon: Icon(Icons.person_rounded), label: "حسابي"),
        ],
      ),
    );
  }

  Future<void> _loadCompetitionSummary() async {
    if (_competitionLoading) return;
    final now = DateTime.now();
    if (_lastCompetitionRead != null &&
        now.difference(_lastCompetitionRead!) < const Duration(minutes: 3)) return;
    _competitionLoading = true;
    _lastCompetitionRead = now;
    try {
      final response = await http.get(
        Uri.parse('https://de.beytei.com/api/driver/stats/performance'),
        headers: {'Authorization': 'Bearer ${widget.authResult.token}', 'Accept': 'application/json'},
      ).timeout(const Duration(seconds: 12));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (mounted && data is Map && data['success'] == true) {
          setState(() => _realCompetitionSummary = Map<String,dynamic>.from(data));
        }
      }
    } catch (_) {
      // Ranking is optional; never block live delivery actions on a failed read.
    } finally { _competitionLoading = false; }
  }

  Widget _buildCompetitionSummaryHeader() {
    final info = _realCompetitionSummary;
    final my = info?['my_data'] is Map ? info!['my_data'] as Map : <String,dynamic>{};
    final ratings = info?['ratings'] is Map ? info!['ratings'] as Map : <String,dynamic>{};
    final rank = (double.tryParse('${my['current_score'] ?? 0}') ?? 0) > 0
        ? (int.tryParse('${my['current_rank'] ?? 0}') ?? 0)
        : 0;
    final total = int.tryParse('${my['zone_driver_count'] ?? 0}') ?? 0;
    final stars = double.tryParse('${ratings['average'] ?? 0}') ?? 0.0;
    final ratedCount = int.tryParse('${ratings['total_count'] ?? 0}') ?? 0;
    return InkWell(
      onTap: () => Navigator.push(context,
          MaterialPageRoute(builder: (_) => const DriverPerformanceScreen())).then((_) => _loadCompetitionSummary()),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(color: Colors.white,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.amber.shade300)),
        child: Row(children: [
          const Icon(Icons.emoji_events, color: Colors.orange, size: 27),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('مركزك وتقييمك في منطقتك',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            Text(rank > 0 ? 'المركز #$rank من $total' : 'اضغط لمعرفة مركزك',
                style: const TextStyle(color: Colors.black54, fontSize: 12)),
          ])),
          const Icon(Icons.star, color: Colors.amber, size: 19),
          Text(ratedCount > 0 ? stars.toStringAsFixed(2) : '—',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
          const SizedBox(width: 6),
          const Icon(Icons.arrow_forward_ios, size: 14, color: Colors.grey),
        ]),
      ),
    );
  }

  // 🔥 ويدجت مصغر وأنيق لعرض الرصيد بجانب مفتاح الاتصال
  Widget _buildCompactBalanceHeader() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.indigo.shade50,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.indigo.shade100),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: const BoxDecoration(color: Colors.indigo, shape: BoxShape.circle),
            child: const Icon(Icons.stars_rounded, color: Colors.white, size: 18),
          ),
          const SizedBox(width: 10),
          const Text("رصيدك الحالي:", style: TextStyle(color: Colors.indigo, fontWeight: FontWeight.w600, fontSize: 14)),
          const SizedBox(width: 6),
          ValueListenableBuilder<int>(
            valueListenable: BalanceManager.balanceNotifier,
            builder: (context, balance, child) {
              return Text(
                '$balance نقطة',
                style: const TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold, fontSize: 16),
              );
            },
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// 🔥 ويدجت مفتاح الاتصال العصري والحديث (Modern Online Toggle)
// =============================================================================
class ModernOnlineToggle extends StatefulWidget {
  final String token;
  const ModernOnlineToggle({super.key, required this.token});

  @override
  State<ModernOnlineToggle> createState() => _ModernOnlineToggleState();
}

class _ModernOnlineToggleState extends State<ModernOnlineToggle> {
  bool _isOnline = true;
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _checkAndLoadStatus();
  }

  Future<void> _checkAndLoadStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final savedStatus = prefs.getBool('driver_is_online') ?? true;
    final lastToggleTime = prefs.getInt('last_toggle_time') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;

    // ⏱️ مدة 8 ساعات بالميلي ثانية
    const eightHoursInMillis = 28800000;

    if (savedStatus && (now - lastToggleTime > eightHoursInMillis)) {
      // إيقاف تلقائي بعد 8 ساعات
      await prefs.setBool('driver_is_online', false);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = false);
      await _updateServerStatus(false);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Row(
              children: [
                Icon(Icons.timer_off, color: Colors.white),
                SizedBox(width: 10),
                Expanded(child: Text('تم إيقاف استقبال الطلبات تلقائياً بعد 8 ساعات من العمل')),
              ],
            ),
            backgroundColor: Colors.blue,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else {
      setState(() => _isOnline = savedStatus);
    }
  }

  Future<void> _handleToggle(bool value) async {
    setState(() => _isLoading = true);

    // 1. إرسال الطلب للسيرفر أولاً والانتظار (لا نغير أي شيء محلياً حتى نوافق)
    final res = await ApiService.toggleDriverOnline(widget.token, value);

    setState(() => _isLoading = false);

    // 2. فحص النتيجة: هل وافق السيرفر؟
    if (res['success'] == true) {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;

      // ✅ الموافقة تمت: نحدث الذاكرة المحلية ولون الزر
      await prefs.setBool('driver_is_online', value);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = value);

      // إظهار رسالة النجاح
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(value ? Icons.wifi : Icons.wifi_off, color: Colors.white, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text(value ? 'أنت متاح الآن لاستقبال الطلبات' : 'تم إيقاف استقبال الطلبات مؤقتاً')),
              ],
            ),
            backgroundColor: value ? Colors.green.shade700 : Colors.grey.shade700,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
        );
      }
    } else {
      // ❌ الرفض: السيرفر رفض التغيير (الزر سيعود لحالته السابقة تلقائياً)
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.error_outline, color: Colors.white, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text('❌ فشل تغيير الحالة: ${res['message'] ?? 'تأكد من الإنترنت'}')),
              ],
            ),
            backgroundColor: Colors.red.shade800,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
        );
      }
    }
  }
  Future<void> _updateServerStatus(bool status) async {
    try {
      await ApiService.toggleDriverOnline(widget.token, status);
    } catch (e) {
      print("❌ [API] toggleDriverOnline Error: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: _isOnline ? Colors.green.withOpacity(0.15) : Colors.grey.withOpacity(0.1),
            blurRadius: 15,
            offset: const Offset(0, 5),
          ),
        ],
        border: Border.all(
          color: _isOnline ? Colors.green.shade300 : Colors.grey.shade200,
          width: 1.5,
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _isOnline ? Colors.green.shade50 : Colors.grey.shade100,
                  shape: BoxShape.circle,
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(
                      _isOnline ? Icons.wifi : Icons.wifi_off,
                      color: _isOnline ? Colors.green : Colors.grey,
                      size: 26,
                    ),
                    if (_isOnline)
                      Positioned(
                        right: 0,
                        top: 0,
                        child: Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: Colors.green,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _isOnline ? 'أنت متصل الآن' : 'غير متاح',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                      color: _isOnline ? Colors.green.shade800 : Colors.grey.shade700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _isOnline ? 'تستقبل إشعارات الطلبات الجديدة' : 'لن تصلك طلبات حتى تعيد التشغيل',
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                  ),
                ],
              ),
            ],
          ),
          _isLoading
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
              : Switch(
            value: _isOnline,
            onChanged: _handleToggle,
            activeColor: Colors.white,
            activeTrackColor: Colors.green.shade600,
            inactiveThumbColor: Colors.white,
            inactiveTrackColor: Colors.grey.shade400,
          ),
        ],
      ),
    );
  }
}











// =============================================================================



// شاشة الطلبات المتاحة (محسّنة)
// =============================================================================

// =============================================================================
// شاشة الطلبات المتاحة (بدون تحديث تلقائي + تحديث يدوي محسّن)
// =============================================================================
// =============================================================================
// شاشة الطلبات المتاحة (خصم 1 نقطة فقط + إصلاح الوقت والتفاصيل)
// =============================================================================
// =============================================================================
// 🔥 إصلاح شاشة الطلبات المتاحة (بدون شاشة سوداء)
// =============================================================================
// =============================================================================
// شاشة الطلبات المتاحة (محسّنة)
// =============================================================================
// شاشة الطلبات المتاحة V3 (محسّنة + تشخيص مطبوع)

// =============================================================================
// شاشة الطلبات المتاحة V3 (مع إظهار ملاحظات الزبون بأسلوب عصري ملفت)
// =============================================================================
class DriverAvailableDeliveriesV3Screen extends StatefulWidget {
  final AuthResult authResult;
  final Function(Map<String, dynamic>) onDeliveryAccepted;
  final VoidCallback onRefresh;
  final int activeOrdersCount; // لمعرفة عدد الطلبات الحالية للمندوب

  const DriverAvailableDeliveriesV3Screen({
    super.key,
    required this.authResult,
    required this.onDeliveryAccepted,
    required this.onRefresh,
    this.activeOrdersCount = 0,
  });

  @override
  State<DriverAvailableDeliveriesV3Screen> createState() =>
      _DriverAvailableDeliveriesV3ScreenState();
}

class _DriverAvailableDeliveriesV3ScreenState extends State<DriverAvailableDeliveriesV3Screen> {
  List<dynamic> _ordersList = [];
  bool _isLoading = false;
  bool _isFirstLoad = true;
  Set<String> _newOrderIds = {};
  final Set<String> _alertedNotesOrders = <String>{};

  // 🔥 مجموعة لتتبع الطلبات التي تم فك قفلها حتى لا يتكرر الاهتزاز والشعار
  final Set<String> _unlockedOrderIds = {};

  final int _costInPoints = 1;
  bool _isProcessingOrder = false;

  Timer? _liveUiTimer;
  Timer? _healthTimer;
  Timer? _offerSyncTimer;
  bool _offerSyncInProgress = false;
  String _healthStatus = 'جاري فحص اتصال بيتي...';
  bool _healthIsReady = false;

  @override
  void initState() {
    super.initState();
    _loadDataSafe(isInitial: true);

    orderRefreshCounter.addListener(_handleNotification);
    BalanceManager.balanceNotifier.addListener(_onBalanceChange);

    // Countdown UI uses the server's current eligibility, not a local
    // 120-second unlock alarm derived from the order creation time.
    _liveUiTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
    _refreshDriverHealth();
    _healthTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _refreshDriverHealth();
    });
    // Missed-push fallback ONLY while this offers screen is mounted.
    // Keep 25-second server assignment unchanged; do not poll per second.
    _offerSyncTimer = Timer.periodic(const Duration(seconds: 6), (_) async {
      if (!mounted || _isProcessingOrder || _offerSyncInProgress) return;
      _offerSyncInProgress = true;
      try {
        await _loadDataSafe(isSilent: true);
      } finally {
        _offerSyncInProgress = false;
      }
    });
  }

  Future<void> _refreshDriverHealth() async {
    final res = await ApiService.getDriverConnectionHealth(widget.authResult.token);
    if (!mounted) return;
    final status = res['status'] is Map ? res['status'] as Map : <String, dynamic>{};
    final serverConnected = res['success'] == true;
    final ready = serverConnected && status['eligible_by_basic_dispatch_rules'] == true;
    String label;
    if (!serverConnected) {
      label = 'مشكلة في الاتصال بسيرفر بيتي';
    } else if (status['account_active'] != true) {
      label = 'حساب السائق غير مفعل';
    } else if (status['online'] != true) {
      label = 'السائق غير متصل حالياً';
    } else if (status['wallet_positive'] != true) {
      label = 'رصيد النقاط غير كافٍ';
    } else if (status['fcm_token_registered'] != true) {
      label = 'توكن إشعارات Firebase غير مسجل';
    } else if (status['busy'] == true) {
      label = 'السائق مشغول حالياً';
    } else if (status['batch_accept_allowed'] == false) {
      label = (status['batch_reason'] ?? 'استقبال الطلبات المزدوجة غير متاح حالياً').toString();
    } else {
      label = 'السيرفر متصل وأهلية الاستقبال الأساسية سليمة';
    }
    setState(() {
      _healthStatus = label;
      _healthIsReady = ready;
    });
  }

  void _onBalanceChange() {
    if (mounted && _isFirstLoad) setState(() => _isFirstLoad = false);
  }

  @override
  void dispose() {
    _liveUiTimer?.cancel();
    _healthTimer?.cancel();
    _offerSyncTimer?.cancel();
    orderRefreshCounter.removeListener(_handleNotification);
    BalanceManager.balanceNotifier.removeListener(_onBalanceChange);
    super.dispose();
  }

  // BEYTEI_BATCH_ACCEPT_V1: no locally invented 120-second lock.
  // The Laravel batch policy decides whether the current offer is eligible.
  // If rejected, the actual reason comes from the server API.
  int _getRemainingLockSeconds(String? dateStr) => 0;

  Future<void> _handleNotification() async {
    print("🔄 [Auto-Refresh] إشعار وصل! جاري تحديث التطبيق فوراً...");
    if (!mounted) return;

    setState(() {
      _isLoading = true;
    });

    // No artificial 1.2-second pause: refresh available offers immediately.
    if (mounted) {
      await _loadDataSafe(isSilent: true);
      Vibration.hasVibrator().then((hasVib) {
        if (hasVib == true) Vibration.vibrate(duration: 100);
      });
    }
  }

  Future<void> _loadDataSafe({bool isInitial = false, bool isSilent = false}) async {
    if (!mounted) return;
    if (isInitial) setState(() => _isFirstLoad = true);
    if (!isInitial && !isSilent) setState(() => _isLoading = true);

    try {
      final result = await ApiService.getAvailableDeliveriesOnly(widget.authResult.token);

      if (!mounted) return;

      if (result['success'] == true) {
        final dynamic ordersRaw = result['orders'];
        final List<dynamic> newOrders = (ordersRaw is List) ? ordersRaw : [];

        if (_ordersList.isNotEmpty && newOrders.isNotEmpty) {
          final currentIds = _ordersList.map((o) => o['id'].toString()).toSet();
          final incomingIds = newOrders.map((o) => o['id'].toString()).toSet();
          final newlyAdded = Set<String>.from(incomingIds.difference(currentIds));
          if (newlyAdded.isNotEmpty) _newOrderIds = newlyAdded;
        }

        newOrders.sort((a, b) {
          try {
            final dateA = DateTime.tryParse(a['date_created']?.toString() ?? '') ?? DateTime.now();
            final dateB = DateTime.tryParse(b['date_created']?.toString() ?? '') ?? DateTime.now();
            return dateB.compareTo(dateA);
          } catch (e) {
            return 0;
          }
        });

        setState(() {
          _ordersList = List.from(newOrders);
          _isLoading = false;
          _isFirstLoad = false;
        });

        // Highlight notes once per incoming order, including on first load.
        // No extra network request, popup spam, or change to dispatch timing.
        final unseen = newOrders.where((raw) => raw is Map &&
            BeyteiDeliveryItemDetailsV6.hasNotes(Map<String, dynamic>.from(raw)) &&
            !_alertedNotesOrders.contains(raw['id'].toString())).toList();
        if (unseen.isNotEmpty) {
          for (final raw in unseen) _alertedNotesOrders.add(raw['id'].toString());
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 5),
              backgroundColor: const Color(0xFFE65100),
              content: Row(children: [
                const Icon(Icons.warning_amber_rounded, color: Colors.white),
                const SizedBox(width: 8),
                Expanded(child: Text(unseen.length == 1
                    ? 'تنبيه: الطلب الجديد يحتوي على ملاحظات من الزبون'
                    : 'تنبيه: ${unseen.length} طلبات تحتوي على ملاحظات، راجعها قبل القبول',
                    style: const TextStyle(fontWeight: FontWeight.bold))),
              ]),
            ));
          });
        }

      } else {
        if (!isSilent && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result['message'] ?? 'فشل جلب الطلبات'), backgroundColor: Colors.red));
        }
        if (mounted && _ordersList.isEmpty) setState(() => _ordersList = []);
      }
    } catch (e) {
      if (!isSilent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('حدث خطأ: ${e.toString()}'), backgroundColor: Colors.red));
      }
    } finally {
      if (mounted) setState(() { _isLoading = false; _isFirstLoad = false; });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!BalanceManager.isInitialized) return const Center(child: CircularProgressIndicator());

    if (BalanceManager.current < _costInPoints) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.block, size: 60, color: Colors.red),
            const SizedBox(height: 20),
            const Text("رصيدك منتهي", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            Text("يتطلب $_costInPoints نقطة قبول الطلبات"),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => launchUrl(Uri.parse("https://wa.me/+9647854076931"), mode: LaunchMode.externalApplication),
              child: const Text("شحن الرصيد"),
            ),
          ],
        ),
      );
    }

    if (_isFirstLoad) return const Center(child: CircularProgressIndicator());

    if (_ordersList.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.inbox, size: 60, color: Colors.grey),
            const SizedBox(height: 15),
            const Text("لا توجد طلبات متاحة حالياً"),
            const SizedBox(height: 20),
            ElevatedButton.icon(onPressed: _loadDataSafe, icon: const Icon(Icons.refresh), label: const Text("تحديث")),
          ],
        ),
      );
    }

    return Column(
      children: [
        Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: _healthIsReady ? Colors.green.shade50 : Colors.orange.shade50,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(children: [
            Icon(_healthIsReady ? Icons.check_circle : Icons.wifi_off,
                color: _healthIsReady ? Colors.green : Colors.deepOrange, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text(_healthStatus,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold))),
            IconButton(
              tooltip: 'إعادة فحص الاتصال',
              onPressed: _refreshDriverHealth,
              icon: const Icon(Icons.refresh, size: 19),
            ),
          ]),
        ),
        if (widget.activeOrdersCount > 0 && widget.activeOrdersCount < 3)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: Colors.amber.shade100,
            child: Row(
              children: [
                const Icon(Icons.timer, color: Colors.orange),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    "تستطيع قبول ودمج طلبات إضافية بعد انتهاء وقت الانتظار الموضح على كل طلب!",
                    style: TextStyle(color: Colors.deepOrange, fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),

        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          color: Colors.grey[200],
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text("الطلبات المتاحة: ${_ordersList.length}", style: const TextStyle(fontWeight: FontWeight.bold)),
              if (_isLoading) const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
              else InkWell(onTap: _loadDataSafe, child: const Icon(Icons.refresh, size: 20)),
            ],
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () async => await _loadDataSafe(),
            child: ListView.builder(
              padding: const EdgeInsets.all(10),
              itemCount: _ordersList.length,
              itemBuilder: (context, index) => _buildOrderCard(_ordersList[index]),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOrderCard(Map<String, dynamic> order) {
    final id = order['id'].toString();
    final isNew = _newOrderIds.contains(id);
    final shopName = order['pickup_location_name']?.toString() ?? 'المتجر';
    final address = order['destination_address']?.toString() ?? 'العنوان';
    final deliveryFee = order['delivery_fee']?.toString() ?? '---';

    // 🔥 استخراج الملاحظات للتحقق منها
    final bool hasNotes = BeyteiDeliveryItemDetailsV6.hasNotes(order);

    // 🔥 حساب وقت فك القفل بشكل حي ومباشر
    int remainingSeconds = _getRemainingLockSeconds(order['date_created']);
    bool isUnlocked = remainingSeconds == 0;
    bool canAccept = isUnlocked && widget.activeOrdersCount < 3;

    // تحديد نص الزر
    String btnText = "قبول الطلب";
    if (widget.activeOrdersCount >= 3) {
      btnText = "الحد الأقصى";
    } else if (!isUnlocked) {
      final m = remainingSeconds ~/ 60;
      final s = remainingSeconds % 60;
      btnText = "انتظر $m:${s.toString().padLeft(2, '0')}";
    }

    return Card(
      elevation: isNew ? 8 : 2,
      shadowColor: isNew ? Colors.green.withOpacity(0.5) : Colors.black12,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: isNew ? const BorderSide(color: Colors.green, width: 2) : BorderSide.none),
      margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: Colors.indigo.shade50, borderRadius: BorderRadius.circular(12)),
                  child: const Icon(Icons.storefront, color: Colors.indigo, size: 28),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(shopName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                      const SizedBox(height: 4),
                      Row(children: [const Icon(Icons.access_time, size: 14, color: Colors.grey), const SizedBox(width: 4), Text(_calculateTimeAgo(order['date_created']), style: const TextStyle(fontSize: 12, color: Colors.blueGrey))]),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(color: Colors.green.shade50, borderRadius: BorderRadius.circular(20), border: Border.all(color: Colors.green.shade200)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.monetization_on, size: 16, color: Colors.green),
                      const SizedBox(width: 4),
                      Text(deliveryFee, style: TextStyle(fontWeight: FontWeight.bold, color: Colors.green.shade800, fontSize: 14)),
                    ],
                  ),
                ),
              ],
            ),
            const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Divider(height: 1)),
            if (widget.activeOrdersCount > 0)
              Row(
                children: [
                  const Icon(Icons.location_on, size: 18, color: Colors.redAccent),
                  const SizedBox(width: 8),
                  Expanded(child: Text(address, style: const TextStyle(fontSize: 14, color: Colors.black87), maxLines: 2)),
                ],
              ),

            // Visible before the driver opens details: actual customer remarks.
            if (hasNotes)
              BeyteiDeliveryItemDetailsV6.notesBanner(order,
                  compact: true, onTap: () => _showDetailsDialog(order, deliveryFee)),
            BeyteiDeliveryItemDetailsV6.choicesBanner(order),

            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  flex: 1,
                  child: OutlinedButton.icon(
                    onPressed: () => _showDetailsDialog(order, deliveryFee),
                    icon: const Icon(Icons.info_outline, size: 18),
                    label: const Text("التفاصيل", style: TextStyle(fontWeight: FontWeight.bold)),
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), foregroundColor: Colors.indigo, side: const BorderSide(color: Colors.indigo)),
                  ),
                ),
                const SizedBox(width: 12),

                // 🔥 الزر المتحدث تلقائياً
                Expanded(
                  flex: 2,
                  child: ElevatedButton.icon(
                    icon: Icon(canAccept ? Icons.check_circle_outline : Icons.lock_clock, size: 20),
                    label: Text(
                        btnText,
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: canAccept ? Colors.indigo : Colors.grey.shade400,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      elevation: canAccept ? 2 : 0,
                    ),
                    onPressed: (_isProcessingOrder || !canAccept || BalanceManager.current < _costInPoints)
                        ? null
                        : () => _acceptDeliveryWithNotesWarning(order),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _formatFractionWeight(String qtyStr) {
    double? qty = double.tryParse(qtyStr);
    if (qty == null) return qtyStr;

    if (qty == 0.25) return "ربع كيلو";
    if (qty == 0.5) return "نصف كيلو";
    if (qty == 0.75) return "كيلو إلا ربع";
    if (qty == 1.25) return "كيلو وربع";
    if (qty == 1.5) return "كيلو ونصف";
    if (qty == 1.75) return "كيلو و 750 غرام";
    if (qty == 2.25) return "كيلوين وربع";
    if (qty == 2.5) return "كيلوين ونصف";

    return "$qty كيلو";
  }

  void _showDetailsDialog(Map<String, dynamic> order, String priceStr) {
    final String orderId = order['id']?.toString() ?? '...';
    final String sourceType = order['source_type']?.toString() ?? 'restaurant';

    // 🔥 استخراج الملاحظات بأمان
    final bool hasNotes = BeyteiDeliveryItemDetailsV6.hasNotes(order);

    final List<dynamic> items = BeyteiDeliveryItemDetailsV6.orderItems(order);

    final double deliveryFee = double.tryParse(order['delivery_fee']?.toString() ?? '0') ?? 0;
    final double orderTotal = double.tryParse(order['order_total']?.toString() ?? '0') ?? 0;
    final double totalToCollect = double.tryParse(order['total_to_collect']?.toString() ?? '0') ?? 0;

    // BEYTEI_V48_1_DRIVER_FINANCIAL_BREAKDOWN — عرض فقط، دون حساب نسب الخصم.
    double v48PendingMoney(String key) =>
        double.tryParse(order[key]?.toString() ?? '0') ?? 0;
    final bool isV48Pending =
        (int.tryParse(order['v47_promotion_campaign_id']?.toString() ?? '') ?? 0) > 0 &&
            order['v47_restaurant_payable_iqd'] != null &&
            order['v47_customer_total_iqd'] != null;
    final double pendingFoodGross = v48PendingMoney('v47_original_food_iqd');
    final double pendingRestaurantDiscount = v48PendingMoney('v47_merchant_food_discount_iqd');
    final double pendingRestaurantDelivery = v48PendingMoney('v47_merchant_delivery_subsidy_iqd');
    final double pendingPlatformDelivery = v48PendingMoney('v47_platform_delivery_subsidy_iqd');
    final double pendingRestaurantPayable = v48PendingMoney('v47_restaurant_payable_iqd');
    final double pendingPlatformCredit = v48PendingMoney('discount_amount');
    final double pendingCustomerPayable = v48PendingMoney('v47_customer_total_iqd');


    double finalItemsPrice = orderTotal > 0 ? orderTotal : (totalToCollect > deliveryFee ? totalToCollect - deliveryFee : 0);
    double finalGrandTotal = totalToCollect > 0 ? totalToCollect : (finalItemsPrice + deliveryFee);

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          maxChildSize: 0.92,
          builder: (_, controller) => Container(
            padding: const EdgeInsets.all(24),
            child: ListView(
              controller: controller,
              children: [
                Center(child: Container(width: 50, height: 5, margin: const EdgeInsets.only(bottom: 20), decoration: BoxDecoration(color: Colors.grey[300], borderRadius: BorderRadius.circular(10)))),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text("تفاصيل الطلب #$orderId", style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.black87)),
                    Row(
                      children: [
                        Text(sourceType == 'market' ? "مسواك" : "مطعم", style: TextStyle(color: Colors.grey[700], fontWeight: FontWeight.bold, fontSize: 16)),
                        const SizedBox(width: 6),
                        Icon(sourceType == 'market' ? Icons.shopping_cart : Icons.fastfood, color: Colors.orange, size: 22),
                      ],
                    ),
                  ],
                ),
                const Divider(height: 25, color: Colors.black12),

                if (hasNotes)
                  BeyteiDeliveryItemDetailsV6.notesBanner(order),

                if (items.isNotEmpty)
                  ...items.map((item) => BeyteiDeliveryItemDetailsV6.itemTile(item,
                      isMarket: sourceType == 'market')).toList()
                else
                  Center(child: Padding(padding: const EdgeInsets.all(20.0), child: Text(order['items_description'] ?? "لا توجد تفاصيل للمنتجات", style: const TextStyle(fontSize: 16, height: 1.5), textAlign: TextAlign.center))),

                const Divider(height: 30, color: Colors.black12),

                _summaryRow(isV48Pending ? "قيمة الوجبات الأصلية:" : "سعر الطلب:",
                    isV48Pending ? pendingFoodGross : finalItemsPrice),
                if (isV48Pending) ...[
                  _summaryRow("خصم المطعم:", pendingRestaurantDiscount),
                  if (pendingRestaurantDelivery > 0)
                    _summaryRow("مساهمة المطعم في التوصيل:", pendingRestaurantDelivery),
                  _summaryRow("المطلوب دفعه للمطعم:", pendingRestaurantPayable, isBold: true),
                  _summaryRow("خصم بيتي للمحفظة:", pendingPlatformCredit),
                  if (pendingPlatformDelivery > 0)
                    _summaryRow("من تعويض بيتي للتوصيل:", pendingPlatformDelivery),
                ],
                const SizedBox(height: 12),
                _summaryRow("سعر التوصيل:", deliveryFee),
                const Padding(padding: EdgeInsets.symmetric(vertical: 15), child: Divider(color: Colors.black12)),
                _summaryRow(isV48Pending ? "المطلوب من الزبون:" : "الإجمالي الكلي:",
                    isV48Pending ? pendingCustomerPayable : finalGrandTotal,
                    isBold: true, color: Colors.green.shade700, size: 18),

                const SizedBox(height: 30),
                SizedBox(
                    width: double.infinity, height: 55,
                    child: ElevatedButton(
                        onPressed: () => Navigator.pop(ctx),
                        style: ElevatedButton.styleFrom(backgroundColor: Colors.grey[100], foregroundColor: Colors.black87, elevation: 0, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
                        child: const Text("إغلاق", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))
                    )
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _summaryRow(String label, double amount, {bool isBold = false, Color? color, double size = 16}) {
    return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: size, fontWeight: isBold ? FontWeight.bold : FontWeight.w500, color: Colors.black87)),
          Text("${NumberFormat('#,###').format(amount)} د.ع", style: TextStyle(fontSize: size, fontWeight: FontWeight.bold, color: color ?? Colors.black87)),
        ]
    );
  }

  Future<void> _acceptDeliveryWithNotesWarning(Map<String, dynamic> order) async {
    if (_isProcessingOrder) return;
    final notes = BeyteiDeliveryItemDetailsV6.orderNotes(order);
    if (notes.isNotEmpty) {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Row(children: [
            Icon(Icons.warning_amber_rounded, color: Color(0xFFE65100)),
            SizedBox(width: 6),
            Expanded(child: Text('انتبه لملاحظات الزبون')),
          ]),
          content: SingleChildScrollView(child: Text(notes.join('\n\n'),
              style: const TextStyle(fontSize: 15, height: 1.6))),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('رجوع')),
            ElevatedButton(onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('قرأت الملاحظات — قبول الطلب')),
          ],
        ),
      );
      if (!mounted || approved != true) return;
    }
    if (!_ordersList.any((item) => item['id'].toString() == order['id'].toString())) return;
    await _acceptDelivery(order['id'].toString());
  }

  Future<void> _acceptDelivery(String id) async {
    if (_isProcessingOrder) return;
    if (BalanceManager.current < _costInPoints) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('⚠️ رصيدك غير كافٍ'), backgroundColor: Colors.red));
      return;
    }

    // BEYTEI_FAST_ACCEPT_V1: wallet is authoritative on Laravel; no local
    // optimistic debit/refund when a network timeout has an unknown result.
    setState(() => _isProcessingOrder = true);
    try {
      final res = await ApiService.acceptDeliveryV3(
          widget.authResult.token, id, fee: _costInPoints);

      Map<String, dynamic>? acceptedOrder;
      if (res['success'] == true && res['delivery_order'] is Map) {
        acceptedOrder = Map<String, dynamic>.from(res['delivery_order']);
      } else if (res['code'] == 'NETWORK_UNCERTAIN') {
        // A lost HTTP response does not mean that Laravel rejected the order.
        final active = await ApiService.getMyActiveDeliveriesList(widget.authResult.token);
        for (final raw in active) {
          if (raw is Map && raw['id']?.toString() == id) {
            acceptedOrder = Map<String, dynamic>.from(raw);
            break;
          }
        }
        if (acceptedOrder == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('تعذر تأكيد القبول بسبب الاتصال. حدّث الطلبات النشطة قبل المحاولة مجدداً.'),
                backgroundColor: Colors.orange),
            );
            await _loadDataSafe(isSilent: true);
          }
          return;
        }
      }

      if (acceptedOrder != null) {
        final acceptedSnapshot = _ordersList.any((o) => o['id'].toString() == id)
            ? Map<String, dynamic>.from(
                _ordersList.firstWhere((o) => o['id'].toString() == id))
            : <String, dynamic>{};
        if (!mounted) return;
        setState(() {
          _ordersList.removeWhere((o) => o['id'].toString() == id);
          _newOrderIds.remove(id);
        });
        final newBalance = res['current_balance'];
        if (newBalance is num) BalanceManager.setCurrent(newBalance.toInt());
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('✅ تم قبول الطلب بنجاح'),
              backgroundColor: Colors.green));
        widget.onDeliveryAccepted(
          BeyteiDeliveryItemDetailsV6.preserveDetails(
            acceptedOrder, acceptedSnapshot));
        return;
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text((res['message'] ?? 'تعذر قبول الطلب').toString()),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 4),
        ));
        await _loadDataSafe(isSilent: true);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر التأكد من القبول. يرجى تحديث الطلبات النشطة.'),
              backgroundColor: Colors.orange));
      }
    } finally {
      if (mounted) setState(() => _isProcessingOrder = false);
    }
  }

  String _calculateTimeAgo(String? dateStr) {
    if (dateStr == null || dateStr.isEmpty) return "الآن";
    try {
      final date = DateTime.tryParse(dateStr);
      if (date == null) return "غير محدد";
      final diff = DateTime.now().difference(date);
      if (diff.inMinutes < 1) return "الآن";
      if (diff.inMinutes < 60) return "منذ ${diff.inMinutes} دقيقة";
      if (diff.inHours < 24) return "منذ ${diff.inHours} ساعة";
      return "${date.day}/${date.month} ${date.hour}:${date.minute}";
    } catch (_) {
      return "وقت غير صالح";
    }
  }
}
class DriverCurrentDeliveryScreen extends StatefulWidget {
  final Map<String, dynamic> initialDelivery;
  final AuthResult authResult;
  final VoidCallback onDeliveryFinished;
  final VoidCallback onDataChanged;

  const DriverCurrentDeliveryScreen({
    super.key,
    required this.initialDelivery,
    required this.authResult,
    required this.onDeliveryFinished,
    required this.onDataChanged,
  });

  @override
  State<DriverCurrentDeliveryScreen> createState() => _DriverCurrentDeliveryScreenState();
}

class _DriverCurrentDeliveryScreenState extends State<DriverCurrentDeliveryScreen> {
  late Map<String, dynamic> _currentDelivery;
  bool _isLoading = false;
  bool _isSendingNotice = false;
  StreamSubscription<geolocator.Position>? _positionStream;
  String _distanceToTargetString = "جاري الحساب...";
  int _callAttempts = 0;
  bool _canShowNumber = false;

  // 🆕 متغيرات نظام دليل المطاعم
  List<Map<String, dynamic>> _restaurantsDirectory = [];
  bool _isLoadingDirectory = false;
  String? _lastDirectoryUpdate;

  // 🆕 مؤقت التحويل (4 دقائق)
  Timer? _transferTimer;
  int _secondsUntilTransfer = 0;
  bool _canTransfer = false;

  @override
  void initState() {
    super.initState();
    _currentDelivery = widget.initialDelivery;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startLiveTracking();
      _debugCoordinates();
      if (mounted && BeyteiDeliveryItemDetailsV6.hasNotes(_currentDelivery)) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
          content: Row(children: [
            Icon(Icons.warning_amber_rounded, color: Colors.white),
            SizedBox(width: 10),
            Expanded(child: Text('تنبيه: هذا الطلب يحتوي على ملاحظات مهمة من الزبون')),
          ]),
          duration: Duration(seconds: 5),
          backgroundColor: Color(0xFFE65100),
          behavior: SnackBarBehavior.floating,
        ));
      }
    });
    Future.delayed(const Duration(minutes: 2), () {
      if (mounted) setState(() => _canShowNumber = true);
    });

    // 🆕 تحميل دليل المطاعم وبدء مؤقت التحويل
    _loadRestaurantsDirectory();
    _startTransferTimer();
  }

  // 🆕 دالة تحميل دليل المطاعم من السيرفر
  Future<void> _loadRestaurantsDirectory({bool showLoading = false}) async {
    if (showLoading) setState(() => _isLoadingDirectory = true);

    try {
      final result = await ApiService.getRestaurantsDirectory(widget.authResult.token);

      if (result['success'] == true && result['directory'] != null) {
        if (mounted) {
          setState(() {
            _restaurantsDirectory = List<Map<String, dynamic>>.from(result['directory']);
            _lastDirectoryUpdate = result['server_time']?.toString() ?? DateTime.now().toIso8601String();
            _isLoadingDirectory = false;
          });

          final stats = result['stats'] ?? {};
          print("✅ [Directory] تم تحميل ${stats['total_restaurants'] ?? _restaurantsDirectory.length} مطعم");
          print("   📊 باركود: ${stats['with_barcode'] ?? 0} | هاتف: ${stats['with_phone'] ?? 0}");

          if (showLoading) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('✅ تم تحديث الدليل: ${_restaurantsDirectory.length} مطعم'),
                backgroundColor: Colors.green,
                duration: const Duration(seconds: 2),
              ),
            );
          }
        }
      } else {
        if (mounted) {
          setState(() => _isLoadingDirectory = false);
          if (showLoading) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('❌ ${result['message'] ?? 'فشل تحديث الدليل'}'),
                backgroundColor: Colors.red,
              ),
            );
          }
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoadingDirectory = false);
        if (showLoading) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red),
          );
        }
      }
    }
  }

  // 🆕 دالة المطابقة المحلية - تبحث عن المطعم في الدليل
  Map<String, dynamic>? _findRestaurantInDirectory(String restaurantName) {
    if (_restaurantsDirectory.isEmpty || restaurantName.isEmpty) return null;

    final normalizedName = restaurantName.trim().toLowerCase();

    for (var rest in _restaurantsDirectory) {
      final restName = (rest['name']?.toString() ?? '').trim().toLowerCase();
      if (restName == normalizedName) {
        return rest;
      }
    }

    for (var rest in _restaurantsDirectory) {
      final restName = (rest['name']?.toString() ?? '').trim().toLowerCase();
      if (restName.contains(normalizedName) || normalizedName.contains(restName)) {
        return rest;
      }
    }

    return null;
  }

  // 🆕 دالة بدء مؤقت التحويل الذكي (مربوط بـ SharedPreferences)
  Future<void> _startTransferTimer() async {
    final String orderId = _currentDelivery['id'].toString();
    final prefs = await SharedPreferences.getInstance();
    final String key = 'transfer_timer_end_$orderId';

    int? endTimeMs = prefs.getInt(key);
    final int nowMs = DateTime.now().millisecondsSinceEpoch;

    if (endTimeMs == null) {
      endTimeMs = nowMs + (240 * 1000); // 4 دقائق = 240 ثانية
      await prefs.setInt(key, endTimeMs);
    }

    void updateState() {
      final int currentNow = DateTime.now().millisecondsSinceEpoch;
      final int diffSeconds = (endTimeMs! - currentNow) ~/ 1000;

      if (mounted) {
        setState(() {
          if (diffSeconds <= 0) {
            _secondsUntilTransfer = 0;
            _canTransfer = true;
          } else {
            _secondsUntilTransfer = diffSeconds;
            _canTransfer = false;
          }
        });
      }
    }

    updateState();
    _transferTimer?.cancel();
    if (!_canTransfer) {
      _transferTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        updateState();
        if (_secondsUntilTransfer <= 0) {
          timer.cancel();
        }
      });
    }
  }

  @override
  void dispose() {
    _positionStream?.cancel();
    _transferTimer?.cancel();
    super.dispose();
  }

  // ========================================================================
  // 🔥 عرض تفاصيل الطلب مع الملاحظات
  // ========================================================================
  void _showOrderDetailsDialog() {
    final String orderId = _currentDelivery['id']?.toString() ?? '...';
    final String sourceType = _currentDelivery['source_type']?.toString() ?? 'restaurant';

    // 🔥 قراءة ملاحظات الزبون بأمان
    final bool hasNotes = BeyteiDeliveryItemDetailsV6.hasNotes(_currentDelivery);

    final List<dynamic> items = BeyteiDeliveryItemDetailsV6.orderItems(_currentDelivery);

    final double orderTotal = double.tryParse(_currentDelivery['order_total']?.toString() ?? '0') ?? 0;
    final double deliveryFee = double.tryParse(_currentDelivery['delivery_fee']?.toString() ?? '0') ?? 0;
    final double totalToCollect = double.tryParse(_currentDelivery['total_to_collect']?.toString() ?? '0') ?? 0;
    final double discountAmount = double.tryParse(_currentDelivery['discount_amount']?.toString() ?? '0') ?? 0;
    final double finalOrderTotal = double.tryParse(_currentDelivery['final_order_total']?.toString() ?? '0') ?? 0;

    // V48.1 — إظهار مبالغ WordPress الموثقة والمخزنة في Laravel كما هي.
    double v48ActiveMoney(String key) =>
        double.tryParse(_currentDelivery[key]?.toString() ?? '0') ?? 0;
    final bool isV48Active =
        (int.tryParse(_currentDelivery['v47_promotion_campaign_id']?.toString() ?? '') ?? 0) > 0 &&
            _currentDelivery['v47_restaurant_payable_iqd'] != null &&
            _currentDelivery['v47_customer_total_iqd'] != null;
    final double activeFoodGross = v48ActiveMoney('v47_original_food_iqd');
    final double activeRestaurantDiscount = v48ActiveMoney('v47_merchant_food_discount_iqd');
    final double activeRestaurantDelivery = v48ActiveMoney('v47_merchant_delivery_subsidy_iqd');
    final double activePlatformDelivery = v48ActiveMoney('v47_platform_delivery_subsidy_iqd');
    final double activeRestaurantPayable = v48ActiveMoney('v47_restaurant_payable_iqd');
    final double activeCustomerPayable = v48ActiveMoney('v47_customer_total_iqd');


    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          maxChildSize: 0.92,
          builder: (_, controller) => Container(
            padding: const EdgeInsets.all(20),
            child: ListView(
              controller: controller,
              children: [
                Center(
                    child: Container(
                        width: 50, height: 5,
                        margin: const EdgeInsets.only(bottom: 15),
                        decoration: BoxDecoration(color: Colors.grey[300], borderRadius: BorderRadius.circular(10))
                    )
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text("تفاصيل الطلب #$orderId", style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                    Row(
                      children: [
                        Icon(sourceType == 'market' ? Icons.shopping_cart : Icons.fastfood, color: Colors.orange, size: 20),
                        const SizedBox(width: 5),
                        Text(sourceType == 'market' ? "مسواك" : "مطعم", style: TextStyle(color: Colors.grey[700], fontWeight: FontWeight.bold, fontSize: 16)),
                      ],
                    ),
                  ],
                ),
                const Divider(height: 25),

                if (hasNotes)
                  BeyteiDeliveryItemDetailsV6.notesBanner(_currentDelivery),

                if (items.isNotEmpty)
                  ...items.map((item) => BeyteiDeliveryItemDetailsV6.itemTile(item,
                      isMarket: sourceType == 'market')).toList()
                else
                  Center(
                      child: Padding(
                        padding: const EdgeInsets.all(10.0),
                        child: Text(
                          _currentDelivery['items_description'] ?? "لا توجد تفاصيل للمنتجات",
                          style: const TextStyle(fontSize: 16, height: 1.5),
                          textAlign: TextAlign.center,
                        ),
                      )
                  ),
                const Divider(height: 30),
                if (isV48Active) ...[
                  _buildSummaryRow("قيمة الوجبات الأصلية:", activeFoodGross),
                  const SizedBox(height: 8),
                  _buildSummaryRow("خصم المطعم:", activeRestaurantDiscount,
                      color: Colors.orange.shade700),
                  if (activeRestaurantDelivery > 0) ...[
                    const SizedBox(height: 8),
                    _buildSummaryRow("مساهمة المطعم في التوصيل:", activeRestaurantDelivery,
                        color: Colors.orange.shade700),
                  ],
                  const SizedBox(height: 8),
                  _buildSummaryRow("المطلوب دفعه للمطعم:", activeRestaurantPayable,
                      isBold: true, color: Colors.black87),
                ] else
                  _buildSummaryRow("سعر الطلبات الأصلي (يُدفع للمطعم):", orderTotal),
                if (isV48Active || discountAmount > 0) ...[
                  const SizedBox(height: 8),
                  _buildSummaryRow(isV48Active ? "خصم بيتي (تعويض محفظتك):" : "قيمة الخصم (ستُضاف لمحفظتك):",
                      discountAmount, color: Colors.red.shade700),
                  if (isV48Active && activePlatformDelivery > 0) ...[
                    const SizedBox(height: 8),
                    _buildSummaryRow("من تعويض بيتي للتوصيل:", activePlatformDelivery,
                        color: Colors.red.shade700),
                  ],
                  const SizedBox(height: 8),
                  if (!isV48Active)
                    _buildSummaryRow("سعر الطلبات بعد الخصم:", finalOrderTotal, isBold: true),
                ],
                const SizedBox(height: 12),
                _buildSummaryRow("أجرة التوصيل:", deliveryFee),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 15),
                  child: Divider(),
                ),
                _buildSummaryRow("المطلوب من الزبون الكلي:",
                    isV48Active ? activeCustomerPayable : totalToCollect,
                    isBold: true, color: Colors.green.shade700, size: 18),
                const SizedBox(height: 10),
                Text("هذا هو المبلغ الذي يجب أن تستلمه من الزبون بالكامل.", style: TextStyle(fontSize: 12, color: Colors.grey.shade600), textAlign: TextAlign.center),
                const SizedBox(height: 30),
                SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                        onPressed: () => Navigator.pop(ctx),
                        style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.grey[100],
                            foregroundColor: Colors.black87,
                            elevation: 0,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))
                        ),
                        child: const Text("إغلاق", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))
                    )
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSummaryRow(String label, double amount, {bool isBold = false, Color? color, double size = 16}) {
    return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: size, fontWeight: isBold ? FontWeight.bold : FontWeight.w500)),
          Text("${NumberFormat('#,###').format(amount)} د.ع", style: TextStyle(fontSize: size, fontWeight: FontWeight.bold, color: color ?? Colors.black87)),
        ]
    );
  }

  double? _safeParseDouble(dynamic value) {
    if (value == null) return null;
    if (value is double) {
      return (value == 0.0) ? null : value;
    }
    if (value is int) {
      return (value == 0) ? null : value.toDouble();
    }
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty || trimmed.toLowerCase() == "null" || trimmed == "0" || trimmed == "0.0") {
        return null;
      }
      final parsed = double.tryParse(trimmed);
      return (parsed != null && parsed != 0.0) ? parsed : null;
    }
    return null;
  }

  LatLng? _getPickupPoint() {
    final lat = _safeParseDouble(_currentDelivery['pickup_lat']);
    final lng = _safeParseDouble(_currentDelivery['pickup_lng']);
    if (lat != null && lng != null && lat.abs() > 0.001 && lng.abs() > 0.001) {
      return LatLng(lat, lng);
    }
    return null;
  }

  LatLng? _getDestinationPoint() {
    final lat = _safeParseDouble(_currentDelivery['destination_lat']);
    final lng = _safeParseDouble(_currentDelivery['destination_lng']);
    if (lat != null && lng != null && lat.abs() > 0.001 && lng.abs() > 0.001) {
      return LatLng(lat, lng);
    }
    return null;
  }

  LatLng? _getTargetPoint() {
    final status = _currentDelivery['order_status'];
    if (status == 'accepted' || status == 'at_store') {
      return _getPickupPoint();
    } else if (status == 'picked_up') {
      return _getDestinationPoint();
    }
    return null;
  }

  void _debugCoordinates() {
    print("🔍 === بدء تشخيص الإحداثيات ===");
    final pickupParsed = _getPickupPoint();
    print("📍 المطعم: ${pickupParsed?.toString() ?? 'NULL'}");
    final destParsed = _getDestinationPoint();
    print("🎯 الزبون: ${destParsed?.toString() ?? 'NULL'}");
    print("🔍 === نهاية التشخيص ===");
  }

  Future<void> _startLiveTracking() async {
    final hasPermission = await PermissionService.handleLocationPermission(context);
    if (!hasPermission) return;

    const locationSettings = geolocator.LocationSettings(
      accuracy: geolocator.LocationAccuracy.high,
      distanceFilter: 20,
    );

    _positionStream = geolocator.Geolocator.getPositionStream(
        locationSettings: locationSettings
    ).listen((geolocator.Position pos) {
      if (!mounted) return;
      final newLoc = LatLng(pos.latitude, pos.longitude);
      final target = _getTargetPoint();
      String distString = "...";

      if (target != null) {
        final distMeters = geolocator.Geolocator.distanceBetween(
          newLoc.latitude,
          newLoc.longitude,
          target.latitude,
          target.longitude,
        );
        distString = distMeters < 1000
            ? "${distMeters.round()} متر"
            : "${(distMeters / 1000).toStringAsFixed(1)} كم";
      } else {
        distString = "العنوان نصي";
      }

      setState(() => _distanceToTargetString = distString);

      ApiService.updateDriverLocation(
        widget.authResult.token,
        newLoc.latitude,
        newLoc.longitude,
      );
    });
  }

  Future<void> _updateStatus(String newStatus, {String? reason}) async {
    print("🔍 [DEBUG] ==========================================");
    print("🔍 [DEBUG] محاولة تحديث الحالة إلى: $newStatus");
    print("🔍 [DEBUG] Order ID المرسل: ${_currentDelivery['id']}");
    print("🔍 [DEBUG] ==========================================");

    setState(() => _isLoading = true);
    try {
      final response = await ApiService.updateDeliveryStatus(
        widget.authResult.token,
        _currentDelivery['id'].toString(),
        newStatus,
      );

      final data = json.decode(response.body);

      if (mounted && response.statusCode == 200 && data['success'] == true) {
        print("✅ [DEBUG] نجاح! تم تحديث الحالة بنجاح.");
        if (newStatus == 'delivered' || newStatus == 'cancelled') {
          widget.onDeliveryFinished();
        } else {
          if (data['delivery_order'] != null) {
            setState(() => _currentDelivery = BeyteiDeliveryItemDetailsV6.preserveDetails(
                data['delivery_order'], _currentDelivery));
          }
          widget.onDataChanged();
        }
      } else {
        throw Exception(data['message'] ?? 'فشل التحديث من السيرفر');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("خطأ: ${e.toString()}"), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // Beytei Waze fix V5.3.1: launch directly; Android package visibility can
  // make canLaunchUrl return false even when Waze is installed.
  // Beytei navigation V5.3.2: explicit Android package intent.
  // This prevents browser/app-choice handlers from hijacking a Waze click.
  // Do not use canLaunchUrl/canResolveActivity to infer installation.
  Future<bool> _tryNativeNavigation(String url, String appPackage) async {
    if (!Platform.isAndroid) return false;
    try {
      await AndroidIntent(
        action: 'action_view',
        data: url,
        package: appPackage,
      ).launch();
      return true;
    } catch (error) {
      debugPrint('BEYTEI_NAV: $appPackage launch failed: $error');
      return false;
    }
  }

  Future<bool> _tryWebNavigation(Uri uri) async {
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (error) {
      debugPrint('BEYTEI_NAV: web fallback failed: $error');
      return false;
    }
  }

  Future<void> _openNavigation({
    double? latitude,
    double? longitude,
    String? address,
  }) async {
    final validCoords = latitude != null &&
        longitude != null &&
        latitude.isFinite &&
        longitude.isFinite &&
        latitude >= -90 && latitude <= 90 &&
        longitude >= -180 && longitude <= 180 &&
        (latitude != 0 || longitude != 0);
    final cleanAddress = (address ?? '').trim();

    if (!validCoords && cleanAddress.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('لا تتوفر إحداثيات أو عنوان صالح لفتح الخريطة'),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return;
    }

    final coords = validCoords
        ? '${latitude!.toStringAsFixed(6)},${longitude!.toStringAsFixed(6)}'
        : null;
    final destination = coords ?? cleanAddress;

    if (Platform.isAndroid) {
      // Target the installed Waze package itself. No "is installed" guessing.
      final wazeDeepLink = coords != null
          ? 'waze://?ll=$coords&navigate=yes'
          : 'waze://?q=${Uri.encodeQueryComponent(cleanAddress)}&navigate=yes';
      if (await _tryNativeNavigation(wazeDeepLink, 'com.waze')) return;

      // If Waze cannot handle the request, open Google Maps directly.
      final googleDeepLink =
          'google.navigation:q=${Uri.encodeQueryComponent(destination)}&mode=d';
      if (await _tryNativeNavigation(
        googleDeepLink,
        'com.google.android.apps.maps',
      )) return;
    }

    // Cross-platform fallbacks, used on iOS or when neither Android app opens.
    final wazeUniversalLink = Uri.https(
      'waze.com',
      '/ul',
      coords != null
          ? <String, String>{'ll': coords, 'navigate': 'yes'}
          : <String, String>{'q': cleanAddress, 'navigate': 'yes'},
    );
    if (await _tryWebNavigation(wazeUniversalLink)) return;

    final googleMapsLink = Uri.https(
      'www.google.com',
      '/maps/dir/',
      <String, String>{
        'api': '1',
        'destination': destination,
        'travelmode': 'driving',
      },
    );
    if (await _tryWebNavigation(googleMapsLink)) return;

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'تعذر فتح الخرائط. تحقق من إعدادات فتح التطبيقات أو جرّب خرائط Google.',
          ),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _launchWazeWithCoords(double lat, double lng) async {
    await _openNavigation(latitude: lat, longitude: lng);
  }

  Future<void> _launchWazeWithAddress(String address) async {
    await _openNavigation(address: address);
  }

  Future<void> _launchRestaurantMap() async {
    final pickup = _getPickupPoint();
    if (pickup != null) {
      await _launchWazeWithCoords(pickup.latitude, pickup.longitude);
    } else {
      final pickupName = _currentDelivery['pickup_location_name'] ?? '';
      if (pickupName.isNotEmpty && pickupName != 'غير محدد') {
        await _launchWazeWithAddress(pickupName);
      } else {
        _showMapError("المطعم");
      }
    }
  }

  Future<void> _launchCustomerMap() async {
    final destination = _getDestinationPoint();
    if (destination != null) {
      await _launchWazeWithCoords(destination.latitude, destination.longitude);
    } else {
      final destAddress = _currentDelivery['destination_address'] ?? '';
      if (destAddress.isNotEmpty && destAddress != 'غير معروف') {
        await _launchWazeWithAddress(destAddress);
      } else {
        _showMapError("الزبون");
      }
    }
  }

  Future<void> _launchWaze() async {
    final target = _getTargetPoint();
    if (target != null) {
      await _launchWazeWithCoords(target.latitude, target.longitude);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("❌ الإحداثيات غير متوفرة - الحالة: ${_currentDelivery['order_status']}"),
            backgroundColor: Colors.orange,
          ),
        );
      }
    }
  }

  void _showMapError(String target) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text("❌ تعذر إيجاد إحداثيات أو عنوان واضح لـ $target"),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _callCustomer() async {
    final phone = _currentDelivery['end_customer_phone'] ?? _currentDelivery['customer_phone'];
    if (phone == null || phone.toString().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("رقم الهاتف غير متوفر")));
      return;
    }
    setState(() => _callAttempts++);
    final Uri launchUri = Uri(scheme: 'tel', path: phone);
    if (await canLaunchUrl(launchUri)) {
      await launchUrl(launchUri);
    }
    if (_callAttempts >= 3) {
      setState(() => _canShowNumber = true);
    }
  }

  Future<void> _callRestaurant() async {
    final restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? '';
    final restaurantData = _findRestaurantInDirectory(restaurantName);
    final phone = restaurantData?['phone']?.toString() ?? '';

    if (phone.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("❌ رقم هاتف المطعم غير متوفر في الدليل"), backgroundColor: Colors.orange),
      );
      return;
    }

    final Uri launchUri = Uri(scheme: 'tel', path: phone);
    if (await canLaunchUrl(launchUri)) {
      await launchUrl(launchUri);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("❌ لا يمكن الاتصال بهذا الرقم"), backgroundColor: Colors.red),
        );
      }
    }
  }

  Future<void> _startInternalCall() async {
    if (_isLoading) return;

    setState(() => _isLoading = true);

    try {
      final String orderId = _currentDelivery['source_order_id']?.toString() ?? _currentDelivery['id'].toString();
      final String driverName = widget.authResult.displayName ?? 'سائق بيتي';
      final String driverPhone = widget.authResult.userId?.toString() ?? '';
      final String sourceType = _currentDelivery['source_type']?.toString() ?? 'restaurant';
      final String customerPhone = _currentDelivery['end_customer_phone']?.toString() ?? _currentDelivery['customer_phone']?.toString() ?? '';

      final String callUrl = 'https://re.beytei.com/wp-json/beytei-calls/v1/start';

      final response = await http.post(
        Uri.parse(callUrl),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: json.encode({
          'secret_key': 'BEYTEI_SECURE_2025',
          'order_id': orderId,
          'caller_type': 'driver',
          'caller_name': driverName.startsWith('مندوب منصة بيتي')
              ? driverName
              : 'مندوب منصة بيتي - $driverName',
          'caller_phone': driverPhone,
        }),
      ).timeout(const Duration(seconds: 15));

      if (!mounted) return;

      if (response.statusCode == 200) {
        final data = json.decode(response.body);

        if (data['success'] == true || data['success'] == 'true') {
          final String roomName = data['room_name']?.toString() ?? '';
          final String livekitUrl = data['livekit_url']?.toString() ?? 'wss://call.beytei.com';
          final String token = data['token']?.toString() ?? '';

          if (roomName.isEmpty || token.isEmpty) {
            _showError('فشل بدء المكالمة: بيانات المكالمة غير مكتملة من السيرفر.');
            return;
          }

          if (mounted) {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => DriverCallPage(
                  roomName: roomName,
                  livekitUrl: livekitUrl,
                  token: token,
                  customerName: 'الزبون',
                  customerPhone: customerPhone,
                  orderId: orderId,
                  sourceType: sourceType,
                  callUuid: data['uuid']?.toString() ?? '',
                ),
              ),
            );
          }
        } else {
          _showError(data['message'] ?? 'الزبون غير متصل أو لا يملك التطبيق');
        }
      } else {
        _showError('خطأ في الخادم: ${response.statusCode}');
      }
    } catch (e) {
      _showError('تأكد من اتصالك بالإنترنت أو حاول لاحقاً: $e');
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _showError(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: Colors.red.shade700,
        behavior: SnackBarBehavior.floating,
      ),
    );
    setState(() => _isLoading = false);
  }

  Widget _buildMapButtons() {
    final status = _currentDelivery['order_status'];
    if (status == 'accepted' || status == 'at_store') {
      return Row(
        children: [
          Expanded(
            child: ElevatedButton.icon(
              onPressed: _launchRestaurantMap,
              icon: const Icon(Icons.store, size: 18),
              label: const Text("خريطة المتجر", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade50,
                foregroundColor: Colors.blue,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                side: BorderSide(color: Colors.blue.shade300),
                elevation: 1,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: ElevatedButton.icon(
              onPressed: _launchCustomerMap,
              icon: const Icon(Icons.person_pin, size: 18),
              label: const Text("خريطة الزبون", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green.shade50,
                foregroundColor: Colors.green.shade800,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                side: BorderSide(color: Colors.green.shade300),
                elevation: 1,
              ),
            ),
          ),
        ],
      );
    } else if (status == 'picked_up') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: _launchCustomerMap,
          icon: const Icon(Icons.person_pin, size: 20),
          label: const Text("خريطة الزبون", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.green,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 14),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            elevation: 2,
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  // Notices are optional and handled by the server. A queued response is
  // NOT proof that WordPress or a phone has received the notification.
  Future<void> _sendDeliveryNotice(String kind) async {
    if (_isSendingNotice || _isLoading) return;
    final orderId = _currentDelivery['id']?.toString() ?? '';
    if (orderId.isEmpty) return;
    setState(() => _isSendingNotice = true);
    try {
      final result = await ApiService.sendDeliveryNotice(
          widget.authResult.token, orderId, kind);
      if (!mounted) return;
      final ok = result['success'] == true;
      final message = (result['message'] ??
          (ok ? 'تم تسجيل التنبيه للإرسال' : 'تعذر تسجيل التنبيه')).toString();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: ok ? Colors.green : Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _isSendingNotice = false);
    }
  }

  Widget _buildActionButton() {
    final status = _currentDelivery['order_status'];
    final isRestaurant = _currentDelivery['source_type']?.toString() == 'restaurant';
    final buttonStyle = ElevatedButton.styleFrom(
      padding: const EdgeInsets.symmetric(vertical: 18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
      elevation: 5,
    );

    final restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? '';
    final restaurantData = _findRestaurantInDirectory(restaurantName);
    final bool requiresBarcode = restaurantData?['requires_scan'] == true || (restaurantData?['barcode']?.toString().isNotEmpty ?? false);

    switch (status) {
      case 'accepted':
        return Column(
          children: [
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: Icon(requiresBarcode ? Icons.qr_code_scanner : Icons.store, size: 28),
                label: Text(requiresBarcode ? 'مسح باركود المطعم' : 'وصلت للمتجر'),
                onPressed: _isLoading ? null : () {
                  if (requiresBarcode) {
                    _showBarcodeScannerDialog(restaurantData?['barcode']?.toString() ?? '');
                  } else {
                    _updateStatus('at_store');
                  }
                },
                style: buttonStyle.copyWith(
                  backgroundColor: WidgetStatePropertyAll(requiresBarcode ? Colors.deepPurple : Colors.blue),
                  foregroundColor: const WidgetStatePropertyAll(Colors.white),
                ),
              ),
            ),
            if (isRestaurant) ...[
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: (_isLoading || _isSendingNotice)
                      ? null : () => _sendDeliveryNotice('restaurant_prepare'),
                  icon: const Icon(Icons.notifications_active, size: 20),
                  label: const Text('بلّغ المطعم: جهّز الطلب'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    foregroundColor: Colors.deepOrange,
                    side: const BorderSide(color: Colors.deepOrange),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            if (_canTransfer)
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.swap_horiz, size: 20),
                  label: const Text('تحويل لمطعم آخر'),
                  onPressed: _isLoading ? null : _showTransferStoreDialog,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    foregroundColor: Colors.orange,
                    side: const BorderSide(color: Colors.orange, width: 2),
                  ),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  '⏱️ يمكن التحويل بعد ${(_secondsUntilTransfer ~/ 60)}:${(_secondsUntilTransfer % 60).toString().padLeft(2, '0')}',
                  style: const TextStyle(color: Colors.grey, fontSize: 14),
                ),
              ),
          ],
        );

      case 'at_store':
        return Column(children: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              icon: const Icon(Icons.delivery_dining, size: 28),
              label: const Text('استلمت الطلب (الذهاب للزبون)'),
              onPressed: _isLoading ? null : () => _updateStatus('picked_up'),
              style: buttonStyle.copyWith(
                backgroundColor: const WidgetStatePropertyAll(Colors.orange),
                foregroundColor: const WidgetStatePropertyAll(Colors.white),
              ),
            ),
          ),
          if (isRestaurant) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: (_isLoading || _isSendingNotice)
                    ? null : () => _sendDeliveryNotice('restaurant_prepare'),
                icon: const Icon(Icons.notifications_active, size: 20),
                label: const Text('بلّغ المطعم: جهّز الطلب'),
              ),
            ),
          ],
        ]);
      case 'picked_up':
        return Column(
          children: [
            if (isRestaurant) ...[
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: (_isLoading || _isSendingNotice)
                      ? null : () => _sendDeliveryNotice('customer_near'),
                  icon: const Icon(Icons.near_me, size: 20),
                  label: const Text('أنا قريب من الزبون'),
                ),
              ),
              const SizedBox(height: 12),
            ],
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.check_circle, size: 28),
                label: const Text('تم التسليم (المبلغ كامل)'),
                onPressed: _isLoading ? null : () => _updateStatus('delivered'),
                style: buttonStyle.copyWith(
                  backgroundColor: const WidgetStatePropertyAll(Colors.green),
                  foregroundColor: const WidgetStatePropertyAll(Colors.white),
                ),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.receipt_long, size: 20),
                label: const Text('تم التسليم (يوجد خصم / رفع فاتورة)'),
                onPressed: _isLoading ? null : _showReceiptUploadDialog,
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  foregroundColor: Colors.indigo,
                  side: const BorderSide(color: Colors.indigo, width: 2),
                ),
              ),
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }

  void _showBarcodeScannerDialog(String expectedBarcode) {
    final String restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? 'المطعم';
    MobileScannerController? cameraController;
    bool isProcessing = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          if (cameraController == null) {
            cameraController = MobileScannerController(
              detectionSpeed: DetectionSpeed.normal,
              facing: CameraFacing.back,
              torchEnabled: false,
            );
          }

          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Row(
              children: [
                const Icon(Icons.qr_code_scanner, color: Colors.deepPurple),
                const SizedBox(width: 10),
                Expanded(
                  child: Text('مسح باركود $restaurantName', style: const TextStyle(fontSize: 16)),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 300,
              child: Column(
                children: [
                  const Text('وجّه الكاميرا نحو الباركود الملصق في المطعم', textAlign: TextAlign.center, style: TextStyle(fontSize: 14, color: Colors.grey)),
                  const SizedBox(height: 15),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(15),
                      child: Stack(
                        children: [
                          MobileScanner(
                            controller: cameraController!,
                            onDetect: (capture) {
                              if (isProcessing) return;
                              final List<Barcode> barcodes = capture.barcodes;
                              if (barcodes.isNotEmpty && barcodes.first.rawValue != null) {
                                final scannedCode = barcodes.first.rawValue!;
                                setDialogState(() { isProcessing = true; });
                                _verifyBarcode(scannedCode, expectedBarcode, ctx, () {
                                  setDialogState(() { isProcessing = false; });
                                });
                              }
                            },
                          ),
                          Center(
                            child: Container(
                              width: 200,
                              height: 200,
                              decoration: BoxDecoration(
                                border: Border.all(color: isProcessing ? Colors.orange : Colors.green, width: 4),
                                borderRadius: BorderRadius.circular(15),
                              ),
                            ),
                          ),
                          Positioned(
                            bottom: 10, left: 0, right: 0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              color: Colors.black54,
                              child: Text(
                                isProcessing ? '⏳ جاري التحقق...' : '🔍 جاري المسح...',
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  cameraController?.dispose();
                  Navigator.pop(ctx);
                },
                child: const Text('إلغاء'),
              ),
            ],
          );
        },
      ),
    ).then((_) {
      cameraController?.dispose();
    });
  }

  void _verifyBarcode(String scanned, String expected, BuildContext ctx, VoidCallback onRetry) {
    if (scanned.trim() == expected.trim()) {
      Navigator.pop(ctx);
      _updateStatus('at_store');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.white),
              SizedBox(width: 10),
              Expanded(child: Text('✅ تم التحقق بنجاح! تم تسجيل وصولك للمطعم.', style: TextStyle(fontWeight: FontWeight.bold))),
            ],
          ),
          backgroundColor: Colors.green.shade700,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.error_outline, color: Colors.white),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: const [
                    Text('❌ باركود خاطئ!', style: TextStyle(fontWeight: FontWeight.bold)),
                    SizedBox(height: 4),
                    Text('الباركود الذي قمت بمسحه غير مطابق لهذا الطلب.', style: TextStyle(fontSize: 12)),
                  ],
                ),
              ),
            ],
          ),
          backgroundColor: Colors.red.shade800,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 4),
        ),
      );
      Future.delayed(const Duration(seconds: 1), onRetry);
    }
  }

  void _showTransferStoreDialog() {
    String? selectedStoreName;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 28),
                SizedBox(width: 10),
                Expanded(child: Text('تحويل لمطعم آخر', style: TextStyle(fontSize: 16))),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(10), border: Border.all(color: Colors.red.shade300, width: 2)),
                  child: const Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('⚠️ تحذير هام!', style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold, fontSize: 14)),
                      SizedBox(height: 5),
                      Text('• يجب الحصول على موافقة الزبون قبل تحويل الطلب.\n• بدون موافقة الزبون، سيتم إيقاف حسابك.\n• اختر المطعم الجديد من القائمة المنسدلة فقط.', style: TextStyle(fontSize: 12, color: Colors.black87, height: 1.5)),
                    ],
                  ),
                ),
                const SizedBox(height: 15),
                Autocomplete<Map<String, dynamic>>(
                  optionsBuilder: (TextEditingValue textEditingValue) {
                    if (textEditingValue.text.isEmpty) return const Iterable<Map<String, dynamic>>.empty();
                    final query = textEditingValue.text.toLowerCase();
                    return _restaurantsDirectory.where((rest) {
                      final name = (rest['name']?.toString() ?? '').toLowerCase();
                      return name.contains(query);
                    });
                  },
                  displayStringForOption: (option) => option['name']?.toString() ?? '',
                  onSelected: (option) {
                    setDialogState(() { selectedStoreName = option['name']?.toString(); });
                  },
                  fieldViewBuilder: (context, textEditingController, focusNode, onFieldSubmitted) {
                    return TextField(
                      controller: textEditingController,
                      focusNode: focusNode,
                      onChanged: (val) {
                        if (selectedStoreName != null && val != selectedStoreName) {
                          setDialogState(() { selectedStoreName = null; });
                        }
                      },
                      decoration: InputDecoration(
                        labelText: 'اسم المطعم الجديد',
                        hintText: 'ابحث عن اسم المطعم...',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        prefixIcon: const Icon(Icons.search),
                      ),
                    );
                  },
                  optionsViewBuilder: (context, onSelected, options) {
                    return Align(
                      alignment: Alignment.topLeft,
                      child: Material(
                        elevation: 4,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 200, maxWidth: 250),
                          child: ListView.builder(
                            padding: EdgeInsets.zero,
                            shrinkWrap: true,
                            itemCount: options.length,
                            itemBuilder: (BuildContext context, int index) {
                              final option = options.elementAt(index);
                              return ListTile(
                                leading: const Icon(Icons.store, color: Colors.indigo),
                                title: Text(option['name']?.toString() ?? ''),
                                onTap: () => onSelected(option),
                              );
                            },
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
              ElevatedButton(
                onPressed: selectedStoreName == null ? null : () async {
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (ctx2) => AlertDialog(
                      title: const Text('تأكيد نهائي'),
                      content: Text('هل أنت متأكد من تحويل الطلب إلى:\n"$selectedStoreName"؟'),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(ctx2, false), child: const Text('لا')),
                        ElevatedButton(
                          onPressed: () => Navigator.pop(ctx2, true),
                          style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
                          child: const Text('نعم، تحويل'),
                        ),
                      ],
                    ),
                  );

                  if (confirmed != true) return;

                  Navigator.pop(ctx);
                  setState(() => _isLoading = true);

                  try {
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.remove('transfer_timer_end_${_currentDelivery['id']}');

                    final res = await ApiService.transferOrderToNewRestaurant(
                      widget.authResult.token,
                      _currentDelivery['id'].toString(),
                      selectedStoreName!,
                    );

                    if (res['success'] == true) {
                      setState(() {
                        _currentDelivery = BeyteiDeliveryItemDetailsV6.preserveDetails(
                            res['delivery_order'], _currentDelivery);
                        _isLoading = false;
                      });
                      widget.onDataChanged();
                      _startTransferTimer();
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('✅ تم التحويل إلى $selectedStoreName. امسح الباركود الجديد.'), backgroundColor: Colors.green),
                      );
                    } else {
                      setState(() => _isLoading = false);
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res['message'] ?? 'فشل التحويل'), backgroundColor: Colors.red));
                    }
                  } catch (e) {
                    setState(() => _isLoading = false);
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red));
                  }
                },
                style: ElevatedButton.styleFrom(backgroundColor: selectedStoreName == null ? Colors.grey : Colors.orange),
                child: const Text('تحويل'),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showCancellationReasonDialog() {
    final TextEditingController reasonController = TextEditingController();
    bool isCancelling = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: const Text('سبب الإلغاء', style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold)),
              content: TextField(
                controller: reasonController,
                maxLines: 3,
                enabled: !isCancelling,
                decoration: InputDecoration(
                  hintText: 'اكتب سبب إلغاء الطلب هنا...',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              actions: [
                TextButton(
                    onPressed: isCancelling ? null : () => Navigator.pop(ctx),
                    child: const Text('تراجع')
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                  onPressed: isCancelling ? null : () async {
                    if (reasonController.text.trim().isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يجب كتابة سبب الإلغاء'), backgroundColor: Colors.orange));
                      return;
                    }
                    setDialogState(() => isCancelling = true);
                    bool success = await _cancelOrderWithReason(reasonController.text.trim());
                    if (success) {
                      if (ctx.mounted) Navigator.pop(ctx);
                    } else {
                      setDialogState(() => isCancelling = false);
                    }
                  },
                  child: isCancelling
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                      : const Text('تأكيد الإلغاء'),
                ),
              ],
            );
          }
      ),
    );
  }

  Future<bool> _cancelOrderWithReason(String reason) async {
    try {
      final res = await ApiService.cancelOrderWithReason(
        widget.authResult.token,
        _currentDelivery['id'].toString(),
        reason,
      );

      if (res['success'] == true) {
        widget.onDeliveryFinished();
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('✅ تم إلغاء الطلب'), backgroundColor: Colors.green));
        return true;
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res['message'] ?? 'فشل الإلغاء'), backgroundColor: Colors.red));
        return false;
      }
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red));
      return false;
    }
  }

  void _showReceiptUploadDialog() {
    File? imageFile;
    bool isUploading = false;
    final double discountAmount = double.tryParse(_currentDelivery['discount_amount']?.toString() ?? '0') ?? 0;
    final String formattedDiscount = NumberFormat('#,###').format(discountAmount);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setModalState) {
            return Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom, left: 20, right: 20, top: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text("إثبات تسليم بخصم", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 10),
                  if (discountAmount > 0)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      margin: const EdgeInsets.only(bottom: 15),
                      decoration: BoxDecoration(color: Colors.green.shade50, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.green.shade200)),
                      child: Row(
                        children: [
                          const Icon(Icons.account_balance_wallet, color: Colors.green, size: 28),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text("مبلغ التعويض", style: TextStyle(fontSize: 12, color: Colors.grey)),
                                Text("$formattedDiscount د.ع", style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.green)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  Container(
                    padding: const EdgeInsets.all(12),
                    margin: const EdgeInsets.only(bottom: 15),
                    decoration: BoxDecoration(color: Colors.orange.shade50, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.orange.shade200)),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline, color: Colors.orange.shade700, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            "⏳ سيتم إضافة المبلغ إلى رصيدك 'المعلق' بانتظار مراجعة التيم ليدر. بعد الموافقة، سينتقل إلى رصيدك 'المعتمد' ويُخصم من ذمتك للمنصة عند التصفير.",
                            style: TextStyle(color: Colors.orange.shade900, fontSize: 12, fontWeight: FontWeight.w500, height: 1.4),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Text("يُرجى التقاط صورة واضحة لفاتورة المطعم التي توضح قيمة الخصم.", style: TextStyle(color: Colors.grey, height: 1.5)),
                  const SizedBox(height: 25),
                  InkWell(
                    onTap: () async {
                      final ImagePicker picker = ImagePicker();
                      final XFile? image = await picker.pickImage(source: ImageSource.camera, imageQuality: 50);
                      if (image != null) {
                        setModalState(() { imageFile = File(image.path); });
                      }
                    },
                    child: Container(
                      height: 180,
                      width: double.infinity,
                      decoration: BoxDecoration(color: Colors.grey.shade50, border: Border.all(color: Colors.indigo.shade200, width: 2, style: BorderStyle.solid), borderRadius: BorderRadius.circular(15)),
                      child: imageFile == null
                          ? const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [Icon(Icons.camera_alt, size: 50, color: Colors.indigo), SizedBox(height: 10), Text("التقط صورة الفاتورة", style: TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold))],
                      )
                          : ClipRRect(borderRadius: BorderRadius.circular(13), child: Image.file(imageFile!, fit: BoxFit.cover)),
                    ),
                  ),
                  const SizedBox(height: 30),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      onPressed: isUploading
                          ? null
                          : () async {
                        if (imageFile == null) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("يرجى التقاط صورة الفاتورة أولاً")));
                          return;
                        }
                        setModalState(() => isUploading = true);
                        final bytes = await imageFile!.readAsBytes();
                        final base64Image = base64Encode(bytes);

                        final res = await ApiService.uploadReceiptForCompensation(widget.authResult.token, _currentDelivery['id'].toString(), base64Image, 0.0);

                        setModalState(() => isUploading = false);
                        Navigator.pop(ctx);

                        if (res['success'] == true) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text("✅ تم رفع الفاتورة!\nسيتم إضافة $formattedDiscount د.ع إلى رصيدك المعلق بانتظار مراجعة التيم ليدر.", style: const TextStyle(fontSize: 13)),
                              backgroundColor: Colors.green,
                              duration: const Duration(seconds: 5),
                            ),
                          );
                          widget.onDeliveryFinished();
                        } else {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res['message'] ?? "فشل الرفع"), backgroundColor: Colors.red));
                        }
                      },
                      style: ElevatedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 15), backgroundColor: Colors.indigo, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                      child: isUploading
                          ? const CircularProgressIndicator(color: Colors.white)
                          : const Text("تأكيد التسليم ورفع الفاتورة", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ========================================================================
  // 🏗️ بناء الواجهة الرئيسية (مع إظهار ملاحظة الزبون مباشرة على الشاشة)
  // ========================================================================
  @override
  Widget build(BuildContext context) {
    final status = _currentDelivery['order_status'] ?? 'pending';
    IconData stateIcon = Icons.local_shipping;
    String stateTitle = "جارِ التوصيل";
    Color stateColor = Colors.blue;
    String locationText = _currentDelivery['pickup_location_name'] ?? '';

    if (status == 'accepted') {
      stateIcon = Icons.store_mall_directory;
      stateTitle = "تجه للمتجر";
      stateColor = Colors.blue;
      locationText = "المتجر: ${_currentDelivery['pickup_location_name']}";
    } else if (status == 'picked_up') {
      stateIcon = Icons.person_pin_circle;
      stateTitle = "تجه للزبون";
      stateColor = Colors.orange;
      locationText = "الزبون: ${_currentDelivery['destination_address']}";
    }

    final restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? '';
    final customerAddress = (_currentDelivery['destination_address'] ?? '').toString().trim();
    final restaurantData = _findRestaurantInDirectory(restaurantName);
    final bool hasRestaurantPhone = restaurantData?['phone']?.toString().isNotEmpty ?? false;

    // 🔥 استخراج الملاحظة للشاشة الرئيسية
    final bool hasActiveNotes = BeyteiDeliveryItemDetailsV6.hasNotes(_currentDelivery);

    return Scaffold(
      backgroundColor: Colors.grey[100],
      appBar: AppBar(
        title: Text(stateTitle, style: const TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
        backgroundColor: stateColor,
        foregroundColor: Colors.white,
        elevation: 0,
        actions: [
          IconButton(
            icon: _isLoadingDirectory
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                : const Icon(Icons.refresh),
            tooltip: "تحديث دليل المطاعم",
            onPressed: _isLoadingDirectory ? null : () => _loadRestaurantsDirectory(showLoading: true),
          ),
          IconButton(
            icon: const Icon(Icons.call),
            tooltip: "اتصل بالزبون",
            onPressed: _callCustomer,
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20.0),
        child: Column(
          children: [
            // V8: do not hide customer remarks under the distance card.
            if (hasActiveNotes) BeyteiDeliveryItemDetailsV6.notesBanner(_currentDelivery,
                onTap: _showOrderDetailsDialog),
            BeyteiDeliveryItemDetailsV6.choicesBanner(_currentDelivery),
            if ((_currentDelivery['source_type'] ?? 'restaurant') == 'restaurant' &&
                ['accepted', 'at_store'].contains(
                    (_currentDelivery['order_status'] ?? _currentDelivery['status'] ?? '').toString()))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      backgroundColor: const Color(0xFFE8F4FD),
                      foregroundColor: const Color(0xFF0876C9),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                      side: const BorderSide(color: Color(0xFFB8DDF6)),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    onPressed: () async {
                      final saved = await Navigator.push<bool>(context, MaterialPageRoute(
                        builder: (_) => DriverOrderAdjustmentPage(
                          order: _currentDelivery,
                          bearerToken: widget.authResult.token,
                        ),
                      ));
                      if (saved != true || !mounted) return;
                      try {
                        final active = await ApiService.getMyActiveDeliveriesList(
                          widget.authResult.token,
                        );
                        if (!mounted) return;
                        for (final entry in active) {
                          if (entry is Map &&
                              entry['id']?.toString() == _currentDelivery['id']?.toString()) {
                            setState(() => _currentDelivery =
                                BeyteiDeliveryItemDetailsV6.preserveDetails(
                                    Map<String, dynamic>.from(entry), _currentDelivery));
                            break;
                          }
                        }
                      } catch (_) {
                        // The edit was already saved; a refresh failure must not
                        // hide the current order or blank the driver's screen.
                      }
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('تم حفظ التعديل بنجاح'),
                        ));
                      }
                    },
                    child: const Row(children: [
                      Icon(Icons.edit_note, size: 26),
                      SizedBox(width: 10),
                      Expanded(child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('تعديل محتويات الطلب',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                          SizedBox(height: 3),
                          Text('إزالة غير المتوفر · تعديل السعر · إضافة منتج',
                              style: TextStyle(fontSize: 12)),
                        ],
                      )),
                      Icon(Icons.chevron_left, size: 22),
                    ]),
                  ),
                ),
              ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(30),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.1), blurRadius: 10, offset: const Offset(0, 5))],
              ),
              child: Column(
                children: [
                  CircleAvatar(radius: 40, backgroundColor: stateColor.withOpacity(0.1), child: Icon(stateIcon, size: 40, color: stateColor)),
                  const SizedBox(height: 15),
                  Text(_distanceToTargetString, style: TextStyle(fontSize: 36, fontWeight: FontWeight.bold, color: stateColor)),
                  const SizedBox(height: 5),
                  Text("المسافة المتبقية", style: TextStyle(color: Colors.grey[600], fontSize: 14)),
                  const Divider(height: 30),
                  Text(locationText, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  if ((status == 'accepted' || status == 'at_store') &&
                      customerAddress.isNotEmpty &&
                      customerAddress != 'العنوان' &&
                      customerAddress != 'غير معروف')
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(top: 14),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEDF7FF),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFBFDFF8)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Row(children: [
                            Icon(Icons.location_on_outlined, size: 19, color: Color(0xFF0876C9)),
                            SizedBox(width: 7),
                            Text('عنوان الزبون', style: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0876C9))),
                          ]),
                          const SizedBox(height: 7),
                          Text(customerAddress,
                            textDirection: ui.TextDirection.rtl,
                            textAlign: TextAlign.right,
                            maxLines: 5,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 15, height: 1.45,
                                fontWeight: FontWeight.w600, color: Color(0xFF172D44)),
                          ),
                        ],
                      ),
                    ),
                  if (restaurantData != null) ...[
                    const SizedBox(height: 15),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(color: Colors.blue.shade50, borderRadius: BorderRadius.circular(10), border: Border.all(color: Colors.blue.shade200)),
                      child: Column(
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(restaurantData['requires_scan'] == true ? Icons.qr_code : Icons.store, color: Colors.blue, size: 20),
                              const SizedBox(width: 8),
                              Text(
                                restaurantData['requires_scan'] == true ? '🔐 يتطلب مسح باركود' : '✅ لا يتطلب باركود',
                                style: TextStyle(color: Colors.blue.shade800, fontWeight: FontWeight.bold, fontSize: 14),
                              ),
                            ],
                          ),
                          if (hasRestaurantPhone) ...[
                            const SizedBox(height: 5),
                            Text('📞 ${restaurantData['phone']}', style: TextStyle(color: Colors.blue.shade700, fontSize: 13)),
                          ],
                        ],
                      ),
                    ),
                  ],
                  if (_lastDirectoryUpdate != null) ...[
                    const SizedBox(height: 8),
                    Text('🕐 آخر تحديث: $_lastDirectoryUpdate', style: TextStyle(color: Colors.grey.shade500, fontSize: 11)),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      final String realOrderId = _currentDelivery['source_order_id']?.toString() ?? _currentDelivery['id'].toString();
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => DriverChatPage(
                            orderId: realOrderId,
                            customerName: _currentDelivery['customer_name'] ?? 'الزبون',
                            driverId: widget.authResult.userId,
                            driverName: widget.authResult.displayName ?? 'سائق بيتي',
                            customerFcmToken: _currentDelivery['end_customer_fcm'] ?? _currentDelivery['customer_fcm_token'],
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.chat_bubble_rounded, size: 20),
                    label: const Text("محادثة", style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.indigo, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), elevation: 2),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: ElevatedButton.icon(
                    onPressed: _startInternalCall,
                    icon: const Icon(Icons.headset_mic, size: 20),
                    label: const Text("مجاني", style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.lightBlue, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), elevation: 2),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 55,
                  height: 50,
                  child: ElevatedButton(
                    onPressed: _callCustomer,
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.green, padding: EdgeInsets.zero, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), side: const BorderSide(color: Colors.green, width: 2), elevation: 0),
                    child: const Icon(Icons.phone),
                  ),
                ),
                if (hasRestaurantPhone) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 55,
                    height: 50,
                    child: ElevatedButton(
                      onPressed: _callRestaurant,
                      style: ElevatedButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.orange, padding: EdgeInsets.zero, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), side: const BorderSide(color: Colors.orange, width: 2), elevation: 0),
                      child: const Icon(Icons.store_mall_directory),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 20),
            _buildMapButtons(),
            const SizedBox(height: 15),
            Card(
              elevation: 2,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                onTap: _showOrderDetailsDialog,
                leading: const CircleAvatar(backgroundColor: Colors.orange, child: Icon(Icons.shopping_basket, color: Colors.white)),
                title: const Text("عرض محتويات الطلب", style: TextStyle(fontWeight: FontWeight.bold)),
                trailing: const Icon(Icons.arrow_forward_ios, size: 16),
              ),
            ),
            const SizedBox(height: 40),
            SizedBox(
              width: double.infinity,
              height: 55,
              child: OutlinedButton.icon(
                onPressed: _launchWaze,
                icon: const Icon(Icons.map, size: 26),
                label: const Text("فتح الخريطة العامة في Waze", style: TextStyle(fontSize: 18)),
                style: OutlinedButton.styleFrom(side: BorderSide(color: stateColor, width: 2), foregroundColor: stateColor, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
              ),
            ),
            const SizedBox(height: 16),
            _buildActionButton(),
            const SizedBox(height: 20),
            if (status != 'delivered' && status != 'cancelled')
              TextButton.icon(
                onPressed: _showCancellationReasonDialog,
                icon: const Icon(Icons.cancel, color: Colors.red, size: 18),
                label: const Text("إلغاء الرحلة (مع سبب)", style: TextStyle(color: Colors.red, fontSize: 16, fontWeight: FontWeight.bold)),
              ),
          ],
        ),
      ),
    );
  }
}


class DriverPerformanceScreen extends StatefulWidget {
  const DriverPerformanceScreen({Key? key}) : super(key: key);

  @override
  State<DriverPerformanceScreen> createState() =>
      _DriverPerformanceScreenState();
}

class _DriverPerformanceScreenState extends State<DriverPerformanceScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  bool _isLoading = true;

  Map<String, dynamic>? _myStats;
  Map<String, dynamic>? _leaderboard;
  Map<String, dynamic>? _overtakeData;
  Map<String, dynamic>? _previousChampion;
  Map<String, dynamic>? _zoneIncentives;
  Map<String, dynamic>? _weeklyProgress;
  Map<String, dynamic>? _customerRatings;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _fetchAllData();
  }

  Future<String?> _getToken() async {
    // The actual driver login stores the api_token in FlutterSecureStorage.
    final auth = await ApiService.getStoredAuthData();
    return auth?.token;
  }

  Future<void> _fetchAllData() async {
    if (!mounted) return;
    setState(() { _isLoading = true; _loadError = null; });
    try {
      final token = await _getToken();
      if (token == null || token.isEmpty) {
        throw StateError('جلسة الدخول منتهية. يرجى تسجيل الدخول مجدداً.');
      }
      final headers = {'Authorization': 'Bearer $token', 'Accept': 'application/json'};
      // Just two reads, on page open or explicit refresh. No periodic polling.
      final responses = await Future.wait([
        http.get(Uri.parse('https://de.beytei.com/api/driver/stats/performance'), headers: headers)
            .timeout(const Duration(seconds: 20)),
        http.get(Uri.parse('https://de.beytei.com/api/driver/stats/leaderboard'), headers: headers)
            .timeout(const Duration(seconds: 20)),
      ]);
      final perfResponse = responses[0];
      if (perfResponse.statusCode != 200) {
        throw StateError('تعذر جلب المنافسة: HTTP ${perfResponse.statusCode}');
      }
      final perf = json.decode(perfResponse.body);
      if (perf is! Map || perf['success'] != true) {
        throw StateError('بيانات المنافسة غير صالحة');
      }
      Map<String, dynamic>? leaders;
      if (responses[1].statusCode == 200) {
        final result = json.decode(responses[1].body);
        if (result is Map && result['success'] == true) {
          leaders = Map<String, dynamic>.from(result);
        }
      }
      if (!mounted) return;
      setState(() {
        _myStats = Map<String, dynamic>.from(perf['my_data'] ?? {});
        _customerRatings = Map<String, dynamic>.from(perf['ratings'] ?? {});
        _weeklyProgress = Map<String, dynamic>.from(perf['weekly_progress'] ?? {});
        _overtakeData = perf['overtake'] is Map ? Map<String,dynamic>.from(perf['overtake']) : null;
        _previousChampion = perf['previous_week_champion'] is Map ? Map<String,dynamic>.from(perf['previous_week_champion']) : null;
        _zoneIncentives = perf['zone_incentives'] is Map ? Map<String,dynamic>.from(perf['zone_incentives']) : null;
        _leaderboard = leaders;
      });
    } catch (e) {
      if (mounted) setState(() => _loadError = e.toString());
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: ui.TextDirection.rtl,  // ← استخدم ui. هنا
      child: Scaffold(
        backgroundColor: const Color(0xFF0F1729),
        body: _isLoading
            ? const Center(child: CircularProgressIndicator(color: Color(0xFFFFD700)))
            : _loadError != null
            ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error_outline, color: Colors.orangeAccent, size: 44),
            const SizedBox(height: 12),
            Text(_loadError!, style: const TextStyle(color: Colors.white), textAlign: TextAlign.center),
            const SizedBox(height: 12),
            ElevatedButton(onPressed: _fetchAllData, child: const Text('إعادة المحاولة')),
          ],
        )))
            : CustomScrollView(
          slivers: [
            _buildAppBar(),
            SliverToBoxAdapter(child: _buildHeroStatsCard()),
            SliverToBoxAdapter(child: _buildWeeklyProgressCard()),
            SliverToBoxAdapter(child: _buildOvertakeChallengeCard()),
            if (_previousChampion != null)
              SliverToBoxAdapter(child: _buildChampionCard()),
            SliverToBoxAdapter(child: _buildTabsHeader()),
            SliverFillRemaining(
              child: TabBarView(
                controller: _tabController,
                children: [
                  _buildLeaderboardTab(),
                  _buildRewardsTab(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
  // ═══════════════════════════════════════════════════════
  // AppBar مع تأثيرات Gradient
  // ═══════════════════════════════════════════════════════
  Widget _buildAppBar() {
    return SliverAppBar(
      expandedHeight: 120,
      floating: false,
      pinned: true,
      backgroundColor: const Color(0xFF0F1729),
      flexibleSpace: FlexibleSpaceBar(
        title: const Text(
          'أدائي ومنافساتي',
          style: TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: 20,
          ),
        ),
        background: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: [
                Color(0xFF1A237E),
                Color(0xFF3949AB),
                Color(0xFF5C6BC0),
              ],
            ),
          ),
          child: Stack(
            children: [
              Positioned(
                top: -30,
                right: -30,
                child: Container(
                  width: 120,
                  height: 120,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withOpacity(0.1),
                  ),
                ),
              ),
              Positioned(
                bottom: -20,
                left: -20,
                child: Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withOpacity(0.08),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        IconButton(
          icon: const Icon(Icons.refresh, color: Colors.white),
          onPressed: _fetchAllData,
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  // البطاقة الرئيسية (Hero Stats)
  // ═══════════════════════════════════════════════════════
  Widget _buildHeroStatsCard() {
    final score = double.tryParse('${_myStats?['current_score'] ?? 0}') ?? 0.0;
    final rank = score > 0
        ? (int.tryParse('${_myStats?['current_rank'] ?? 0}') ?? 0)
        : 0;
    final highest = int.tryParse('${_myStats?['highest_rank_achieved'] ?? 0}') ?? 0;
    final consecutive = int.tryParse('${_myStats?['consecutive_perfect_orders'] ?? 0}') ?? 0;
    final ratingAverage = double.tryParse('${_customerRatings?['average'] ?? 0}') ?? 0.0;
    final ratingCount = int.tryParse('${_customerRatings?['total_count'] ?? 0}') ?? 0;
    final zoneName = _myStats?['zone_name']?.toString() ?? '';
    final zoneCount = _myStats?['zone_driver_count']?.toString() ?? '-';

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFFFD700),
              Color(0xFFFFA000),
              Color(0xFFFF6F00),
            ],
          ),
          borderRadius: BorderRadius.circular(24),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFFFD700).withOpacity(0.3),
              blurRadius: 20,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Column(
          children: [
            // الترتيب الرئيسي
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  rank == 1
                      ? Icons.emoji_events
                      : rank == 2
                      ? Icons.workspace_premium
                      : Icons.military_tech,
                  size: 40,
                  color: Colors.white,
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'ترتيبك الحالي',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 14,
                      ),
                    ),
                    Text(
                      rank > 0 ? '#$rank' : '—',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 42,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text('من $zoneCount سائق • $zoneName',
                style: const TextStyle(color: Colors.white, fontSize: 13)),
            const SizedBox(height: 12),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const Icon(Icons.star, color: Colors.white, size: 24),
              const SizedBox(width: 8),
              Text(ratingCount == 0 ? 'لا توجد تقييمات بعد'
                  : '${ratingAverage.toStringAsFixed(2)} / 5  •  $ratingCount تقييم',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 17)),
            ]),
            const SizedBox(height: 20),
            const Divider(color: Colors.white24, thickness: 1),
            const SizedBox(height: 20),

            // الإحصائيات
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildStatItem('نقاطي', score.toStringAsFixed(1), Icons.stars),
                _buildStatItem(
                    'أعلى ترتيب', '#$highest', Icons.trending_up),
                _buildStatItem(
                    'سلسلة مثالية', '$consecutive', Icons.local_fire_department),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatItem(String label, String value, IconData icon) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.2),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: Colors.white, size: 24),
        ),
        const SizedBox(height: 8),
        Text(
          value,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.bold,
          ),
        ),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 11,
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  // بطاقة التحدي (Overtake Challenge) - لحظية
  // ═══════════════════════════════════════════════════════
  Widget _buildWeeklyProgressCard() {
    final completed = int.tryParse('${_weeklyProgress?['completed'] ?? 0}') ?? 0;
    final target = int.tryParse('${_weeklyProgress?['target'] ?? 50}') ?? 50;
    final double fraction = target > 0 ? (completed / target).clamp(0.0, 1.0).toDouble() : 0.0;
    return Card(
      color: const Color(0xFF1E293B),
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Padding(padding: const EdgeInsets.all(16), child: Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('طلباتك المكتملة خلال آخر 7 أيام',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
        const SizedBox(height: 9),
        LinearProgressIndicator(value: fraction, minHeight: 10,
            backgroundColor: Colors.white24, color: Colors.tealAccent),
        const SizedBox(height: 8),
        Text('$completed / $target طلب — حصة الطلبات في نقاط المنافسة',
            style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 5),
        const Text('هذا شريط طلبات حقيقي من السيرفر، وليس عدد الطلبات التي تضمن تجاوز المنافس.',
            style: TextStyle(color: Colors.white54, fontSize: 11)),
      ],
      )),
    );
  }

  // V12: only show the driver directly AHEAD. Counts come from Laravel's
  // simulated 4.5+ average reviews and fast completed deliveries, never locally.
  Widget _buildOvertakeChallengeCard() {
    final myScore = double.tryParse('${_myStats?['current_score'] ?? 0}') ?? 0.0;
    final myRank = myScore > 0
        ? (int.tryParse('${_myStats?['current_rank'] ?? 0}') ?? 0)
        : 0;
    final data = _overtakeData;
    final isLeader = myRank == 1 && data == null;

    if (data == null) {
      return Container(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [Color(0xFF192F60), Color(0xFF29498D)]),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: const Color(0xFF4567A8)),
        ),
        child: Row(
          children: [
            Container(
              width: 52, height: 52,
              decoration: BoxDecoration(color: const Color(0x33F8C85D), borderRadius: BorderRadius.circular(16)),
              child: Icon(isLeader ? Icons.emoji_events_rounded : Icons.query_stats_rounded,
                  color: const Color(0xFFFFD36A), size: 29),
            ),
            const SizedBox(width: 14),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(isLeader ? 'أنت متصدر منطقتك!' : 'تحدي المركز القادم',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Colors.white)),
              const SizedBox(height: 5),
              Text(isLeader
                  ? 'حافظ على المركز الأول بإكمال الطلبات وتقديم خدمة ممتازة.'
                  : 'ستظهر الطلبات المطلوبة عندما يكتمل تحديث الترتيب في منطقتك.',
                  style: const TextStyle(fontSize: 12.5, color: Color(0xFFCDD9F1), height: 1.5)),
            ])),
          ],
        ),
      );
    }

    final action = data['action_required'] is Map
        ? Map<String, dynamic>.from(data['action_required'])
        : <String, dynamic>{};
    final nextRank = int.tryParse('${data['target_rank'] ?? 0}') ?? 0;
    final targetName = '${data['target_driver_name'] ?? 'السائق المنافس'}';
    final needed = int.tryParse('${action['needed_orders']}');
    final targetScore = double.tryParse('${data['target_score'] ?? 0}') ?? 0.0;
    final ratingLabel = '${action['required_rating'] ?? 'متوسط تقييم 4.5 نجوم أو أعلى'}';
    final prizeKey = nextRank == 1 ? 'prize_1st' : nextRank == 2 ? 'prize_2nd' : 'prize_3rd';
    final rawPrize = nextRank >= 1 && nextRank <= 3
        ? (_zoneIncentives?[prizeKey]?.toString().trim() ?? '') : '';
    final hasPrize = rawPrize.isNotEmpty && rawPrize != '0';
    final prizeText = rawPrize.contains('نقطة') || rawPrize.contains('نقاط')
        ? rawPrize : '$rawPrize نقطة';

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [Color(0xFF152A5B), Color(0xFF21478E), Color(0xFF3266C4)],
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: const Color(0xFF6289CC).withOpacity(0.65)),
        boxShadow: [BoxShadow(color: const Color(0xFF1D4A96).withOpacity(0.28), blurRadius: 18, offset: const Offset(0, 8))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42, height: 42,
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.12), borderRadius: BorderRadius.circular(13)),
                child: const Icon(Icons.emoji_events_rounded, color: Color(0xFFFFD369), size: 24),
              ),
              const SizedBox(width: 10),
              const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('تحدي المركز القادم',
                    style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
                SizedBox(height: 3),
                Text('خطوتك التالية نحو الصدارة',
                    style: TextStyle(color: Color(0xFFBFD1F4), fontSize: 11.5)),
              ])),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(color: const Color(0xFF24417A), borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: Colors.white24)),
                child: Text('المركز #$nextRank',
                    style: const TextStyle(fontWeight: FontWeight.w800, color: Color(0xFFFFD369), fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.095),
              borderRadius: BorderRadius.circular(15),
              border: Border.all(color: Colors.white.withOpacity(0.13)),
            ),
            child: Row(
              children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('مركزك الحالي', style: TextStyle(color: Color(0xFFBFCEE9), fontSize: 11)),
                  const SizedBox(height: 3),
                  Text('#$myRank', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 25)),
                  Text('${myScore.toStringAsFixed(2)} نقطة',
                      style: const TextStyle(color: Color(0xFFE2ECFF), fontSize: 11.5)),
                ])),
                const Icon(Icons.arrow_back_rounded, color: Color(0xFFFFD369), size: 29),
                const SizedBox(width: 9),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('المركز الأعلى', style: TextStyle(color: Color(0xFFBFCEE9), fontSize: 11)),
                  const SizedBox(height: 3),
                  Text('#$nextRank', style: const TextStyle(color: Color(0xFFFFD369), fontWeight: FontWeight.w900, fontSize: 25)),
                  Text('$targetName · ${targetScore.toStringAsFixed(2)} نقطة',
                      overflow: TextOverflow.ellipsis,
                      maxLines: 2,
                      style: const TextStyle(color: Color(0xFFE2ECFF), fontSize: 11.5)),
                ])),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Center(child: Column(children: [
            if (needed != null) ...[
              Text('$needed',
                  style: const TextStyle(fontSize: 57, fontWeight: FontWeight.w900, color: Colors.white, height: 1.05)),
              const SizedBox(height: 4),
              const Text('طلبات مكتملة تقريباً لتجاوز المركز الأعلى',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 13.5)),
            ] else ...[
              const Icon(Icons.insights_rounded, color: Color(0xFFFFD369), size: 40),
              const SizedBox(height: 8),
              const Text('الهدف يحتاج أداءً أعلى',
                  style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 16)),
              const SizedBox(height: 3),
              const Text('لم يتوفر تقدير كافٍ ضمن نطاق المحاكاة الحالي.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Color(0xFFDFE9FF), fontSize: 12)),
            ],
          ])),
          const SizedBox(height: 15),
          Wrap(
            spacing: 8, runSpacing: 8,
            children: [
              _buildChallengeTag(Icons.star_rounded, ratingLabel),
              _buildChallengeTag(Icons.delivery_dining_rounded, 'توصيل مكتمل'),
              _buildChallengeTag(Icons.schedule_rounded, 'وصول سريع للمطعم'),
            ],
          ),
          if (hasPrize) ...[
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              decoration: BoxDecoration(color: const Color(0xFF112651).withOpacity(0.75),
                  borderRadius: BorderRadius.circular(13)),
              child: Row(children: [
                const Icon(Icons.redeem_rounded, color: Color(0xFFFFD369), size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text('جائزة المركز #$nextRank: $prizeText — بعد اعتماد الإدارة',
                    style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFFFFE5A2), fontSize: 12.5))),
              ]),
            ),
          ],
          const SizedBox(height: 14),
          const Text('تقدير من بيانات السيرفر الحالية، وليس وعداً بالتجاوز؛ يتغيّر مع طلبات وتقييمات المنافس.',
              textAlign: TextAlign.start,
              style: TextStyle(fontSize: 11.3, color: Color(0xFFC4D6F7), height: 1.5)),
        ],
      ),
    );
  }

  Widget _buildChallengeTag(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.11),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withOpacity(0.11)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 15, color: const Color(0xFFFFD369)),
        const SizedBox(width: 5),
        Flexible(child: Text(label,
            style: const TextStyle(fontSize: 11.3, color: Colors.white, fontWeight: FontWeight.w600))),
      ]),
    );
  }

  Widget _buildCompareItem(String name, dynamic score, bool isMe) {
    return Column(
      children: [
        Text(
          name,
          style: TextStyle(
            color: isMe ? Colors.amber : Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: 14,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '${(double.tryParse('$score') ?? 0).toStringAsFixed(1)} نقطة',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  // بطاقة بطل الأسبوع السابق
  // ═══════════════════════════════════════════════════════
  Widget _buildChampionCard() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: const Color(0xFFFFD700).withOpacity(0.3)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFFFD700), Color(0xFFFFA000)],
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.emoji_events,
                  color: Colors.white, size: 32),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'بطل الأسبوع السابق 👑',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _previousChampion!['driver_name'] ?? 'غير محدد',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    'الجائزة: ${_previousChampion!['prize'] ?? '-'}',
                    style: const TextStyle(
                      color: Color(0xFFFFD700),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.arrow_back_ios,
              color: Colors.white.withOpacity(0.3),
              size: 16,
            ),
          ],
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  // Tabs Header
  // ═══════════════════════════════════════════════════════
  Widget _buildTabsHeader() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(16),
        ),
        child: TabBar(
          controller: _tabController,
          indicator: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF3B82F6), Color(0xFF1E40AF)],
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          labelColor: Colors.white,
          unselectedLabelColor: Colors.grey,
          indicatorSize: TabBarIndicatorSize.tab,
          tabs: const [
            Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.leaderboard, size: 18),
                  SizedBox(width: 6),
                  Text('المتصدرون', style: TextStyle(fontSize: 13)),
                ],
              ),
            ),
            Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.card_giftcard, size: 18),
                  SizedBox(width: 6),
                  Text('الجوائز', style: TextStyle(fontSize: 13)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  // Tab 1: لوحة المتصدرين
  // ═══════════════════════════════════════════════════════
  // V13: The server provides only the top three drivers in this zone.
  // The client also filters zero scores and truncates to three as a safe
  // display fallback for older server versions.
  Widget _buildLeaderboardTab() {
    final raw = _leaderboard?['leaders'];
    final candidates = raw is List ? raw : const [];
    final leaders = candidates
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .where((entry) => (double.tryParse('${entry['score'] ?? 0}') ?? 0) > 0)
        .toList();

    leaders.sort((a, b) {
      final scoreA = double.tryParse('${a['score'] ?? 0}') ?? 0;
      final scoreB = double.tryParse('${b['score'] ?? 0}') ?? 0;
      final byScore = scoreB.compareTo(scoreA);
      if (byScore != 0) return byScore;
      final idA = int.tryParse('${a['driver_id'] ?? 0}') ?? 0;
      final idB = int.tryParse('${b['driver_id'] ?? 0}') ?? 0;
      return idA.compareTo(idB);
    });

    final topThree = leaders.take(3).toList();
    if (topThree.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(20),
          child: Text('لا يوجد متصدرون بنقاط موجبة حالياً',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70)),
        ),
      );
    }

    final myDriverId = _myStats?['driver_id']?.toString();
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      itemCount: topThree.length,
      itemBuilder: (context, index) {
        final leader = topThree[index];
        final isMe = myDriverId != null &&
            leader['driver_id']?.toString() == myDriverId;
        return _buildLeaderItem(leader, index + 1, isMe);
      },
    );
  }

  Widget _buildLeaderItem(Map<String, dynamic> leader, int rank, bool isMe) {
    final rankColor = rank == 1
        ? const Color(0xFFFFD700)
        : rank == 2
        ? const Color(0xFFC0C0C0)
        : const Color(0xFFCD7F32);
    final rankIcon = rank == 1
        ? Icons.looks_one
        : rank == 2
        ? Icons.looks_two
        : Icons.looks_3;
    final score = double.tryParse('${leader['score'] ?? 0}') ?? 0;
    final name = (leader['name'] ?? 'سائق').toString();

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isMe ? const Color(0xFF1E3A8A) : const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
            color: isMe ? const Color(0xFFFFD700) : Colors.white12,
            width: isMe ? 2 : 1),
      ),
      child: Row(
        children: [
          Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              color: rankColor.withOpacity(0.22),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(rankIcon, color: rankColor, size: 30),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(isMe ? '$name (أنت)' : name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white, fontSize: 15,
                        fontWeight: FontWeight.bold)),
                const SizedBox(height: 5),
                Text('المركز $rank',
                    style: const TextStyle(color: Colors.white70,
                        fontSize: 12)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(score.toStringAsFixed(2),
                style: TextStyle(color: rankColor,
                    fontSize: 19, fontWeight: FontWeight.w900)),
            const Text('نقطة',
                style: TextStyle(color: Colors.white70, fontSize: 11)),
          ]),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  // Tab 2: الجوائز المتاحة
  // ═══════════════════════════════════════════════════════
  Widget _buildRewardsTab() {
    if (_zoneIncentives == null) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.info_outline,
                size: 64, color: Colors.white.withOpacity(0.3)),
            const SizedBox(height: 16),
            const Text(
              'نظام الحوافز غير مفعل في منطقتك حالياً',
              style: TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ],
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      children: [
        _buildPrizeCard(
          title: 'المركز الأول 🥇',
          prize: _zoneIncentives!['prize_1st'] ?? '-',
          color1: const Color(0xFFFFD700),
          color2: const Color(0xFFFFA000),
          icon: Icons.emoji_events,
        ),
        const SizedBox(height: 12),
        _buildPrizeCard(
          title: 'المركز الثاني 🥈',
          prize: _zoneIncentives!['prize_2nd'] ?? '-',
          color1: const Color(0xFFC0C0C0),
          color2: const Color(0xFF9E9E9E),
          icon: Icons.workspace_premium,
        ),
        const SizedBox(height: 12),
        _buildPrizeCard(
          title: 'المركز الثالث 🥉',
          prize: _zoneIncentives!['prize_3rd'] ?? '-',
          color1: const Color(0xFFCD7F32),
          color2: const Color(0xFF8B4513),
          icon: Icons.military_tech,
        ),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.help_outline, color: Colors.amber, size: 20),
                  SizedBox(width: 8),
                  Text(
                    'كيف تفوز؟',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _buildRuleItem(
                  'تقييم 5 نجوم من الزبون', Icons.star, Colors.amber),
              _buildRuleItem(
                  'الوصول السريع للمطعم', Icons.speed, Colors.green),
              _buildRuleItem(
                  'قبول أكبر عدد من الطلبات', Icons.check_circle, Colors.blue),
              _buildRuleItem(
                  'الفائز يُحدد كل جمعة 11:59 مساءً', Icons.calendar_today,
                  Colors.purple),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPrizeCard({
    required String title,
    required String prize,
    required Color color1,
    required Color color2,
    required IconData icon,
  }) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [color1, color2],
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: color1.withOpacity(0.3),
            blurRadius: 15,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.2),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, color: Colors.white, size: 32),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  prize,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRuleItem(String text, IconData icon, Color color) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: color.withOpacity(0.2),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, color: color, size: 18),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }
}


class HistoryTabV3 extends StatelessWidget {
  final String token;
  // 🔥 دالة لفتح الطلب في الرئيسية
  final Function(Map<String, dynamic>) onOpenActive;

  const HistoryTabV3({
    super.key,
    required this.token,
    required this.onOpenActive
  });

  String _mask(String? p) => (p == null || p.length < 8) ? "****" : "${p.substring(0, 4)}****${p.substring(p.length - 3)}";

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Column(
        children: [
          const TabBar(
            labelColor: Colors.indigo,
            tabs: [
              Tab(text: "نشطة"),
              Tab(text: "أرشيف"),
            ],
          ),
          Expanded(
            child: FutureBuilder<List<dynamic>>(
              future: ApiService.getHistoryV3(token),
              builder: (c, s) {
                if (s.connectionState == ConnectionState.waiting)
                  return const Center(child: CircularProgressIndicator());

                final all = s.data ?? [];
                // الطلبات النشطة
                final active = all
                    .where((o) => ['accepted', 'at_store', 'picked_up'].contains(o['status']))
                    .toList();

                final archive = all
                    .where((o) => ['delivered', 'cancelled'].contains(o['status']))
                    .toList();

                return TabBarView(
                  children: [
                    _list(active, isArchive: false),
                    _list(archive, isArchive: true)
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _list(List<dynamic> list, {required bool isArchive}) {
    if (list.isEmpty) return const Center(child: Text("لا توجد بيانات"));

    return ListView.builder(
      itemCount: list.length,
      itemBuilder: (c, i) {
        final o = list[i];
        final status = o['status'];
        final isDone = status == 'delivered';

        return Card(
          margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: ListTile(
            // 🔥 عند الضغط على طلب نشط، نرسله للرئيسية
            onTap: isArchive
                ? null
                : () {
              // تحويل هيكل البيانات ليتناسب مع Active Order
              final activeMap = {
                'id': o['id'],

                // 🔥 التعديل هنا: تمرير رقم طلب المطعم لتعمل الدردشة والمكالمة برقم صحيح
                'source_order_id': o['source_order_id'] ?? o['id'],
                // 🔥 التعديل هنا: تمرير توكن الزبون لتعمل الإشعارات
                'end_customer_fcm': o['end_customer_fcm'] ?? o['customer_fcm_token'],

                'order_status': o['status'],
                'delivery_fee': o['delivery_fee'],
                'pickup_location_name': o['pickup_location'],
                'items_description': o['items_description'] ?? o['order_items'] ?? 'تفاصيل الطلب',
                'order_items': o['order_items'] ?? o['items_description'] ?? '',
                'line_items': o['line_items'] ?? o['items'] ?? [],
                'items': o['items'] ?? o['line_items'] ?? [],
                'notes': o['notes'] ?? '',
                'order_total': o['order_total'] ?? 0,
                'final_order_total': o['final_order_total'] ?? 0,
                'discount_amount': o['discount_amount'] ?? 0,
                // V48.1: تمرير قيم سيرفر السائقين مباشرة دون تغييرها.
                'v47_promotion_campaign_id': o['v47_promotion_campaign_id'],
                'v47_original_food_iqd': o['v47_original_food_iqd'],
                'v47_platform_food_discount_iqd': o['v47_platform_food_discount_iqd'],
                'v47_merchant_food_discount_iqd': o['v47_merchant_food_discount_iqd'],
                'v47_platform_delivery_subsidy_iqd': o['v47_platform_delivery_subsidy_iqd'],
                'v47_merchant_delivery_subsidy_iqd': o['v47_merchant_delivery_subsidy_iqd'],
                'v47_restaurant_payable_iqd': o['v47_restaurant_payable_iqd'],
                'v47_customer_total_iqd': o['v47_customer_total_iqd'],
                'platform_markup': o['platform_markup'] ?? 0,
                'total_to_collect': o['total_to_collect'] ?? 0,
                'source_type': o['source_type'] ?? 'restaurant',
                'destination_address': o['destination_address'] ?? 'العنوان',
                'destination_lat': o['destination_lat'],
                'destination_lng': o['destination_lng'],
                'pickup_lat': o['pickup_lat'],
                'pickup_lng': o['pickup_lng'],
                'customer_phone': o['customer_phone'],
                'end_customer_phone': o['end_customer_phone'],
                'customer_name': o['customer_name'] ?? 'زبون',
              };
              onOpenActive(activeMap);
            },
            leading: Icon(
              isArchive ? (isDone ? Icons.check_circle : Icons.cancel) : Icons.directions_bike,
              color: isDone ? Colors.green : (status == 'cancelled' ? Colors.red : Colors.blue),
            ),
            title: Text("طلب #${o['id']} - $status"),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text("تاريخ: ${o['date']}"),
                Text("المصدر: ${o['pickup_location']}"),
                if (isArchive) Text("هاتف: ${_mask(o['customer_phone'])}"),
                if (!isArchive) const Text("اضغط للفتح", style: TextStyle(color: Colors.green, fontWeight: FontWeight.bold)),
              ],
            ),
            trailing: Text(
              "${o['delivery_fee']} التوصيل ",
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        );
      },
    );
  }
}
class PointsTab extends StatefulWidget {
  final String token;
  final VoidCallback onLogout;
  const PointsTab({super.key, required this.token, required this.onLogout});

  @override
  State<PointsTab> createState() => _PointsTabState();
}

class _PointsTabState extends State<PointsTab> {
  bool _isGeneratingBarcode = false;
  bool _isLoadingFinances = true;

  // 🔥 المحافظ الأربع الجديدة
  double _liability = 0;           // 🔴 مطلوب للمنصة (ديون)
  double _pendingComp = 0;         // ⏳ تعويضات معلقة (بانتظار المراجعة)
  double _lockedComp = 0;          // 🔒 تعويضات مقفلة (قيد التدقيق)
  double _unlockedComp = 0;        // ✅ تعويضات مفتوحة (جاهزة)

  @override
  void initState() {
    super.initState();
    _fetchFinancialProfile();
  }

  Future<void> _fetchFinancialProfile() async {
    setState(() => _isLoadingFinances = true);
    final res = await ApiService.getFinancialProfile(widget.token);
    if (mounted) {
      setState(() {
        _isLoadingFinances = false;
        if (res['success'] == true) {
          _liability = (res['liability'] ?? 0).toDouble();
          _pendingComp = (res['pending_compensation'] ?? 0).toDouble();
          _lockedComp = (res['locked_compensation'] ?? 0).toDouble();
          _unlockedComp = (res['unlocked_compensation'] ?? 0).toDouble();
        }
      });
    }
  }

  Future<void> _generateSettlement() async {
    setState(() => _isGeneratingBarcode = true);
    try {
      final res = await ApiService.generateSettlementBarcode(widget.token);
      setState(() => _isGeneratingBarcode = false);

      if (res['success'] == true) {
        _showBarcodeDialog(res);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(res['message'] ?? 'لا توجد مبالغ لتصفيتها'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } catch (e) {
      setState(() => _isGeneratingBarcode = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('حدث خطأ في الاتصال بالسيرفر'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // 🔥 نافذة عرض الباركود الشاملة (باركود فقط بدون نص)
  void _showBarcodeDialog(Map<String, dynamic> res) {
    final String tokenStr = res['barcode_token'] ?? '';
    final double liability = (res['current_liability'] ?? 0).toDouble();
    final double pendingComp = (res['pending_compensation'] ?? 0).toDouble();
    final double lockedCashback = (res['current_locked_cashback'] ?? res['locked_cashback'] ?? 0).toDouble();
    final double unlockedCashback = (res['current_cashback'] ?? res['unlocked_cashback'] ?? 0).toDouble();
    final double totalApproved = lockedCashback + unlockedCashback;

    // حساب الصافي الحقيقي
    final double netAmount = totalApproved - liability;

    String netText = "";
    Color netColor = Colors.black;
    IconData netIcon = Icons.balance;

    if (netAmount > 0) {
      netText = "المنصة تدفع لك: ${NumberFormat('#,###').format(netAmount)} د.ع";
      netColor = Colors.green;
      netIcon = Icons.arrow_downward;
    } else if (netAmount < 0) {
      netText = "أنت تدفع للمنصة: ${NumberFormat('#,###').format(netAmount.abs())} د.ع";
      netColor = Colors.red;
      netIcon = Icons.arrow_upward;
    } else {
      netText = "الحساب متصافي (0 د.ع)";
      netColor = Colors.indigo;
      netIcon = Icons.check_circle;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          'تصفية الحساب الشاملة',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold, fontSize: 18),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 🔴 الديون للمنصة
              _buildFinancialRow(
                icon: Icons.arrow_downward,
                iconColor: Colors.red,
                label: 'مطلوب منك للمنصة (الذمة):',
                value: liability,
                valueColor: Colors.red,
              ),
              const SizedBox(height: 12),

              // ⏳ التعويضات المعلقة
              if (pendingComp > 0)
                Container(
                  padding: const EdgeInsets.all(10),
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade200),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.hourglass_empty, color: Colors.orange.shade700, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '⏳ لديك ${NumberFormat('#,###').format(pendingComp)} د.ع تعويضات معلقة بانتظار مراجعة التيم ليدر',
                          style: TextStyle(color: Colors.orange.shade900, fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                ),

              // 🔒 التعويضات المقفلة
              if (lockedCashback > 0)
                _buildFinancialRow(
                  icon: Icons.lock,
                  iconColor: Colors.orange,
                  label: 'تعويضات مقفلة (قيد التدقيق):',
                  value: lockedCashback,
                  valueColor: Colors.orange,
                ),

              if (lockedCashback > 0) const SizedBox(height: 8),

              // ✅ التعويضات المفتوحة
              if (unlockedCashback > 0)
                _buildFinancialRow(
                  icon: Icons.check_circle,
                  iconColor: Colors.green,
                  label: 'تعويضات جاهزة:',
                  value: unlockedCashback,
                  valueColor: Colors.green,
                ),

              const Padding(padding: EdgeInsets.symmetric(vertical: 15), child: Divider(thickness: 2)),

              // 🔥 الصافي النهائي
              Container(
                padding: const EdgeInsets.all(15),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [netColor.withOpacity(0.1), netColor.withOpacity(0.05)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(color: netColor.withOpacity(0.3), width: 2),
                ),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(netIcon, color: netColor, size: 24),
                        const SizedBox(width: 8),
                        const Text(
                          'الصافي النهائي:',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.black87),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      netText,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: netColor),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      '(التعويضات المعتمدة - الذمم)',
                      style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 20),

              // ⚠️ تحذير
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.amber.shade200),
                ),
                child: const Text(
                  '⚠️ عند مسح هذا الرمز، سيتم تصفير جميع التعويضات نهائياً وتسوية الحساب!',
                  style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.bold),
                  textAlign: TextAlign.center,
                ),
              ),

              const SizedBox(height: 20),

              // 🎯 QR Code الحقيقي فقط (بدون أي نص تحته)
              const Text(
                '📱 امسح هذا الرمز من تطبيق التيم ليدر:',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.black87),
              ),
              const SizedBox(height: 15),

              // ✅ الباركود الفعلي فقط (مُكبر لسهولة المسح وبدون أخطاء)
              Container(
                padding: const EdgeInsets.all(15),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(color: Colors.indigo, width: 3),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.indigo.withOpacity(0.2),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: QrImageView(
                  data: tokenStr,
                  version: QrVersions.auto,
                  size: 250, // حجم مثالي للمسح
                  backgroundColor: Colors.white,
                  // ✅ استخدام الأشكال المدعومة لتجنب أخطاء الكومبايلر
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Color(0xFF1E3C72),
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Color(0xFF2A5298),
                  ),
                ),
              ),

              const SizedBox(height: 15),

              const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.timer, size: 16, color: Colors.redAccent),
                  SizedBox(width: 5),
                  Text(
                    'الرمز صالح لمدة 10 دقائق فقط',
                    style: TextStyle(color: Colors.redAccent, fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: () {
                Navigator.pop(ctx);
                _fetchFinancialProfile();
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.grey.shade200,
                foregroundColor: Colors.black87,
                elevation: 0,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              child: const Text('إغلاق', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }

  // ✅ دالة مساعدة لبناء صف مالي (تعريف واحد فقط لتجنب أخطاء التكرار)
  Widget _buildFinancialRow({
    required IconData icon,
    required Color iconColor,
    required String label,
    required double value,
    required Color valueColor,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(
          children: [
            Icon(icon, color: iconColor, size: 18),
            const SizedBox(width: 8),
            Text(label, style: const TextStyle(color: Colors.grey, fontSize: 13)),
          ],
        ),
        Text(
          '${NumberFormat('#,###').format(value)} د.ع',
          style: TextStyle(fontWeight: FontWeight.bold, color: valueColor, fontSize: 14),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BalanceManager.balanceNotifier,
      builder: (context, balance, child) {
        return RefreshIndicator(
          onRefresh: () async {
            await BalanceManager.refresh();
            await _fetchFinancialProfile();
          },
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: Padding(
              padding: const EdgeInsets.all(20.0),
              child: Column(
                children: [
                  // 1️⃣ المحفظة التشغيلية (النقاط)
                  _buildPointsCard(balance),
                  const SizedBox(height: 25),

                  // 2️⃣ المحافظ المالية الأربع
                  if (_isLoadingFinances)
                    const Padding(padding: EdgeInsets.all(20.0), child: CircularProgressIndicator())
                  else
                    _buildFinancialCards(),

                  const SizedBox(height: 25),

                  // 3️⃣ زر عرض تعويضاتي
                  _buildMyCompensationsButton(),

                  const SizedBox(height: 20),

                  // 4️⃣ زر تصفية الذمة
                  _buildSettlementButton(),

                  const SizedBox(height: 30),

                  // 5️⃣ زر الخروج
                  _buildLogoutButton(),

                  const SizedBox(height: 20),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // 🔥 بطاقة النقاط
  Widget _buildPointsCard(int balance) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(25),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: balance <= 3
              ? [Colors.red.shade400, Colors.red.shade700]
              : [Colors.amber.shade400, Colors.orange.shade600],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.2), blurRadius: 10, offset: const Offset(0, 5))],
      ),
      child: Column(
        children: [
          const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.stars, color: Colors.white, size: 24),
              SizedBox(width: 8),
              Text("رصيد العمل (النقاط)", style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            "$balance",
            style: const TextStyle(fontSize: 45, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          const SizedBox(height: 15),
          ElevatedButton.icon(
            icon: const Icon(Icons.add_circle_outline, color: Colors.white, size: 20),
            label: const Text("شحن النقاط", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            onPressed: () => launchUrl(Uri.parse("https://wa.me/+9647854076931"), mode: LaunchMode.externalApplication),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.white.withOpacity(0.3),
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
          ),
        ],
      ),
    );
  }

  // 🔥 بطاقات المحافظ المالية الأربع
  Widget _buildFinancialCards() {
    return Column(
      children: [
        // الصف الأول: ديون المنصة + التعويضات المعلقة
        Row(
          children: [
            Expanded(
              child: _buildMiniCard(
                icon: Icons.arrow_downward,
                iconColor: Colors.red,
                bgColor: Colors.red.shade50,
                borderColor: Colors.red.shade200,
                title: "مطلوب منك للمنصة",
                value: _liability,
                valueColor: Colors.red,
                subtitle: "ديون (أرباح المنصة)",
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _buildMiniCard(
                icon: Icons.hourglass_empty,
                iconColor: Colors.orange,
                bgColor: Colors.orange.shade50,
                borderColor: Colors.orange.shade200,
                title: "تعويضات معلقة",
                value: _pendingComp,
                valueColor: Colors.orange,
                subtitle: "بانتظار المراجعة",
                showBadge: _pendingComp > 0,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // الصف الثاني: المقفلة + المفتوحة
        Row(
          children: [
            Expanded(
              child: _buildMiniCard(
                icon: Icons.lock,
                iconColor: Colors.amber.shade800,
                bgColor: Colors.amber.shade50,
                borderColor: Colors.amber.shade200,
                title: "تعويضات مقفلة",
                value: _lockedComp,
                valueColor: Colors.amber.shade800,
                subtitle: "قيد التدقيق",
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _buildMiniCard(
                icon: Icons.check_circle,
                iconColor: Colors.green,
                bgColor: Colors.green.shade50,
                borderColor: Colors.green.shade200,
                title: "تعويضات جاهزة",
                value: _unlockedComp,
                valueColor: Colors.green,
                subtitle: "معتمدة",
              ),
            ),
          ],
        ),

        // 🔥 الصافي الكلي
        const SizedBox(height: 15),
        _buildNetAmountCard(),
      ],
    );
  }

  // 🔥 بطاقة الصافي الكلي
  Widget _buildNetAmountCard() {
    final double totalApproved = _lockedComp + _unlockedComp;
    final double netAmount = totalApproved - _liability;

    Color cardColor;
    String title;
    IconData icon;

    if (netAmount > 0) {
      cardColor = Colors.green;
      title = "المنصة تدفع لك";
      icon = Icons.arrow_downward;
    } else if (netAmount < 0) {
      cardColor = Colors.red;
      title = "أنت تدفع للمنصة";
      icon = Icons.arrow_upward;
    } else {
      cardColor = Colors.indigo;
      title = "الحساب متصافي";
      icon = Icons.check_circle;
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [cardColor.withOpacity(0.1), cardColor.withOpacity(0.05)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: cardColor.withOpacity(0.3), width: 2),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: cardColor, size: 24),
              const SizedBox(width: 8),
              Text(
                title,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: cardColor),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            "${NumberFormat('#,###').format(netAmount.abs())} د.ع",
            style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: cardColor),
          ),
          const SizedBox(height: 5),
          Text(
            '(التعويضات المعتمدة - الذمم)',
            style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
          ),
        ],
      ),
    );
  }

  // 🔥 بطاقة صغيرة
  Widget _buildMiniCard({
    required IconData icon,
    required Color iconColor,
    required Color bgColor,
    required Color borderColor,
    required String title,
    required double value,
    required Color valueColor,
    required String subtitle,
    bool showBadge = false,
  }) {
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: borderColor),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 5)],
      ),
      child: Column(
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Icon(icon, color: iconColor, size: 28),
              if (showBadge)
                Positioned(
                  right: -8,
                  top: -8,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(
                      color: Colors.red,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.notifications_active, color: Colors.white, size: 10),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(title, style: const TextStyle(fontSize: 11, color: Colors.grey, fontWeight: FontWeight.bold)),
          const SizedBox(height: 5),
          Text(
            "${NumberFormat('#,###').format(value)}",
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: valueColor),
          ),
          Text(subtitle, style: TextStyle(fontSize: 9, color: valueColor.withOpacity(0.8))),
        ],
      ),
    );
  }

  // 🔥 زر عرض تعويضاتي
  Widget _buildMyCompensationsButton() {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.receipt_long, size: 22),
        label: const Text("عرض تعويضاتي وصور الفواتير", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
        onPressed: () {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => MyCompensationsScreen(token: widget.token),
            ),
          );
        },
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.indigo,
          side: const BorderSide(color: Colors.indigo, width: 2),
          padding: const EdgeInsets.symmetric(vertical: 15),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
    );
  }

  // 🔥 زر تصفية الذمة
  Widget _buildSettlementButton() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: Colors.indigo.shade100, width: 1),
      ),
      child: Column(
        children: [
          const Icon(Icons.handshake, size: 40, color: Colors.indigo),
          const SizedBox(height: 10),
          const Text("تصفية الذمة المالية", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.indigo)),
          const SizedBox(height: 5),
          const Text(
            "لتسديد ما عليك من ديون للمنصة (واستلام تعويضاتك)، قم بتوليد كود التصفية وأعطه للتيم ليدر.",
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 15),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              icon: _isGeneratingBarcode
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white))
                  : const Icon(Icons.qr_code_scanner, color: Colors.white),
              label: const Text("توليد كود التصفية", style: TextStyle(fontSize: 16, color: Colors.white)),
              onPressed: _isGeneratingBarcode ? null : _generateSettlement,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.indigo,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          )
        ],
      ),
    );
  }

  // 🔥 زر الخروج
  Widget _buildLogoutButton() {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.logout),
        label: const Text("تسجيل الخروج"),
        onPressed: widget.onLogout,
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.red,
          side: const BorderSide(color: Colors.red),
          padding: const EdgeInsets.symmetric(vertical: 15),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
    );
  }
}

// =============================================================================
// 🔥 ويدجت مفتاح الاتصال (Online/Offline Toggle)
// =============================================================================
class DriverOnlineToggle extends StatefulWidget {
  final String token;
  const DriverOnlineToggle({super.key, required this.token});

  @override
  State<DriverOnlineToggle> createState() => _DriverOnlineToggleState();
}

class _DriverOnlineToggleState extends State<DriverOnlineToggle> {
  bool _isOnline = true; // الافتراضي متصل
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _checkAndLoadStatus();
  }

  Future<void> _checkAndLoadStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final savedStatus = prefs.getBool('driver_is_online') ?? true;
    final lastToggleTime = prefs.getInt('last_toggle_time') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;

    // ⏱️ مدة 8 ساعات بالميلي ثانية (8 * 60 * 60 * 1000 = 28,800,000)
    const eightHoursInMillis = 28800000;

    // التحقق من مرور 8 ساعات
    if (savedStatus && (now - lastToggleTime > eightHoursInMillis)) {
      // إيقاف تلقائي بعد 8 ساعات
      await prefs.setBool('driver_is_online', false);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = false);

      // إشعار السيرفر بالحالة الجديدة
      await ApiService.toggleDriverOnline(widget.token, false);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('⏱️ تم إيقاف استقبال الطلبات تلقائياً بعد 8 ساعات من العمل'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } else {
      setState(() => _isOnline = savedStatus);
    }
  }

  Future<void> _handleToggle(bool value) async {
    setState(() => _isLoading = true);

    // 1. إرسال الطلب للسيرفر أولاً!
    final res = await ApiService.toggleDriverOnline(widget.token, value);

    setState(() => _isLoading = false);

    // 2. التحقق من السيرفر
    if (res['success'] == true) {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;

      // ✅ حفظ الحالة وتغيير الزر
      await prefs.setBool('driver_is_online', value);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = value);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(value ? '✅ أنت متاح الآن لاستقبال الطلبات' : '⏸️ تم إيقاف استقبال الطلبات مؤقتاً'),
            backgroundColor: value ? Colors.green : Colors.grey[700],
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else {
      // ❌ خطأ في السيرفر
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ فشل تغيير الحالة: ${res['message'] ?? 'تأكد من اتصالك بالإنترنت'}'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }
  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 10, offset: const Offset(0, 4)),
        ],
        border: Border.all(
          color: _isOnline ? Colors.green.shade200 : Colors.grey.shade300,
          width: 1.5,
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: _isOnline ? Colors.green.shade50 : Colors.grey.shade100,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  _isOnline ? Icons.wifi : Icons.wifi_off,
                  color: _isOnline ? Colors.green : Colors.grey,
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _isOnline ? 'أنت متصل الآن' : 'غير متاح',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                      color: _isOnline ? Colors.green.shade800 : Colors.grey.shade700,
                    ),
                  ),
                  Text(
                    _isOnline ? 'تستقبل إشعارات الطلبات الجديدة' : 'لن تصلك طلبات حتى تعيد التشغيل',
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                  ),
                ],
              ),
            ],
          ),
          _isLoading
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
              : Switch(
            value: _isOnline,
            onChanged: _handleToggle,
            activeColor: Colors.green,
            activeTrackColor: Colors.green.shade200,
          ),
        ],
      ),
    );
  }
}





// =============================================================================
// 🆕 شاشة تعويضاتي - عرض صور الفواتير وحالة كل تعويض
// =============================================================================
class MyCompensationsScreen extends StatefulWidget {
  final String token;
  const MyCompensationsScreen({super.key, required this.token});
  @override
  State<MyCompensationsScreen> createState() => _MyCompensationsScreenState();
}

class _MyCompensationsScreenState extends State<MyCompensationsScreen> with SingleTickerProviderStateMixin {
  late TabController _tabController;
  bool _isLoadingPending = true;
  bool _isLoadingHistory = true;
  List<dynamic> _pendingOrders = [];
  List<dynamic> _historyOrders = [];
  double _totalPending = 0;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _loadData();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  Future<void> _loadData() async {
    await Future.wait([
      _loadPending(),
      _loadHistory(),
    ]);
  }

  Future<void> _loadPending() async {
    setState(() => _isLoadingPending = true);
    final res = await ApiService.getMyPendingCompensations(widget.token);
    if (mounted) {
      setState(() {
        _isLoadingPending = false;
        if (res['success'] == true) {
          _pendingOrders = res['orders'] ?? [];
          _totalPending = (res['total_pending'] ?? 0).toDouble();
        }
      });
    }
  }

  Future<void> _loadHistory() async {
    setState(() => _isLoadingHistory = true);
    final res = await ApiService.getCompensationHistory(widget.token);
    if (mounted) {
      setState(() {
        _isLoadingHistory = false;
        if (res['success'] == true) {
          _historyOrders = res['history'] ?? [];
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('تعويضاتي', style: TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
        backgroundColor: Colors.indigo,
        foregroundColor: Colors.white,
        bottom: TabBar(
          controller: _tabController,
          labelColor: Colors.white,
          unselectedLabelColor: Colors.white70,
          indicatorColor: Colors.white,
          tabs: [
            Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.hourglass_empty, size: 18),
                  const SizedBox(width: 5),
                  const Text('معلقة'),
                  if (_pendingOrders.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(left: 5),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.red,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${_pendingOrders.length}',
                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                      ),
                    ),
                ],
              ),
            ),
            const Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.history, size: 18),
                  SizedBox(width: 5),
                  Text('السجل'),
                ],
              ),
            ),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildPendingTab(),
          _buildHistoryTab(),
        ],
      ),
    );
  }

  Widget _buildPendingTab() {
    if (_isLoadingPending) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_pendingOrders.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.check_circle_outline, size: 80, color: Colors.green.shade300),
            const SizedBox(height: 20),
            const Text(
              'لا توجد تعويضات معلقة',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.green),
            ),
            const SizedBox(height: 10),
            const Text(
              'جميع تعويضاتك تمت مراجعتها',
              style: TextStyle(color: Colors.grey),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _loadPending,
      child: Column(
        children: [
          // بطاقة الإجمالي
          Container(
            width: double.infinity,
            margin: const EdgeInsets.all(15),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [Colors.orange.shade400, Colors.deepOrange.shade600],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(15),
              boxShadow: [
                BoxShadow(color: Colors.orange.withOpacity(0.3), blurRadius: 10, offset: const Offset(0, 5))
              ],
            ),
            child: Column(
              children: [
                const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.hourglass_empty, color: Colors.white, size: 24),
                    SizedBox(width: 8),
                    Text('إجمالي التعويضات المعلقة', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '${NumberFormat('#,###').format(_totalPending)} د.ع',
                  style: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold, color: Colors.white),
                ),
                const SizedBox(height: 5),
                Text(
                  '${_pendingOrders.length} طلب بانتظار مراجعة التيم ليدر',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),
          ),

          // القائمة
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 15),
              itemCount: _pendingOrders.length,
              itemBuilder: (context, index) {
                return _buildPendingOrderCard(_pendingOrders[index]);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPendingOrderCard(Map<String, dynamic> order) {
    final String orderId = order['order_id']?.toString() ?? '';
    final String sourceOrderId = order['source_order_id']?.toString() ?? '';
    final double discount = (order['discount_amount'] ?? 0).toDouble();
    final String receiptUrl = order['receipt_url']?.toString() ?? '';
    final String orderDate = order['order_date']?.toString() ?? '';
    final String pendingSince = order['pending_since']?.toString() ?? '';
    final String pickup = order['pickup_location']?.toString() ?? '';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 3,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // الرأس
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.orange.shade200),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.hourglass_empty, color: Colors.orange.shade700, size: 16),
                      const SizedBox(width: 5),
                      Text(
                        'معلق',
                        style: TextStyle(color: Colors.orange.shade900, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Text(
                  '#$sourceOrderId',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // المبلغ
            Row(
              children: [
                Icon(Icons.account_balance_wallet, color: Colors.green, size: 20),
                const SizedBox(width: 8),
                Text(
                  'قيمة الخصم:',
                  style: TextStyle(color: Colors.grey.shade700, fontSize: 13),
                ),
                const Spacer(),
                Text(
                  '${NumberFormat('#,###').format(discount)} د.ع',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.green),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // المطعم
            if (pickup.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.store, color: Colors.indigo, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pickup,
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),

            const SizedBox(height: 8),

            // التاريخ
            if (pendingSince.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.access_time, color: Colors.grey, size: 16),
                  const SizedBox(width: 8),
                  Text(
                    'معلق منذ: $pendingSince',
                    style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                  ),
                ],
              ),

            const Divider(height: 20),

            // صورة الفاتورة
            if (receiptUrl.isNotEmpty)
              InkWell(
                onTap: () => _showFullImage(receiptUrl),
                child: Container(
                  width: double.infinity,
                  height: 150,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.network(
                      receiptUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stackTrace) {
                        return Container(
                          color: Colors.grey.shade200,
                          child: const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.broken_image, size: 40, color: Colors.grey),
                                SizedBox(height: 8),
                                Text('فشل تحميل الصورة', style: TextStyle(color: Colors.grey)),
                              ],
                            ),
                          ),
                        );
                      },
                      loadingBuilder: (context, child, loadingProgress) {
                        if (loadingProgress == null) return child;
                        return const Center(child: CircularProgressIndicator());
                      },
                    ),
                  ),
                ),
              )
            else
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(15),
                decoration: BoxDecoration(
                  color: Colors.grey.shade100,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.image_not_supported, color: Colors.grey),
                    SizedBox(width: 8),
                    Text('لا توجد صورة للفاتورة', style: TextStyle(color: Colors.grey)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryTab() {
    if (_isLoadingHistory) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_historyOrders.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.history, size: 80, color: Colors.grey.shade300),
            const SizedBox(height: 20),
            const Text(
              'لا يوجد سجل تعويضات',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.grey),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _loadHistory,
      child: ListView.builder(
        padding: const EdgeInsets.all(15),
        itemCount: _historyOrders.length,
        itemBuilder: (context, index) {
          return _buildHistoryOrderCard(_historyOrders[index]);
        },
      ),
    );
  }

  Widget _buildHistoryOrderCard(Map<String, dynamic> order) {
    final String orderId = order['order_id']?.toString() ?? '';
    final String sourceOrderId = order['source_order_id']?.toString() ?? '';
    final double discount = (order['discount_amount'] ?? 0).toDouble();
    final String receiptUrl = order['receipt_url']?.toString() ?? '';
    final String status = order['status']?.toString() ?? '';
    final String processedAt = order['processed_at']?.toString() ?? '';
    final String? reason = order['reason']?.toString();

    // 🔥🔥🔥 التعديل الجذري: دعم الحالات الثلاث (معتمد، مرفوض، مُصفّى) 🔥🔥🔥
    final bool isApproved = status == 'approved';
    final bool isSettled = status == 'settled';
    final bool isRejected = status == 'rejected';

    Color statusColor;
    IconData statusIcon;
    String statusText;

    if (isApproved) {
      statusColor = Colors.green;
      statusIcon = Icons.check_circle;
      statusText = 'معتمد ✅';
    } else if (isSettled) {
      statusColor = Colors.blue.shade700;
      statusIcon = Icons.handshake;
      statusText = 'مُصفّى (تسوية شاملة) 🤝';
    } else {
      statusColor = Colors.red;
      statusIcon = Icons.cancel;
      statusText = 'مرفوض ❌';
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(15),
        side: BorderSide(color: statusColor.withOpacity(0.3), width: 1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // الرأس (حالة الطلب)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: statusColor.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: statusColor.withOpacity(0.3)),
                  ),
                  child: Row(
                    children: [
                      Icon(statusIcon, color: statusColor, size: 16),
                      const SizedBox(width: 5),
                      Text(
                        statusText,
                        style: TextStyle(color: statusColor, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Text(
                  '#$sourceOrderId',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // المبلغ
            Row(
              children: [
                Icon(Icons.account_balance_wallet, color: statusColor, size: 20),
                const SizedBox(width: 8),
                Text(
                  'قيمة الخصم:',
                  style: TextStyle(color: Colors.grey.shade700, fontSize: 13),
                ),
                const Spacer(),
                Text(
                  '${NumberFormat('#,###').format(discount)} د.ع',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: statusColor),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // تاريخ المعالجة
            if (processedAt.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.event, color: Colors.grey, size: 16),
                  const SizedBox(width: 8),
                  Text(
                    'تمت المعالجة: $processedAt',
                    style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                  ),
                ],
              ),

            // 🔥 سبب الرفض (يظهر فقط إذا كان مرفوضاً)
            if (isRejected && reason != null && reason.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.red.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.info_outline, color: Colors.red.shade700, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'سبب الرفض:',
                            style: TextStyle(color: Colors.red.shade900, fontWeight: FontWeight.bold, fontSize: 12),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            reason,
                            style: TextStyle(color: Colors.red.shade800, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // 🔥 رسالة التصفية (تظهر فقط إذا كان مُصفّى بالتسوية)
            if (isSettled) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.blue.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.handshake, color: Colors.blue.shade700, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'تمت التصفية الشاملة للحساب بواسطة التيم ليدر.',
                        style: TextStyle(color: Colors.blue.shade900, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // صورة الفاتورة (صغيرة)
            if (receiptUrl.isNotEmpty) ...[
              const SizedBox(height: 10),
              InkWell(
                onTap: () => _showFullImage(receiptUrl),
                child: Container(
                  width: double.infinity,
                  height: 100,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.network(
                      receiptUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stackTrace) {
                        return Container(
                          color: Colors.grey.shade200,
                          child: const Icon(Icons.broken_image, color: Colors.grey),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
  void _showFullImage(String url) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        child: Stack(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(15),
              child: InteractiveViewer(
                child: Image.network(
                  url,
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stackTrace) {
                    return Container(
                      color: Colors.grey.shade200,
                      child: const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.broken_image, size: 60, color: Colors.grey),
                            SizedBox(height: 10),
                            Text('فشل تحميل الصورة', style: TextStyle(color: Colors.grey)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            Positioned(
              top: 10,
              right: 10,
              child: CircleAvatar(
                backgroundColor: Colors.black54,
                child: IconButton(
                  icon: const Icon(Icons.close, color: Colors.white),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// =============================================================================
// 💰 EARNINGS TAB (شاشة أرباحي العصرية)
// =============================================================================
class EarningsTab extends StatefulWidget {
  final String token;
  const EarningsTab({super.key, required this.token});

  @override
  State<EarningsTab> createState() => _EarningsTabState();
}

class _EarningsTabState extends State<EarningsTab> {
  bool _isLoading = true;
  double _todayEarnings = 0;
  int _todayTrips = 0;
  double _totalEarnings = 0;
  int _totalTrips = 0;

  @override
  void initState() {
    super.initState();
    _fetchEarnings();
  }

  Future<void> _fetchEarnings() async {
    setState(() => _isLoading = true);
    final res = await ApiService.getDriverEarnings(widget.token);
    if (mounted) {
      setState(() {
        _isLoading = false;
        if (res['success'] == true) {
          _todayEarnings = (res['today_earnings'] ?? 0).toDouble();
          _todayTrips = res['today_trips'] ?? 0;
          _totalEarnings = (res['total_earnings'] ?? 0).toDouble();
          _totalTrips = res['total_trips'] ?? 0;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _fetchEarnings,
      child: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 🔥🔥🔥 البطاقة الجديدة: أدائي ومنافساتي 🎯
            _buildPerformanceEntryCard(context),
            const SizedBox(height: 20),

            // 📅 بطاقة أرباح اليوم (مميزة)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(25),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF00c6ff), Color(0xFF0072ff)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(25),
                boxShadow: [
                  BoxShadow(
                      color: Colors.blue.withOpacity(0.3),
                      blurRadius: 15,
                      offset: const Offset(0, 8))
                ],
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: const [
                      Icon(Icons.today, color: Colors.white, size: 24),
                      SizedBox(width: 8),
                      Text("أرباح اليوم (الصافية)",
                          style: TextStyle(
                              color: Colors.white,
                              fontSize: 18,
                              fontWeight: FontWeight.bold)),
                    ],
                  ),
                  const SizedBox(height: 15),
                  Text(
                    "${NumberFormat('#,###').format(_todayEarnings)}",
                    style: const TextStyle(
                        fontSize: 48,
                        fontWeight: FontWeight.bold,
                        color: Colors.white),
                  ),
                  const Text("دينار عراقي",
                      style: TextStyle(
                          color: Colors.white70, fontSize: 16)),
                  const Padding(
                      padding: EdgeInsets.symmetric(vertical: 15),
                      child:
                      Divider(color: Colors.white30, thickness: 1)),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text("الرحلات المكتملة اليوم:",
                          style: TextStyle(
                              color: Colors.white, fontSize: 16)),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 15, vertical: 5),
                        decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(20)),
                        child: Text("$_todayTrips رحلة",
                            style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 16)),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 30),
            const Text("📊 الإحصائيات الشاملة",
                style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: Colors.indigo)),
            const SizedBox(height: 15),

            // 💰 بطاقة الأرباح الكلية
            Row(
              children: [
                Expanded(
                  child: _buildStatCard(
                    title: "إجمالي الأرباح",
                    value:
                    "${NumberFormat('#,###').format(_totalEarnings)}",
                    unit: "د.ع",
                    icon: Icons.account_balance_wallet,
                    color: Colors.green,
                  ),
                ),
                const SizedBox(width: 15),
                // 🚗 بطاقة الرحلات الكلية
                Expanded(
                  child: _buildStatCard(
                    title: "إجمالي الرحلات",
                    value: "$_totalTrips",
                    unit: "رحلة مكتملة",
                    icon: Icons.local_shipping,
                    color: Colors.orange,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 30),

            // ملاحظة للتوضيح
            Container(
              padding: const EdgeInsets.all(15),
              decoration: BoxDecoration(
                  color: Colors.indigo.shade50,
                  borderRadius: BorderRadius.circular(15),
                  border:
                  Border.all(color: Colors.indigo.shade100)),
              child: Row(
                children: [
                  Icon(Icons.info_outline,
                      color: Colors.indigo.shade400),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      "هذه الأرباح تمثل (أجور التوصيل) الصافية الخاصة بك للطلبات المكتملة فقط.",
                      style: TextStyle(
                          color: Colors.indigo.shade800, fontSize: 13),
                    ),
                  ),
                ],
              ),
            )
          ],
        ),
      ),
    );
  }

  // 🔥🔥🔥 بطاقة الدخول لشاشة الأداء والمنافسات
  Widget _buildPerformanceEntryCard(BuildContext context) {
    return GestureDetector(
      onTap: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => const DriverPerformanceScreen(),
          ),
        );
      },
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            colors: [Color(0xFFFFD700), Color(0xFFFF6F00)],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFFFD700).withOpacity(0.4),
              blurRadius: 15,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.25),
                borderRadius: BorderRadius.circular(15),
              ),
              child: const Icon(Icons.emoji_events,
                  color: Colors.white, size: 32),
            ),
            const SizedBox(width: 15),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const [
                  Text(
                    'أدائي ومنافساتي',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'شاهد ترتيبك، تحدى المنافسين، واربح الجوائز 🏆',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.arrow_back_ios,
                color: Colors.white, size: 20),
          ],
        ),
      ),
    );
  }

  // تصميم البطاقات الصغيرة
  Widget _buildStatCard(
      {required String title,
        required String value,
        required String unit,
        required IconData icon,
        required MaterialColor color}) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withOpacity(0.05),
              blurRadius: 10,
              offset: const Offset(0, 4))
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration:
            BoxDecoration(color: color.shade50, shape: BoxShape.circle),
            child: Icon(icon, color: color.shade600, size: 28),
          ),
          const SizedBox(height: 15),
          Text(title,
              style: TextStyle(
                  color: Colors.grey.shade600,
                  fontSize: 14,
                  fontWeight: FontWeight.bold)),
          const SizedBox(height: 5),
          Text(value,
              style: TextStyle(
                  color: color.shade800,
                  fontSize: 24,
                  fontWeight: FontWeight.bold)),
          Text(unit,
              style: TextStyle(color: Colors.grey.shade500, fontSize: 12)),
        ],
      ),
    );
  }
}
class DriverCallPage extends StatefulWidget {
  final String roomName;
  final String livekitUrl;
  final String token;
  final String customerName;
  final String customerPhone;
  final String orderId;
  final String sourceType;
  final String callUuid; // UUID received from the same /start response as the Apple push

  const DriverCallPage({
    super.key,
    required this.roomName,
    required this.livekitUrl,
    required this.token,
    required this.customerName,
    required this.customerPhone,
    required this.orderId,
    required this.sourceType,
    this.callUuid = '',
  });

  @override
  State<DriverCallPage> createState() => _DriverCallPageState();
}

class _DriverCallPageState extends State<DriverCallPage> {
  Room? _room;
  EventsListener<RoomEvent>? _listener;

  bool _isConnected = false;
  bool _isCustomerConnected = false;
  bool _muted = false;
  bool _speaker = true;
  bool _isEnding = false;
  bool _hasError = false;
  String _errorMessage = '';

  int _callDuration = 0;
  Timer? _durationTimer;
  Timer? _timeoutTimer;

  @override
  void initState() {
    super.initState();
    _initLiveKit();

    // IMPORTANT: 45 seconds is a warning, NOT an automatic hang-up.
    // The previous automatic hang-up could disconnect the driver while
    // CallKit was still ringing or the iPhone was opening its LiveKit room.
    // A real no-answer timeout must be coordinated with iOS CallKit/server.
    _timeoutTimer = Timer(const Duration(seconds: 45), () {
      if (!mounted || _isEnding || _isCustomerConnected) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('الزبون لم يدخل المكالمة بعد؛ يمكنك الانتظار أو إنهاء الاتصال'),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 5),
        ),
      );
      print('⏳ لم يدخل الزبون الغرفة بعد 45 ثانية؛ لم يتم قطع المكالمة');
    });
  }

  void _markCustomerConnected() {
    if (_isEnding || !mounted || _isCustomerConnected) return;
    _timeoutTimer?.cancel();
    setState(() => _isCustomerConnected = true);
    _startDurationTimer();
    print('✅ الزبون دخل غرفة LiveKit - ألغيت مهلة انتظار الرد');
  }

  Future<void> _initLiveKit() async {
    print('📞 بدء اتصال السائق بالغرفة: ${widget.roomName}');
    // Never log a LiveKit JWT: it grants room access.

    final status = await Permission.microphone.request();
    if (_isEnding || !mounted) return;

    if (!status.isGranted) {
      setState(() {
        _hasError = true;
        _errorMessage = 'يرجى منح صلاحية المايكروفون';
      });
      _timeoutTimer?.cancel();
      return;
    }

    try {
      final room = Room();
      _room = room;
      final listener = room.createListener();
      _listener = listener;

      listener.on<ParticipantConnectedEvent>((event) {
        _markCustomerConnected();
      });

      listener.on<TrackSubscribedEvent>((event) {
        if (event.track is AudioTrack) {
          _markCustomerConnected();
        }
      });

      // Matches the customer's Flutter `beytei_call` data message.
      listener.on<DataReceivedEvent>((event) {
        if (_isEnding || event.topic != 'beytei_call') return;
        try {
          final decoded = jsonDecode(utf8.decode(event.data));
          if (decoded is! Map) return;
          if (decoded['action'] != 'call_ended') return;
          if (decoded['room_name']?.toString() != widget.roomName) return;
          print('📴 وصل إشعار إنهاء المكالمة من الزبون');
          unawaited(_finishCall(remoteEnded: true, reason: 'الزبون أنهى المكالمة'));
        } catch (e) {
          print('⚠️ خطأ في قراءة رسالة انتهاء المكالمة: $e');
        }
      });

      listener.on<ParticipantDisconnectedEvent>((event) {
        if (_isEnding) return;
        print('📴 خرج الزبون من غرفة LiveKit');
        unawaited(_finishCall(remoteEnded: true, reason: 'الزبون أنهى المكالمة'));
      });

      listener.on<RoomDisconnectedEvent>((event) {
        if (_isEnding) return;
        print('📴 انقطع الاتصال بغرفة LiveKit: ${event.reason}');
        unawaited(_finishCall(remoteEnded: true, reason: 'انقطع الاتصال'));
      });

      await room.connect(
        widget.livekitUrl,
        widget.token,
        roomOptions: const RoomOptions(
          adaptiveStream: true,
          dynacast: true,
        ),
      );

      if (_isEnding || !mounted) {
        // The screen may have closed while connect() was in flight.
        try { await room.disconnect(); } catch (_) {}
        return;
      }

      setState(() => _isConnected = true);
      if (room.remoteParticipants.isNotEmpty) {
        _markCustomerConnected();
      }

      await room.localParticipant?.setMicrophoneEnabled(true);
      if (_isEnding) {
        try { await room.localParticipant?.setMicrophoneEnabled(false); } catch (_) {}
      }
      print('✅ السائق اتصل بـ LiveKit وفعّل الميكروفون');
    } catch (e) {
      print('❌ فشل اتصال LiveKit للسائق: $e');
      if (mounted && !_isEnding) {
        _timeoutTimer?.cancel();
        setState(() {
          _hasError = true;
          _errorMessage = 'فشل الاتصال: $e';
        });
      }
    }
  }

  void _startDurationTimer() {
    if (_durationTimer?.isActive == true || _isEnding) return;
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && !_isEnding && _isCustomerConnected) {
        setState(() => _callDuration++);
      }
    });
  }

  String _formatDuration(int seconds) {
    final minutes = seconds ~/ 60;
    final secs = seconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  Future<void> _toggleMute() async {
    if (_isEnding) return;
    setState(() => _muted = !_muted);
    try {
      await _room?.localParticipant?.setMicrophoneEnabled(!_muted);
    } catch (e) {
      print('⚠️ فشل تغيير الميكروفون: $e');
    }
  }

  Future<void> _toggleSpeaker() async {
    if (_isEnding) return;
    setState(() => _speaker = !_speaker);
    try {
      await Hardware.instance.setSpeakerphoneOn(_speaker);
    } catch (e) {
      print('⚠️ فشل تغيير السماعة: $e');
    }
  }

  // Existing backend routes: /cancel before answer, /end after connection.
  // A separate native iOS cancellation mechanism is still needed to stop
  // a *ringing, unanswered* CallKit screen reliably on the customer phone.
  Future<void> _sendCallStateToServer({required bool wasConnected}) async {
    try {
      final route = wasConnected ? 'end' : 'cancel';
      final response = await http.post(
        Uri.parse('https://re.beytei.com/wp-json/beytei-calls/v1/$route'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'secret_key': 'BEYTEI_SECURE_2025',
          'order_id': widget.orderId,
          'uuid': widget.callUuid,
          'channel_name': widget.roomName,
          'duration': _callDuration,
        }),
      ).timeout(const Duration(seconds: 5));
      print('📡 Call $route: HTTP ${response.statusCode} | ${response.body}');
      if (response.statusCode != 200) {
        print('⚠️ السيرفر رفض إنهاء/إلغاء المكالمة؛ تحقق من UUID والحالة');
      }
    } catch (e) {
      print('⚠️ تعذر تسجيل انتهاء المكالمة في السيرفر: $e');
    }
  }

  Future<void> _releaseCallResources(
      Room? room,
      EventsListener<RoomEvent>? listener,
      ) async {
    try { await room?.localParticipant?.setMicrophoneEnabled(false); }
    catch (e) { print('⚠️ تعذر إيقاف الميكروفون: $e'); }

    try { await listener?.dispose(); }
    catch (e) { print('⚠️ خطأ في تحرير مستمع LiveKit: $e'); }

    try { await room?.disconnect(); }
    catch (e) { print('⚠️ خطأ في مغادرة LiveKit: $e'); }

    try { await room?.dispose(); }
    catch (e) { print('⚠️ خطأ تحرير غرفة LiveKit: $e'); }
  }

  Future<void> _finishCall({
    required bool remoteEnded,
    String reason = '',
  }) async {
    if (_isEnding) return;
    _isEnding = true;

    final bool wasConnected = _isCustomerConnected;
    _timeoutTimer?.cancel();
    _durationTimer?.cancel();
    _timeoutTimer = null;
    _durationTimer = null;

    final room = _room;
    final listener = _listener;
    _room = null;
    _listener = null;

    print('📴 إغلاق مكالمة السائق: $reason (remoteEnded=$remoteEnded)');

    // Notify customer before disconnecting; reliable data only works once
    // both peers have joined LiveKit.  Keep it short for responsive UI.
    if (!remoteEnded && wasConnected && room?.localParticipant != null) {
      try {
        await room!.localParticipant!.publishData(
          utf8.encode(jsonEncode({
            'action': 'call_ended',
            'room_name': widget.roomName,
            'order_id': widget.orderId,
          })),
          reliable: true,
          topic: 'beytei_call',
        ).timeout(const Duration(milliseconds: 1500));
        print('✅ أرسلت إشارة نهاية المكالمة إلى الزبون');
      } catch (e) {
        print('⚠️ تعذر إرسال إشارة إنهاء المكالمة عبر LiveKit: $e');
      }
    }

    // Always disconnect the microphone and dispose room resources.
    // Do not wait for this to finish before removing the visible screen.
    unawaited(_releaseCallResources(room, listener));

    // Server records call end; for unanswered calls it requests ring cancel.
    // Customer-triggered ending is also recorded, without sending cancel.
    if (!remoteEnded || wasConnected) {
      unawaited(_sendCallStateToServer(wasConnected: wasConnected));
    }

    if (mounted) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      if (remoteEnded && messenger != null) {
        messenger.showSnackBar(SnackBar(
          content: Text(reason.isEmpty ? 'انتهت المكالمة' : reason),
          duration: const Duration(seconds: 3),
        ));
      }
    }
  }

  Future<void> _endCall() => _finishCall(remoteEnded: false, reason: 'إنهاء من السائق');

  @override
  void dispose() {
    _timeoutTimer?.cancel();
    _durationTimer?.cancel();

    // dispose() must NEVER call Navigator.pop() or _endCall().
    if (!_isEnding) {
      _isEnding = true;
      final room = _room;
      final listener = _listener;
      _room = null;
      _listener = null;
      unawaited(_releaseCallResources(room, listener));
    }
    super.dispose();
  }

  String getCallStatusText() {
    if (_isEnding) return 'جاري إنهاء المكالمة...';
    if (_hasError) return _errorMessage;
    if (_isCustomerConnected) return 'متصل الآن 🟢';
    if (_isConnected) return 'يرن عند الزبون... 🔵';
    return 'جاري الاتصال بالسيرفر... ⏳';
  }

  @override
  Widget build(BuildContext context) {
    return WillPopScope(
      onWillPop: () async {
        _endCall();
        return false;
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF0F2027),
        body: SafeArea(
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(icon: const Icon(Icons.arrow_back, color: Colors.white), onPressed: _endCall),
                    Text(_formatDuration(_callDuration), style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
                    IconButton(
                      icon: Icon(_speaker ? Icons.volume_up : Icons.volume_off, color: _speaker ? Colors.green : Colors.white70, size: 28),
                      onPressed: _toggleSpeaker,
                    ),
                  ],
                ),
              ),
              const Spacer(flex: 2),
              Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.2),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white.withOpacity(0.5), width: 2),
                    ),
                    child: CircleAvatar(
                      radius: 70,
                      backgroundColor: Colors.grey.shade800,
                      child: const Icon(Icons.person, size: 70, color: Colors.white70),
                    ),
                  ),
                  const SizedBox(height: 25),
                  Text(widget.customerName, style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: Colors.white)),
                  const SizedBox(height: 8),
                  Text(widget.customerPhone, style: const TextStyle(fontSize: 18, color: Colors.white70)),
                  const SizedBox(height: 20),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
                    decoration: BoxDecoration(
                      color: _hasError ? Colors.red.withOpacity(0.2) : (_isCustomerConnected ? Colors.green.withOpacity(0.2) : Colors.blue.withOpacity(0.2)),
                      borderRadius: BorderRadius.circular(25),
                      border: Border.all(
                        color: _hasError ? Colors.red : (_isCustomerConnected ? Colors.green : Colors.blue),
                        width: 1.5,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _hasError ? Icons.error : (_isCustomerConnected ? Icons.check_circle : Icons.access_time),
                          color: _hasError ? Colors.red : (_isCustomerConnected ? Colors.green : Colors.blue),
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        // ✅ الإصلاح الثاني: استخدام Flexible لمنع كسر الشاشة عند ظهور خطأ طويل
                        Flexible(
                          child: Text(
                            getCallStatusText(),
                            style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w500),
                            maxLines: 2,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const Spacer(flex: 3),
              Container(
                padding: const EdgeInsets.only(bottom: 40, top: 25),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.35),
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(35)),
                  boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.3), blurRadius: 15, spreadRadius: 5)],
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          onTap: _toggleMute,
                          child: Container(
                            padding: const EdgeInsets.all(22),
                            decoration: BoxDecoration(
                              color: _muted ? Colors.red.withOpacity(0.2) : Colors.white10,
                              shape: BoxShape.circle,
                              border: Border.all(color: _muted ? Colors.red : Colors.white70, width: 1.5),
                            ),
                            child: Icon(_muted ? Icons.mic_off : Icons.mic, color: _muted ? Colors.red : Colors.white, size: 30),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(_muted ? "إلغاء الكتم" : "كتم", style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w500)),
                      ],
                    ),
                    GestureDetector(
                      onTap: _endCall,
                      child: Container(
                        padding: const EdgeInsets.all(28),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.shade400,
                          shape: BoxShape.circle,
                          boxShadow: [BoxShadow(color: Colors.red.withOpacity(0.4), blurRadius: 20, spreadRadius: 5)],
                        ),
                        child: const Icon(Icons.call_end, color: Colors.white, size: 38),
                      ),
                    ),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          onTap: _toggleSpeaker,
                          child: Container(
                            padding: const EdgeInsets.all(22),
                            decoration: BoxDecoration(
                              color: _speaker ? Colors.green.withOpacity(0.2) : Colors.white10,
                              shape: BoxShape.circle,
                              border: Border.all(color: _speaker ? Colors.green : Colors.white70, width: 1.5),
                            ),
                            child: Icon(_speaker ? Icons.volume_up : Icons.volume_down, color: _speaker ? Colors.green : Colors.white, size: 30),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(_speaker ? "إيقاف السماعة" : "تفعيل السماعة", style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w500)),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
).hasMatch(host) || key.isEmpty ||
          !_channel.startsWith('private-beytei.driver.') ||
          port < 1 || port > 65535) {
        throw const FormatException('Invalid WSS endpoint');
      }
      final uri = Uri(
        scheme: 'wss', host: host, port: port, path: '/app/' + key,
        queryParameters: const {
          'protocol': '7', 'client': 'flutter',
          'version': '1.0', 'flash': 'false',
        },
      );
      final ws = await WebSocket.connect(uri.toString())
          .timeout(const Duration(seconds: 8));
      if (!_active) {
        await ws.close();
        return;
      }
      _socket = ws;
      ws.pingInterval = const Duration(seconds: 25);
      ws.listen(
        (raw) {
          if (raw is String && _active && identical(_socket, ws)) {
            _onFrame(ws, raw);
          }
        },
        onError: (Object e) => _closed(ws),
        onDone: () => _closed(ws),
        cancelOnError: true,
      );
    } catch (_) {
      if (_active) {
        connectionStatus.value = 'الاتصال المباشر منقطع؛ Firebase بديل';
        _retryLater();
      }
    } finally {
      _connecting = false;
    }
  }

  void _closed(WebSocket ws) {
    if (!identical(_socket, ws)) return;
    _socket = null;
    _subscribed = false;
    if (_active) {
      connectionStatus.value = 'انقطع WebSocket؛ إعادة الاتصال تلقائياً';
      _retryLater();
    }
  }

  static Map<String, dynamic> _asMap(dynamic input) {
    try {
      final value = input is String ? json.decode(input) : input;
      return value is Map ? Map<String, dynamic>.from(value) : {};
    } catch (_) { return {}; }
  }

  Future<void> _authorize(WebSocket ws, String socketId) async {
    try {
      final response = await http.post(
        Uri.parse(ApiService.baseUrl + '/taxi/v3/driver/realtime/auth'),
        headers: {
          'Authorization': 'Bearer $token', 'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
        body: json.encode({'socket_id': socketId, 'channel_name': _channel}),
      ).timeout(const Duration(seconds: 7));
      if (!_active || !identical(_socket, ws) || response.statusCode != 200) {
        throw const SocketException('Private channel refused');
      }
      final signature = (_asMap(response.body)['auth'] ?? '').toString();
      if (signature.isEmpty) throw const FormatException('Missing auth');
      ws.add(json.encode({
        'event': 'pusher:subscribe',
        'data': {'auth': signature, 'channel': _channel},
      }));
    } catch (_) {
      if (identical(_socket, ws)) await ws.close();
    }
  }

  Future<void> _ack(Map<String, dynamic> offer) async {
    final id = offer['order_id'];
    final offerId = (offer['offer_id'] ?? '').toString();
    if (id == null || offerId.isEmpty) return;
    try {
      await http.post(
        Uri.parse(ApiService.baseUrl + '/taxi/v3/driver/realtime/ack'),
        headers: {
          'Authorization': 'Bearer $token', 'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
        body: json.encode({'order_id': id, 'offer_id': offerId}),
      ).timeout(const Duration(seconds: 5));
    } catch (_) {
      // Delivery acceptance never depends on telemetry.
    }
  }

  void _onFrame(WebSocket ws, String raw) {
    final packet = _asMap(raw);
    final eventName = (packet['event'] ?? '').toString();
    final data = _asMap(packet['data']);
    if (eventName == 'pusher:connection_established') {
      final id = (data['socket_id'] ?? '').toString();
      if (id.isNotEmpty) _authorize(ws, id);
      return;
    }
    if (eventName == 'pusher:ping') {
      ws.add(json.encode({'event': 'pusher:pong', 'data': {}}));
      return;
    }
    if (eventName == 'pusher_internal:subscription_succeeded' ||
        eventName == 'pusher:subscription_succeeded') {
      _subscribed = true;
      _attempts = 0;
      connectionStatus.value = 'WebSocket متصل بقناة السائق';
      onEvent('beytei.sync', {});
      return;
    }
    if (eventName == 'pusher:error') {
      connectionStatus.value = 'خطأ بالقناة المباشرة؛ Firebase بديل';
      return;
    }
    if (!_subscribed || !eventName.startsWith('beytei.')) return;
    if (eventName == 'beytei.offer.created') {
      final expiry = int.tryParse((data['expires_at'] ?? 0).toString()) ?? 0;
      if (expiry <= DateTime.now().millisecondsSinceEpoch ~/ 1000) return;
      onEvent(eventName, data);
      _ack(data); // receipt acknowledged; not proof the alert was seen
    } else if (eventName == 'beytei.offer.expired' ||
        eventName == 'beytei.order.accepted') {
      onEvent(eventName, data);
    }
  }
}

//final ValueNotifier<bool> refreshTrigger = ValueNotifier(false);

// =============================================================================
// MAIN ENTRY POINT
// ===


// =============================================================================
// MAIN ENTRY POINT
// =============================================================================
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();

  final storedAuth = await ApiService.getStoredAuthData();

  if (storedAuth != null) {
    // 🔥 تأخير 1.5 ثانية فقط على iOS
    if (Platform.isIOS) {
      print("🍎 [iOS] Adding network initialization delay...");
      await Future.delayed(const Duration(milliseconds: 1500));
    }

    final hasBalance = await BalanceManager.initialize(storedAuth.token);
    print("✅ BalanceManager initialized: ${BalanceManager.current} points");
  }

  await NotificationService.initialize();
  runApp(const DeliveryApp());
}
// =============================================================================
// 🔥 التطبيق الرئيسي مع DebugOverlay
// =============================================================================
class DeliveryApp extends StatelessWidget {
  const DeliveryApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'كابتن توصيل',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        primarySwatch: Colors.indigo,
        fontFamily: 'Cairo',
        scaffoldBackgroundColor: Colors.grey[100],
        useMaterial3: true,
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.indigo,
          foregroundColor: Colors.white,
          centerTitle: true,
          elevation: 0,
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.indigo,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            padding: const EdgeInsets.symmetric(vertical: 16),
            textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, fontFamily: 'Cairo'),
          ),
        ),
        cardTheme: CardThemeData(
          elevation: 3,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
          margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          color: Colors.white,
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
          filled: true,
          fillColor: Colors.white,
        ),
      ),
      // ✅ تم حذف builder: (context, child) => DebugOverlay(...)
      // الآن التطبيق يعمل بشكل مباشر ونظيف
      home: const AuthGate(),
    );
  }
}
// =============================================================================
// 🔍 أداة التشخيص العائمة (NotificationDebugger)
// =============================================================================
class NotificationDebugger {
  static bool _isInitialized = false;
  static OverlayEntry? _overlayEntry;
  static final ValueNotifier<bool> _isVisible = ValueNotifier(false);
  static final List<String> _logs = [];
  static String? _lastFcmToken;
  static bool _isTesting = false;

  static void initialize(BuildContext context) {
    if (_isInitialized) return;
    _isInitialized = true;
    _showFloatingButton(context);
    _refreshFcmToken();

    // الاستماع للإشعارات الواردة
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      _log('🔔 [Foreground] تلقى إشعار: ${message.notification?.title}');
      _log('📦 البيانات: ${message.data}');
      Vibration.vibrate(duration: 300);
    });
  }

  static void _showFloatingButton(BuildContext context) {
    if (_overlayEntry != null) return;

    _overlayEntry = OverlayEntry(
      builder: (context) => Positioned(
        bottom: 30,
        right: 20,
        child: ValueListenableBuilder<bool>(
          valueListenable: _isVisible,
          builder: (context, isVisible, child) {
            if (isVisible) return const SizedBox.shrink();

            return GestureDetector(
              onTap: () => _showDebuggerSheet(context),
              child: Container(
                width: 60,
                height: 60,
                decoration: BoxDecoration(
                  color: Colors.red.shade700,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.3),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: const Icon(Icons.bug_report, color: Colors.white, size: 32),
              ),
            );
          },
        ),
      ),
    );

    Overlay.of(context)?.insert(_overlayEntry!);
  }

  static void _showDebuggerSheet(BuildContext context) {
    _isVisible.value = true;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.grey[900],
      builder: (context) => ValueListenableBuilder<bool>(
        valueListenable: _isVisible,
        builder: (context, _, child) {
          if (!_isVisible.value) return const SizedBox.shrink();

          return Container(
            height: MediaQuery.of(context).size.height * 0.85,
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      '🔍 تشخيص الإشعارات',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      onPressed: () => _isVisible.value = false,
                    ),
                  ],
                ),
                const SizedBox(height: 15),

                // بطاقة التوكن
                _buildInfoCard(
                  title: 'FCM Token',
                  value: (_lastFcmToken != null && _lastFcmToken!.length > 15)
                      ? '${_lastFcmToken!.substring(0, 20)}...'
                      : (_lastFcmToken ?? 'غير موجود'),
                  status: _lastFcmToken != null ? 'success' : 'error',
                ),
                const SizedBox(height: 10),

                // بطاقة الرصيد
                _buildInfoCard(
                  title: 'الرصيد الحالي',
                  value: '${BalanceManager.current} نقطة',
                  status: BalanceManager.current > 0 ? 'success' : 'error',
                ),
                const SizedBox(height: 20),

                // أزرار الاختبار
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    _buildTestButton(context, '🧪 فحص التوكن', _testFcmToken),
                    _buildTestButton(context, '🔊 اختبار الصوت', _testSound),
                    _buildTestButton(context, '📡 فحص السيرفر', _testServer),
                    _buildTestButton(context, '🌙 اختبار الخلفية', _testBackground),
                    _buildTestButton(context, '🧹 مسح السجل', _clearLogs),
                  ],
                ),
                const SizedBox(height: 20),

                // سجل الأحداث
                Expanded(
                  child: ListView.builder(
                    itemCount: _logs.length,
                    itemBuilder: (context, index) {
                      final log = _logs[index];
                      final color = log.contains('✅') ? Colors.green :
                      log.contains('❌') ? Colors.red :
                      log.contains('⚠️') ? Colors.yellow : Colors.grey;

                      return Container(
                        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
                        margin: const EdgeInsets.only(bottom: 4),
                        decoration: BoxDecoration(
                          color: Colors.grey[850],
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          log,
                          style: TextStyle(
                            color: color,
                            fontFamily: 'monospace',
                            fontSize: 13,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ).then((_) => _isVisible.value = false);
  }

  static Widget _buildInfoCard({
    required String title,
    required String value,
    required String status,
  }) {
    Color statusColor;
    switch (status) {
      case 'success': statusColor = Colors.green; break;
      case 'warning': statusColor = Colors.yellow; break;
      default: statusColor = Colors.red;
    }

    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: Colors.grey[850],
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: statusColor, width: 2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(color: Colors.grey, fontSize: 14)),
          const SizedBox(height: 5),
          Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white)),
        ],
      ),
    );
  }

  static Widget _buildTestButton(BuildContext context, String label, VoidCallback onTap) {
    return SizedBox(
      width: (MediaQuery.of(context).size.width - 60) / 2,
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          backgroundColor: Colors.blue.shade800,
          padding: const EdgeInsets.symmetric(vertical: 14),
        ),
        onPressed: _isTesting ? null : onTap,
        child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 13)),
      ),
    );
  }

  static void _log(String message) {
    final timestamp = DateTime.now().toIso8601String().split('.').first;
    _logs.insert(0, '[$timestamp] $message');
    if (_logs.length > 50) _logs.removeLast();
    print('DEBUG: $message');
  }

  static Future<void> _refreshFcmToken() async {
    try {
      final token = await FirebaseMessaging.instance.getToken();
      _lastFcmToken = token;
      _log(token != null
          ? '✅ FCM Token: ${token.toString().substring(0, 20)}...'
          : '❌ فشل جلب التوكن');
    } catch (e) {
      _log('❌ خطأ في جلب التوكن: $e');
    }
  }

  static Future<void> _testFcmToken() async {
    _isTesting = true;
    _log('🧪 بدء فحص التوكن...');
    await _refreshFcmToken();

    if (_lastFcmToken == null) {
      _log('❌ التوكن غير موجود - الحل: اخرج من التطبيق وأعد الدخول');
      _isTesting = false;
      return;
    }

    // إرسال التوكن للسيرفر
    final storedAuth = await ApiService.getStoredAuthData();
    if (storedAuth != null) {
      try {
        await ApiService.updateFcmToken(storedAuth.token, _lastFcmToken!);
        _log('✅ تم إرسال التوكن للسيرفر بنجاح');
      } catch (e) {
        _log('❌ فشل إرسال التوكن: $e');
      }
    }
    _isTesting = false;
  }

  static Future<void> _testSound() async {
    _log('🔊 اختبار الصوت والاهتزاز...');
    try {
      final hasVib = await Vibration.hasVibrator();
      if (hasVib == true) Vibration.vibrate(duration: 500);
      _log('✅ نجاح: الصوت والاهتزاز يعملان');
    } catch (e) {
      _log('❌ فشل: $e');
    }
  }

  static Future<void> _testServer() async {
    _log('📡 فحص اتصال السيرفر...');
    try {
      final result = await InternetAddress.lookup('google.com');
      if (result.isNotEmpty) {
        _log('✅ اتصال الإنترنت يعمل');
      } else {
        _log('❌ لا يوجد اتصال بالإنترنت');
        return;
      }
    } catch (_) {
      _log('❌ خطأ في اتصال الإنترنت');
      return;
    }

    try {
      final res = await http.get(Uri.parse('${ApiService.baseUrl}/taxi/v3/driver/hub'));
      if (res.statusCode == 200) {
        _log('✅ سيرفر التطبيق يعمل (الكود: 200)');
      } else {
        _log('❌ سيرفر التطبيق أرجع خطأ (الكود: ${res.statusCode})');
      }
    } catch (e) {
      _log('❌ خطأ في الاتصال بالسيرفر: $e');
    }
  }

  static Future<void> _testBackground() async {
    _log('🌙 اختبار الإشعارات في الخلفية...');
    _log('⚠️ 1. اضغط زر الرئيسية لوضع التطبيق في الخلفية');
    _log('⚠️ 2. انتظر 10 ثوانٍ');
    _log('⚠️ 3. سيظهر إشعار تجريبي');

    final storedAuth = await ApiService.getStoredAuthData();
    if (storedAuth == null) {
      _log('❌ لم يتم العثور على بيانات اعتماد');
      return;
    }

    try {
      final response = await http.post(
        Uri.parse('${ApiService.baseUrl}/taxi/v3/test-notification'),
        headers: {
          'Authorization': 'Bearer ${storedAuth.token}',
          'Content-Type': 'application/json',
        },
        body: json.encode({
          'fcm_token': _lastFcmToken,
        }),
      );

      if (response.statusCode == 200) {
        _log('✅ تم إرسال طلب الإشعار التجريبي للسيرفر');
        _log('📱 انتظر 10-20 ثانية لوصول الإشعار (حتى لو كان التطبيق مغلقاً)');
      } else {
        _log('❌ فشل إرسال الطلب: ${response.statusCode}');
      }
    } catch (e) {
      _log('❌ خطأ: $e');
    }
  }

  static void _clearLogs() {
    _logs.clear();
    _log('🧹 تم مسح السجلات');
  }
}

// =============================================================================
// 🔌 غلاف التشغيل الآلي للزر العائم (DebugOverlay)
// =============================================================================
class DebugOverlay extends StatefulWidget {
  final Widget child;
  const DebugOverlay({super.key, required this.child});

  @override
  State<DebugOverlay> createState() => _DebugOverlayState();
}

class _DebugOverlayState extends State<DebugOverlay> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        NotificationDebugger.initialize(context);
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// =============================================================================
// باقي الكود الأصلي (BalanceManager, NotificationService, ApiService, etc.)
// =============================================================================
// ... (ضع هنا باقي الكود من ملفك الأصلي دون تغيير) ...
// =============================================================================
// SERVICES
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (المصدر الوحيد لاستقبال الإشعارات - احترافي V3)
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (التعديل الهام هنا)
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (تم الإصلاح: سريع وفوري مع نظام الرصيد V3)
// =============================================================================
// =============================================================================
// 🔔 NOTIFICATION SERVICE (المصدر الوحيد لاستقبال الإشعارات - احترافي V3)
// =============================================================================
class NotificationService {
  static final FlutterLocalNotificationsPlugin _localParams = FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'beytei_urgent_call',
    'طلبات التوصيل العاجلة',
    description: 'تنبيهات صوتية عالية للطلبات الجديدة',
    importance: Importance.max,
    playSound: true,
    sound: RawResourceAndroidNotificationSound('woo_sound'),
    enableVibration: true,
  );

  static Future<void> initialize() async {
    // 1️⃣ طلب أذونات الإشعارات
    await FirebaseMessaging.instance.requestPermission(
      alert: true,
      badge: true,
      sound: true,
      announcement: true,
      criticalAlert: true,
    );

    // 2️⃣ تهيئة الإشعارات المحلية
    const AndroidInitializationSettings androidSettings = AndroidInitializationSettings('@mipmap/ic_launcher');
    const DarwinInitializationSettings iosSettings = DarwinInitializationSettings(
      requestSoundPermission: true,
      requestBadgePermission: true,
      requestAlertPermission: true,
    );

    await _localParams.initialize(
      const InitializationSettings(android: androidSettings, iOS: iosSettings),
      onDidReceiveNotificationResponse: (payload) {
        if (payload.notificationResponseType == NotificationResponseType.selectedNotification) {
          _handleNotificationClick(payload);
        }
      },
    );

    // 3️⃣ إنشاء قناة أندرويد
    await _localParams
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(_channel);

    // 4️⃣ 🔥 الاستماع للإشعارات الواردة والتطبيق مفتوح (Foreground)
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      RemoteNotification? notification = message.notification;
      Map<String, dynamic> data = message.data;
      print("🔔 [NotificationService] Received: ${notification?.title} | Data: $data");

      // إظهار الإشعار المحلي فوراً (لضمان سماع الصوت والاهتزاز)
      String title = notification?.title ?? data['title'] ?? "🔔 تنبيه جديد!";
      String body = notification?.body ?? data['body'] ?? "يوجد تحديث في التطبيق.";
      // If (and only if) the server sends a note marker with the push,
      // show a warning on the lock-screen notification too.
      final noteFlag = (data['has_notes'] ?? data['has_customer_note'] ?? '').toString().toLowerCase();
      if ((data['type'] == 'new_delivery' || data['type'] == 'new_order') &&
          (noteFlag == '1' || noteFlag == 'true' || noteFlag == 'yes')) {
        body = '⚠️ يوجد ملاحظات مهمة من الزبون. $body';
      }
      int notifId = notification?.hashCode ?? DateTime.now().millisecond;

      _localParams.show(
        notifId,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            _channel.id,
            _channel.name,
            channelDescription: _channel.description,
            icon: '@mipmap/ic_launcher',
            importance: Importance.max,
            priority: Priority.high,
            fullScreenIntent: true,
            playSound: true,
            sound: const RawResourceAndroidNotificationSound('woo_sound'),
            enableVibration: true,
            styleInformation: BigTextStyleInformation(body),
          ),
          iOS: const DarwinNotificationDetails(
            presentSound: true,
            sound: 'woo_sound.caf',
          ),
        ),
      );

      // تشغيل الاهتزاز الفوري
      Vibration.hasVibrator().then((hasVib) {
        if (hasVib == true) Vibration.vibrate(duration: 500);
      });

      // ========================================================================
      // 🔥🔥🔥 المنطق الجديد الآمن: التعامل مع أوامر السيرفر الخاصة 🔥🔥🔥
      // ========================================================================

      // 1. إذا انتهى وقت الطلب وانتقل لسائق آخر
      if (data['type'] == 'request_expired_for_driver') {
        print("⏳ [EXPIRED] انتهى وقت الطلب لهذا السائق. جاري تحديث الواجهة...");

        // أ) إجبار الواجهة على إعادة جلب الطلبات (سيختفي الطلب المنتهي تلقائياً)
        orderRefreshCounter.value++;

        // ب) إ رسالة توضيحية للسائق (فقط إذا كان التطبيق مفتوحاً)
        if (navigatorKey.currentState?.overlay?.context != null) {
          ScaffoldMessenger.of(navigatorKey.currentState!.overlay!.context).showSnackBar(
            SnackBar(
              content: const Row(
                children: [
                  Icon(Icons.timer_off, color: Colors.white, size: 24),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'انتهى وقت القبول! انتقل الطلب إلى سائق آخر.',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                    ),
                  ),
                ],
              ),
              backgroundColor: Colors.orange.shade800,
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 4),
              margin: const EdgeInsets.only(bottom: 100, left: 20, right: 20),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
          );
        }
      }
      // 2. التحديث العادي للطلبات الجديدة أو طلب التحديث من السيرفر
      else if (data['type'] != 'driver_rank_changed' &&
          (data['force_refresh'] == 'true' || data['type'] == 'new_delivery')) {
        print("🔥 [SERVICE] السيرفر يطلب تحديث الشاشة الآن! جاري التحديث التلقائي...");
        orderRefreshCounter.value++;
      }

      // ========================================================================

      // Ranking push is informational; do not trigger a balance refresh or
      // zero-balance navigation when a driver gains or loses a rank.
      if (data['type'] != 'driver_rank_changed') {
        _handleBackgroundData(data);
      }
    });

    // 5️⃣ الاستماع عند فتح التطبيق من الإشعار (Background/Terminated)
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      print("🔔 [NotificationService] App opened from notification: ${message.data}");
      // يمكنك إضافة منطق التوجيه هنا لاحقاً إذا أردت
    });

    // ✅✅✅ الاستماع لتجديد توكن FCM تلقائيًا (موجود سابقاً وآمن) ✅✅✅
    FirebaseMessaging.instance.onTokenRefresh.listen((newToken) async {
      print("🔄 [TOKEN REFRESH] New FCM token generated: ${newToken.substring(0, 20)}...");

      final storedAuth = await ApiService.getStoredAuthData();
      if (storedAuth != null && storedAuth.token.isNotEmpty) {
        try {
          await ApiService.updateFcmToken(storedAuth.token, newToken);
          print("✅ [TOKEN REFRESH] New token saved to server successfully");
        } catch (e) {
          print("❌ [TOKEN REFRESH] Failed to update token: $e");
        }
      }
    });

    print("✅ NotificationService initialized successfully");
  }

  // ✅ دالة معالجة بيانات الرصيد في الخلفية (لم تتغير، تعمل كما هي)
  static Future<void> _handleBackgroundData(Map<String, dynamic> data) async {
    try {
      if (data['type'] == 'balance_update' || data['new_balance'] != null || data['current_balance'] != null) {
        await BalanceManager.handleBalanceUpdate(data);
      }

      await BalanceManager.refresh();

      // التحقق من الرصيد الصفري هنا (بعد أن ضمنّا أن الإشعار ظهر وعمل الصوت)
      if (BalanceManager.current == 0) {
        await Future.delayed(const Duration(seconds: 1));
        navigatorKey.currentState?.pushReplacement(
          MaterialPageRoute(
            builder: (_) => ZeroBalanceLockScreen(
              token: '',
              onRecharge: _recharge,
            ),
          ),
        );
      }
    } catch (e) {
      print("❌ [NotificationService] Background Error: $e");
    }
  }

  static void _handleNotificationClick(NotificationResponse response) {
    if (response.payload == 'recharge') {
      _recharge();
    }
  }

  static void _recharge() {
    try {
      launchUrl(
        Uri.parse("https://wa.me/+9647854076931"),
        mode: LaunchMode.externalApplication,
      );
    } catch (e) {
      print("Could not launch WhatsApp: $e");
    }
  }

  static Future<String?> getFcmToken() async {
    try {
      return await FirebaseMessaging.instance.getToken();
    } catch (e) {
      print("Error getting FCM token: $e");
      return null;
    }
  }
}
class Helper {
  static double safeDouble(dynamic value) {
    if (value == null) return 0.0;
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? 0.0;
    return 0.0;
  }

  static Future<bool> handleLocationPermission(BuildContext context) async {
    bool serviceEnabled = await geolocator.Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (context.mounted)
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يرجى تفعيل الموقع (GPS)')));
      return false;
    }
    var perm = await geolocator.Geolocator.checkPermission();
    if (perm == geolocator.LocationPermission.denied) {
      perm = await geolocator.Geolocator.requestPermission();
      if (perm == geolocator.LocationPermission.denied) return false;
    }
    return perm != geolocator.LocationPermission.deniedForever;
  }
}

class AuthResult {
  final String token, userId, displayName;
  final bool isDriver;
  final String? driverStatus;
  final int points;

  AuthResult({
    required this.token,
    required this.userId,
    required this.displayName,
    required this.isDriver,
    this.driverStatus,
    this.points = 0,
  });

  factory AuthResult.fromJson(Map<String, dynamic> json) {
    // سيرفر لارافل يضع البيانات داخل 'data' أو 'driver'
    final data = json['data'] ?? json;
    final driver = json['driver'] ?? data;

    return AuthResult(
      token: json['token'] ?? data['api_token'] ?? '',
      userId: driver['id']?.toString() ?? data['driver_id']?.toString() ?? json['user_id']?.toString() ?? '',
      displayName: driver['name'] ?? data['name'] ?? json['display_name'] ?? 'كابتن',
      isDriver: json['is_driver'] ?? data['is_driver'] ?? true, // في لارافل نعتبره دائماً سائق
      driverStatus: data['is_active'] == true ? 'approved' : (json['driver_status'] ?? 'approved'),
      points: driver['wallet_balance'] ?? data['wallet_balance'] ?? json['points'] ?? 0,
    );
  }
}
// ============================================================================
// Beytei V6 - Display delivery line-item choices WITHOUT recalculating prices.
// Compatible with both the old order payload and the V5 WooCommerce payload.
// ============================================================================
class BeyteiDeliveryItemDetailsV6 {
  static String _value(dynamic x) => x == null || x.toString() == 'null' ? '' : x.toString().trim();

  static String _weight(dynamic source) {
    final value = _value(source);
    if (value.isEmpty) return '';
    final number = double.tryParse(value);
    if (number == null) return value;
    if (number == 0.25) return 'ربع كيلو';
    if (number == 0.5) return 'نصف كيلو';
    if (number == 0.75) return 'ثلاثة أرباع كيلو';
    if (number == 1.0) return 'كيلو';
    if (number == 1.5) return 'كيلو ونصف';
    if (number == 2.0) return 'كيلوين';
    return '$value كيلو';
  }

  static String _selectedOptionNames(dynamic raw) {
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    if (raw is Map) {
      return _selectedOptionNames(raw['options'] ?? raw['selected_options'] ?? raw['name'] ?? raw['label'] ?? raw['value']);
    }
    if (raw is! List) return '';
    final parts = <String>[];
    for (final entry in raw) {
      if (entry is Map) {
        final group = _value(entry['group_name'] ?? entry['group'] ?? entry['name']);
        final options = entry['options'] ?? entry['selected'] ?? entry['values'];
        if (options is List) {
          final names = options.map((opt) => opt is Map ? _value(opt['name'] ?? opt['option_name'] ?? opt['label'] ?? opt['title'] ?? opt['value']) : _value(opt))
              .where((name) => name.isNotEmpty).toList();
          if (names.isNotEmpty) parts.add('${group.isEmpty ? 'الإضافات' : group}: ${names.join('، ')}');
        } else if (entry['name'] != null && entry['group_name'] == null) {
          final name = _value(entry['name']);
          if (name.isNotEmpty) parts.add(name);
        }
      } else if (_value(entry).isNotEmpty) {
        parts.add(_value(entry));
      }
    }
    return parts.join(' | ');
  }

  static List<String> details(Map<String, dynamic> item, {bool isMarket = false}) {
    final parts = <String>[];
    final summary = _value(item['options_summary'] ?? item['selected_options_summary']);
    if (summary.isNotEmpty) parts.add(summary);

    final weight = _weight(item['weight_label'] ?? item['weight'] ?? item['selected_weight_kg']);
    if (weight.isNotEmpty && !summary.contains(weight) &&
        !summary.contains('الوزن') && !summary.contains('الحجم')) {
      parts.add('الوزن: $weight');
    }
    final size = _value(item['size'] ?? item['size_label']);
    if (size.isNotEmpty && !summary.contains(size) && !summary.contains('الحجم')) {
      parts.add('الحجم: $size');
    }
    if (summary.isEmpty) {
      final options = _selectedOptionNames(item['selected_options'] ?? item['options']);
      if (options.isNotEmpty) parts.add(options);
    }
    // Old WooCommerce market orders used a fractional quantity for weight.
    if (isMarket && weight.isEmpty) {
      final quantity = double.tryParse(_value(item['quantity']));
      if (quantity != null && quantity > 0 && quantity % 1 != 0) {
        parts.add('الوزن: ${_weight(quantity)}');
      }
    }
    final meta = item['meta_data'];
    if (meta is List && summary.isEmpty && weight.isEmpty) {
      for (final entry in meta) {
        if (entry is! Map) continue;
        final key = _value(entry['display_key'] ?? entry['key']);
        final value = entry['display_value'] ?? entry['value'];
        if (key == '_beytei_selected_weight_kg') {
          final v = _weight(value);
          if (v.isNotEmpty) parts.add('الوزن: $v');
        } else if (!key.startsWith('_') && value != null && value is! Map && value is! List) {
          final v = _value(value);
          if (v.isNotEmpty) parts.add('$key: $v');
        }
      }
    }
    final note = _value(item['note'] ?? item['customer_note'] ?? item['notes']);
    if (note.isNotEmpty) parts.add('📝 ملاحظة: $note');
    else if (meta is List) {
      for (final entry in meta) {
        if (entry is! Map) continue;
        if (entry['key'] == '_beytei_customer_note') {
          final v = _value(entry['value']);
          if (v.isNotEmpty) parts.add('📝 ملاحظة: $v');
        }
      }
    }
    return parts.toSet().toList();
  }


  // V8: accept the JSON list and the legacy JSON-string order-item payload.
  static List<dynamic> orderItems(Map<String, dynamic> order) {
    dynamic raw = order['line_items'] ?? order['items'];
    if (raw is List && raw.isEmpty && order['items'] is List) raw = order['items'];
    if (raw is List) return raw;
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = json.decode(raw);
        if (decoded is List) return decoded;
      } catch (_) { /* Legacy string summary remains in items_description. */ }
    }
    return const [];
  }

  static String _cleanNote(dynamic raw) {
    if (raw == null || raw is Map || raw is List) return '';
    final result = raw.toString().trim();
    if (result.isEmpty ||
        ['null', 'غير محدد', 'لا يوجد', 'لا توجد ملاحظات', 'none', '-']
            .contains(result.toLowerCase())) return '';
    return result;
  }

  /// Real customer remarks only. Never mistake the full order-items description
  /// for a note. Item-specific remarks are labelled with their product name.
  static List<String> orderNotes(Map<String, dynamic> order) {
    final result = <String>[];
    final seen = <String>{};
    void add(dynamic raw, {String productName = ''}) {
      final note = _cleanNote(raw);
      if (note.isEmpty || !seen.add(note)) return;
      result.add(productName.isEmpty ? note : '$productName: $note');
    }
    add(order['notes']);
    add(order['customer_note']);
    add(order['order_note']);
    add(order['delivery_notes']);
    for (final raw in orderItems(order)) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final name = _value(item['name']);
      add(item['note'], productName: name);
      add(item['customer_note'], productName: name);
      add(item['notes'], productName: name);
      final meta = item['meta_data'];
      if (meta is List) {
        for (final value in meta) {
          if (value is! Map) continue;
          final key = _value(value['key'] ?? value['display_key']);
          if (key == '_beytei_customer_note' || key == 'customer_note' ||
              key == 'ملاحظة' || key == 'ملاحظات') {
            add(value['value'] ?? value['display_value'], productName: name);
          }
        }
      }
    }
    if (result.isEmpty) {
      // Older orders sometimes embedded an explicitly labelled note inside
      // the human-readable items summary. Never use the whole summary as a note.
      final summary = _value(order['order_items'] ?? order['items_description']);
      final pattern = RegExp(
        r'^\s*(?:📝\s*)?(?:ملاحظات الزبون|ملاحظة الزبون|ملاحظات|ملاحظة|Notes?)\s*[:：-]\s*(.+)$',
        caseSensitive: false,
      );
      for (final line in summary.split(RegExp(r'[\r\n|]+'))) {
        final match = pattern.firstMatch(line.trim());
        if (match != null) add(match.group(1));
      }
    }
    return result;
  }

  static bool hasNotes(Map<String, dynamic> order) => orderNotes(order).isNotEmpty;

  // The server provides already-calculated prices. We only display choices.
  static List<String> choicePreview(Map<String, dynamic> order, {int maxLines = 3}) {
    final lines = <String>[];
    for (final raw in orderItems(order)) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final product = _value(item['name']);
      final selections = details(item, isMarket: order['source_type'] == 'market')
          .where((line) => !line.startsWith('📝')).toList();
      if (selections.isNotEmpty) {
        lines.add('${product.isEmpty ? 'الوجبة' : product}: ${selections.join(' • ')}');
      }
      if (lines.length >= maxLines) break;
    }
    return lines;
  }

  // V12 presentation only: remarks come from the same saved order fields.
  // No new requests, no changes to notifications or order acceptance.
  static Widget notesBanner(Map<String, dynamic> order, {VoidCallback? onTap, bool compact = false}) {
    final notes = orderNotes(order);
    if (notes.isEmpty) return const SizedBox.shrink();

    final shown = compact ? notes.take(2).toList() : notes;
    final hiddenCount = notes.length - shown.length;
    const accent = Color(0xFFC45B16);
    const inkColor = Color(0xFF422C20);

    final content = Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 10, bottom: 8),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [Color(0xFFFFF7ED), Color(0xFFFFFFFF)],
        ),
        borderRadius: BorderRadius.circular(19),
        border: Border.all(color: const Color(0xFFF3D0AA), width: 1),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF9B6430).withOpacity(0.08),
            blurRadius: 15,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: const Color(0xFFFFE7CC),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: const Icon(Icons.sticky_note_2_outlined, color: accent, size: 23),
              ),
              const SizedBox(width: 11),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('ملاحظات الزبون',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: inkColor)),
                    SizedBox(height: 2),
                    Text('يرجى الانتباه للتفاصيل قبل تجهيز الطلب',
                        style: TextStyle(fontSize: 11.5, color: Color(0xFF946B51), height: 1.4)),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFE7CC),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text('${notes.length}',
                    style: const TextStyle(fontWeight: FontWeight.w800, color: accent, fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          for (var index = 0; index < shown.length; index++) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.94),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFF5E5D6)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 2),
                    child: Icon(Icons.format_quote_rounded, color: accent, size: 19),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      shown[index],
                      textDirection: ui.TextDirection.rtl,
                      textAlign: TextAlign.start,
                      maxLines: compact ? 2 : null,
                      overflow: compact ? TextOverflow.ellipsis : null,
                      style: const TextStyle(
                        color: inkColor,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        height: 1.55,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (index < shown.length - 1) const SizedBox(height: 7),
          ],
          if (hiddenCount > 0 || onTap != null) ...[
            const SizedBox(height: 11),
            Row(
              children: [
                const Icon(Icons.touch_app_outlined, color: accent, size: 17),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    hiddenCount > 0
                        ? 'يوجد $hiddenCount ملاحظات إضافية — اضغط لعرضها'
                        : 'اضغط لقراءة تفاصيل الطلب كاملة',
                    style: const TextStyle(color: accent, fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                ),
                if (onTap != null) const Icon(Icons.chevron_left_rounded, color: accent, size: 20),
              ],
            ),
          ],
        ],
      ),
    );

    if (onTap == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(19),
        onTap: onTap,
        child: content,
      ),
    );
  }

  static Widget choicesBanner(Map<String, dynamic> order) {
    final choices = choicePreview(order);
    if (choices.isEmpty) return const SizedBox.shrink();

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 7, bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF3F6FF),
        borderRadius: BorderRadius.circular(17),
        border: Border.all(color: const Color(0xFFDAE4FA)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.tune_rounded, color: Color(0xFF3957A6), size: 20),
              SizedBox(width: 8),
              Expanded(
                child: Text('تفاصيل الوجبات والإضافات',
                    style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF253C75), fontSize: 13)),
              ),
            ],
          ),
          const SizedBox(height: 9),
          for (final choice in choices)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: Icon(Icons.check_circle_rounded, size: 15, color: Color(0xFF4A69B2)),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(choice,
                        style: const TextStyle(fontSize: 12.5, color: Color(0xFF33415D), height: 1.55)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  // Merge details omitted from the accept/status response with the original
  // available-order snapshot (no mutation of driver balances or financial totals).
  static Map<String, dynamic> preserveDetails(dynamic response, Map<String, dynamic> original) {
    final result = <String, dynamic>{...original};
    if (response is Map) result.addAll(Map<String, dynamic>.from(response));
    for (final key in const [
      'line_items', 'items', 'notes', 'customer_note', 'order_note',
      'order_items', 'items_description', 'source_type',
      // V48.1: keep the server's signed display amounts in partial accept responses.
      'v47_promotion_campaign_id', 'v47_original_food_iqd',
      'v47_platform_food_discount_iqd', 'v47_merchant_food_discount_iqd',
      'v47_platform_delivery_subsidy_iqd', 'v47_merchant_delivery_subsidy_iqd',
      'v47_restaurant_payable_iqd', 'v47_customer_total_iqd',
    ]) {
      final value = result[key];
      if (value == null || (value is String && value.trim().isEmpty) ||
          (value is List && value.isEmpty)) {
        if (original.containsKey(key)) result[key] = original[key];
      }
    }
    return result;
  }

  static Widget itemTile(dynamic raw, {bool isMarket = false}) {
    if (raw is! Map) return const SizedBox.shrink();
    final item = Map<String, dynamic>.from(raw);
    final qty = _value(item['quantity']).isNotEmpty ? _value(item['quantity']) : '1';
    final total = double.tryParse(_value(item['total'] ?? item['line_total'])) ?? 0;
    final name = _value(item['name']).isNotEmpty ? _value(item['name']) : 'وجبة';
    final detailsList = details(item, isMarket: isMarket);
    final itemNotes = detailsList.where((line) => line.startsWith('📝')).toList();
    final selections = detailsList.where((line) => !line.startsWith('📝')).toList();

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: const Color(0xFFE5EAF2)),
        borderRadius: BorderRadius.circular(17),
        boxShadow: [BoxShadow(color: const Color(0xFF243452).withOpacity(0.045), blurRadius: 9, offset: const Offset(0, 3))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (!(isMarket && (double.tryParse(qty) ?? 1.0) % 1 != 0)) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEAF1FF),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text('${qty}x', style: const TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF365FB8), fontSize: 12)),
                ),
                const SizedBox(width: 9),
              ],
              Expanded(
                child: Text(name, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: Color(0xFF1F2D42))),
              ),
              const SizedBox(width: 6),
              Text('${NumberFormat('#,###').format(total)} د.ع',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: Color(0xFF16805D))),
            ],
          ),
          if (selections.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final selection in selections)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 3),
                      child: Icon(Icons.check_circle_outline_rounded, size: 16, color: Color(0xFF4A69B2)),
                    ),
                    const SizedBox(width: 7),
                    Expanded(child: Text(selection,
                        style: const TextStyle(fontSize: 12.5, height: 1.45, color: Color(0xFF475569)))),
                  ],
                ),
              ),
          ],
          for (final note in itemNotes)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(top: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF6EB),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: const Color(0xFFF6DFC5)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.sticky_note_2_outlined, size: 18, color: Color(0xFFB96023)),
                  const SizedBox(width: 7),
                  Expanded(child: Text(note.replaceFirst('📝 ملاحظة: ', ''),
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5, height: 1.5, color: Color(0xFF79441E)))),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class Order {
  final String id;
  final String? orderStatus;
  final String pickupLocationName;
  final String? pickupLat;
  final String? pickupLng;
  final String destinationAddress;
  final String? destinationLat;
  final String? destinationLng;
  final String dateCreated;
  final String itemsDescription;
  final List<dynamic> lineItems;
  final String? notes;
  final String? customerPhone;
  final String? pickupCode;
  final String? sourceType;
  final String? driver;

  // 🔥 التعديلات المالية الجديدة (السيرفر هو الذي يرسل القيم جاهزة)
  final int deliveryFee;
  final int orderTotal;
  final int platformMarkup;
  final int totalToCollect;

  // 🆕 الحقول الجديدة للمطعم (الباركود والهاتف)
  final String? restaurantBarcode;
  final String? restaurantPhone;
  final bool requiresBarcode;

  Order({
    required this.id,
    this.orderStatus,
    required this.pickupLocationName,
    this.pickupLat,
    this.pickupLng,
    required this.destinationAddress,
    this.destinationLat,
    this.destinationLng,
    required this.dateCreated,
    required this.itemsDescription,
    this.lineItems = const [],
    this.notes,
    this.customerPhone,
    this.pickupCode,
    this.sourceType,
    this.driver,
    required this.deliveryFee,
    required this.orderTotal,
    required this.platformMarkup,
    required this.totalToCollect,
    this.restaurantBarcode,
    this.restaurantPhone,
    this.requiresBarcode = false,
  });

  factory Order.fromJson(Map<String, dynamic> json) {
    return Order(
      id: json['id'].toString(),
      orderStatus: json['order_status'],
      pickupLocationName: json['pickup_location_name'] ?? '',
      pickupLat: json['pickup_lat']?.toString(),
      pickupLng: json['pickup_lng']?.toString(),
      destinationAddress: json['destination_address'] ?? '',
      destinationLat: json['destination_lat']?.toString(),
      destinationLng: json['destination_lng']?.toString(),
      dateCreated: json['date_created'] ?? '',
      itemsDescription: (json['items_description'] ?? json['order_items'] ?? '').toString(),
      lineItems: json['line_items'] is List ? json['line_items'] : (json['items'] is List ? json['items'] : const []),
      notes: json['notes']?.toString(),
      customerPhone: json['end_customer_phone']?.toString(),
      pickupCode: json['pickup_code']?.toString(),
      sourceType: json['source_type'],
      driver: json['driver'] != null ? json['driver'].toString() : null,

      // جلب المبالغ المالية الجديدة بأمان
      deliveryFee: (json['delivery_fee'] as num?)?.toInt() ?? 0,
      orderTotal: (json['order_total'] as num?)?.toInt() ?? 0,
      platformMarkup: (json['platform_markup'] as num?)?.toInt() ?? 0,
      totalToCollect: (json['total_to_collect'] as num?)?.toInt() ?? 0,

      // 🆕 جلب بيانات المطعم الجديدة
      restaurantBarcode: json['restaurant_barcode']?.toString(),
      restaurantPhone: json['restaurant_phone']?.toString(),
      requiresBarcode: json['requires_barcode'] == true || json['requires_barcode'] == '1',
    );
  }
}
class ApiService {
  static const String baseUrl = 'https://de.beytei.com/api';
  static const _storage = FlutterSecureStorage();

  // ===========================================================================
  // 🛡️ الهيدر الموحد (لضمان الحماية ومنع صفحات HTML في كل التطبيق)
  // ===========================================================================
  static Map<String, String> _secureHeaders(String token) {
    return {
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $token',
      'Accept': 'application/json', // 🔥 درع الحماية ضد الـ HTML
    };
  }

  static Map<String, String> _secureNoCacheHeaders(String token) {
    return {
      'Authorization': 'Bearer $token',
      'Accept': 'application/json', // 🔥 درع الحماية ضد الـ HTML
      'Cache-Control': 'no-store, no-cache, must-revalidate, max-age=0',
      'Pragma': 'no-cache',
    };
  }
  // ===========================================================================

  // جلب الملف المالي الكامل للسائق
  static Future<Map<String, dynamic>> getFinancialProfile(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/financial-profile'),
        headers: _secureHeaders(t),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال'};
    }
  }

  // جلب التعويضات المعلقة للمندوب (بانتظار مراجعة التيم ليدر)
  static Future<Map<String, dynamic>> getMyPendingCompensations(String token) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/my-pending-compensations?_t=$timestamp'),
        headers: _secureNoCacheHeaders(token),
      );
      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
      return {'success': false, 'message': 'فشل الاتصال (${res.statusCode})'};
    } catch (e) {
      print("❌ [API] getMyPendingCompensations Error: $e");
      return {'success': false, 'message': 'خطأ في الاتصال: $e'};
    }
  }

  // جلب سجل التعويضات (المعتمدة + المرفوضة)
  static Future<Map<String, dynamic>> getCompensationHistory(String token) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/compensation-history?_t=$timestamp'),
        headers: _secureNoCacheHeaders(token),
      );
      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
      return {'success': false, 'message': 'فشل الاتصال (${res.statusCode})'};
    } catch (e) {
      print("❌ [API] getCompensationHistory Error: $e");
      return {'success': false, 'message': 'خطأ في الاتصال: $e'};
    }
  }

  // جلب دليل المطاعم الكامل من السيرفر
  static Future<Map<String, dynamic>> getRestaurantsDirectory(String token) async {
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/restaurants/directory?_t=$timestamp'),
        headers: _secureNoCacheHeaders(token),
      ).timeout(const Duration(seconds: 15));

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          return data;
        }
      }
      return {'success': false, 'message': 'فشل الاتصال (${res.statusCode})'};
    } catch (e) {
      print("❌ [API] getRestaurantsDirectory Error: $e");
      return {'success': false, 'message': 'خطأ في الاتصال: $e'};
    }
  }

  // تحويل الطلب لمطعم آخر
  static Future<Map<String, dynamic>> transferOrderToNewRestaurant(String token, String orderId, String newRestaurantName) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/transfer-store'),
        headers: _secureHeaders(token),
        body: json.encode({
          'order_id': orderId,
          'new_store_name': newRestaurantName,
        }),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال: $e'};
    }
  }

  // إلغاء الطلب مع السبب
  static Future<Map<String, dynamic>> cancelOrderWithReason(String token, String orderId, String reason) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/update-status'),
        headers: _secureHeaders(token),
        body: json.encode({
          'order_id': orderId,
          'status': 'cancelled',
          'cancellation_reason': reason,
        }),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال: $e'};
    }
  }

  static Future<void> storeAuthData(AuthResult auth) async {
    await _storage.write(key: 'token', value: auth.token);
    await _storage.write(key: 'uid', value: auth.userId);
    await _storage.write(key: 'name', value: auth.displayName);
    await _storage.write(key: 'status', value: auth.driverStatus);
    await _storage.write(key: 'points', value: auth.points.toString());
  }

  static Future<AuthResult?> getStoredAuthData() async {
    try {
      final t = await _storage.read(key: 'token');
      final u = await _storage.read(key: 'uid');
      final n = await _storage.read(key: 'name');
      final s = await _storage.read(key: 'status');
      final p = await _storage.read(key: 'points') ?? '0';
      if (t != null && u != null)
        return AuthResult(
          token: t,
          userId: u,
          displayName: n ?? '',
          isDriver: true,
          driverStatus: s,
          points: int.tryParse(p) ?? 0,
        );
    } catch (e) {
      await _storage.deleteAll();
    }
    return null;
  }

  static Future<void> logout() async {
    await _storage.deleteAll();
    await fb_auth.FirebaseAuth.instance.signOut();
  }

  static Future<Map<String, dynamic>> login(String phone, String password) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi-auth/v1/login'),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json', // 👈 لا يحتاج توكن هنا لكن يحتاج Accept
        },
        body: json.encode({'phone_number': phone, 'password': password}),
      );
      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': '$e'};
    }
  }

  // استخدام الإصدار 3 لقبول الطلب
  static Future<void> acceptOrderV3(String token, String orderId) async {
    final response = await http.post(
      Uri.parse('$baseUrl/taxi/v3/delivery/accept'),
      headers: _secureHeaders(token),
      body: json.encode({'order_id': orderId}),
    );

    if (response.statusCode != 200) {
      final error = json.decode(response.body);
      throw Exception(error['message'] ?? 'فشل في قبول الطلب');
    }

    final data = json.decode(response.body);
    if (data['success'] != true) {
      throw Exception(data['message'] ?? 'فشل في قبول الطلب');
    }
  }

  // مسار رفع الفاتورة للحصول على تعويض
  static Future<Map<String, dynamic>> uploadReceiptForCompensation(String t, String orderId, String base64Image, double collectedAmount) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/complete-order-with-receipt'),
        headers: _secureHeaders(t),
        body: json.encode({
          'order_id': orderId,
          'receipt_image': base64Image,
          'collected_amount': collectedAmount,
          'status': 'delivered'
        }),
      );

      if (res.body.trim().startsWith('<!DOCTYPE') || res.body.trim().startsWith('<html')) {
        return {'success': false, 'message': 'خطأ في السيرفر (استجابة HTML)'};
      }

      return json.decode(res.body);
    } catch (e) {
      print("Error uploading receipt: $e");
      return {'success': false, 'message': 'فشل في رفع الفاتورة.'};
    }
  }

  // مسار توليد الباركود لتصفية الذمة
  static Future<Map<String, dynamic>> generateSettlementBarcode(String t) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/driver/generate-settlement-barcode'),
        headers: _secureHeaders(t),
      );
      return json.decode(res.body);
    } catch (e) {
      print("Error generating barcode: $e");
      return {'success': false, 'message': 'فشل في توليد الباركود.'};
    }
  }

  // تبديل حالة السائق (متصل / غير متصل)
  static Future<Map<String, dynamic>> toggleDriverOnline(String token, bool isOnline) async {
    print("🔄 [API] جاري إرسال حالة الاتصال للسيرفر: ${isOnline ? 'متصل 🟢' : 'غير متاح 🔴'}");
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/driver/toggle-online'),
        headers: _secureHeaders(token),
        body: json.encode({'is_online': isOnline}),
      ).timeout(const Duration(seconds: 10));

      print("📡 [API] رد سيرفر الحالة: ${res.statusCode} - ${res.body}");
      return json.decode(res.body);
    } catch (e) {
      print("❌ [API] خطأ في تحديث الحالة: $e");
      return {'success': false, 'message': 'فشل الاتصال بالسيرفر'};
    }
  }

  static Future<List<Order>> getAvailableOrdersV3(String token) async {
    final response = await http.get(
      Uri.parse('$baseUrl/taxi/v3/delivery/available'),
      headers: _secureHeaders(token),
    );

    if (response.statusCode != 200) {
      throw Exception('فشل في جلب الطلبات');
    }

    final data = json.decode(response.body);
    if (data['success'] != true) {
      throw Exception(data['message'] ?? 'فشل في جلب الطلبات');
    }

    return (data['orders'] as List)
        .map((item) => Order.fromJson(item))
        .toList();
  }

  static Future<void> updateFcmToken(String token, String fcmToken) async {
    try {
      final response = await http.post(
        Uri.parse('$baseUrl/taxi-auth/v1/update-fcm-token'),
        headers: _secureHeaders(token),
        body: json.encode({'fcm_token': fcmToken}),
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        print("✅ تم تحديث توكن الإشعارات بنجاح في السيرفر!");
      } else {
        print("❌ السيرفر رفض التوكن، الكود: ${response.statusCode}");
      }
    } catch (e) {
      print("💥 حدث خطأ أثناء إرسال توكن الإشعارات: $e");
    }
  }

  static Future<Map<String, dynamic>> registerDriverV3(Map<String, String> fields, Map<String, XFile> files) async {
    try {
      var request = http.MultipartRequest('POST', Uri.parse('$baseUrl/taxi-auth/v3/register/driver'));

      request.headers.addAll({
        'Accept': 'application/json',
      });

      request.fields.addAll(fields);
      for (var entry in files.entries) {
        request.files.add(await http.MultipartFile.fromPath(entry.key, entry.value.path));
      }

      final streamedRes = await request.send();
      final res = await http.Response.fromStream(streamedRes);

      if (res.body.trim().startsWith('<!DOCTYPE') || res.body.trim().startsWith('<html')) {
        print('❌ [API ERROR] Server returned HTML: ${res.statusCode}');
        return {'success': false, 'message': 'خطأ في السيرفر الداخلي (${res.statusCode}). يرجى مراجعة لوحة التحكم.'};
      }

      return json.decode(res.body);
    } catch (e) {
      return {'success': false, 'message': 'فشل الاتصال: $e'};
    }
  }

  // دالة الطلبات فقط (أسرع - لا تطلب النقاط)
  static Future<Map<String, dynamic>> getAvailableDeliveriesOnly(String t) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/delivery/available?_t=$timestamp'),
        headers: _secureNoCacheHeaders(t),
      );

      print('📡 [API DEBUG] Status Code: ${res.statusCode}');

      if (res.body.trim().startsWith('<!DOCTYPE') || res.body.trim().startsWith('<html')) {
        print('❌ [API ERROR] Server returned HTML instead of JSON!');
        return {
          'success': false,
          'message': 'خطأ في السيرفر (استجابة HTML)',
          'orders': []
        };
      }

      final data = json.decode(res.body);

      if (res.statusCode == 403) {
        return {
          'success': false,
          'error': 'low_balance',
          'message': data['message'] ?? 'رصيد منخفض',
        };
      }

      if (res.statusCode == 200) {
        return {
          'success': true,
          'orders': data['orders'] ?? [],
        };
      }

      return {
        'success': false,
        'message': 'خطأ في الاتصال (${res.statusCode})',
        'orders': []
      };

    } catch (e) {
      print("❌ [API EXCEPTION] Error fetching orders: $e");
      return {
        'success': false,
        'message': 'فشل في الاتصال: ${e.toString()}',
        'orders': []
      };
    }
  }

  // BEYTEI_DRIVER_NOTICES_V1: additive endpoints; old app versions remain compatible.
  static Future<Map<String, dynamic>> sendDeliveryNotice(
      String token, String orderId, String kind) async {
    try {
      final endpoint = kind == 'restaurant_prepare'
          ? 'notify-restaurant-prepare'
          : 'notify-customer-near';
      final response = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/$endpoint'),
        headers: _secureHeaders(token),
        body: json.encode({'order_id': orderId}),
      ).timeout(const Duration(seconds: 12));
      final decoded = json.decode(response.body);
      return decoded is Map<String, dynamic>
          ? decoded
          : {'success': false, 'message': 'رد غير صالح من السيرفر'};
    } catch (e) {
      return {'success': false, 'message': 'تعذر الاتصال بالسيرفر لإرسال التنبيه'};
    }
  }

  static Future<Map<String, dynamic>> getDriverConnectionHealth(String token) async {
    try {
      final response = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/connection-health'),
        headers: _secureNoCacheHeaders(token),
      ).timeout(const Duration(seconds: 7));
      final decoded = json.decode(response.body);
      return decoded is Map<String, dynamic>
          ? decoded
          : {'success': false, 'message': 'رد غير صالح من السيرفر'};
    } catch (e) {
      return {'success': false, 'message': 'تعذر الاتصال بسيرفر بيتي'};
    }
  }

  static Future<Map<String, dynamic>> acceptDeliveryV3(String t, String id, {int fee = 1}) async {
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/taxi/v3/delivery/accept'),
        headers: _secureHeaders(t),
        body: json.encode({
          'order_id': id,
          'fee': fee,
          'driver_post_id': id,
          'supports_batch': true,
        }),
      );

      final decodedBody = json.decode(res.body);
      print("🔥 [API DEBUG] رد السيرفر على قبول الطلب: $decodedBody");
      return decodedBody;
    } catch (e) {
      print("❌ [API DEBUG] خطأ استثناء (Exception) في قبول الطلب: $e");
      return {
        'success': false,
        'code': 'NETWORK_UNCERTAIN',
        'message': 'تعذر التأكد من نتيجة قبول الطلب بسبب الاتصال. جار التحقق من الطلبات النشطة.'
      };
    }
  }

  static Future<List<dynamic>> getMyActiveDeliveriesList(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/my-active-delivery'),
        headers: _secureHeaders(t),
      );
      if (res.statusCode == 200) {
        final d = json.decode(res.body);
        if (d['success'] == true) {
          if (d['active_deliveries'] != null) {
            return d['active_deliveries'];
          } else if (d['delivery_order'] != null) {
            return [d['delivery_order']];
          }
        }
      }
    } catch (_) {}
    return [];
  }

  static Future<Map<String, dynamic>?> getMyActiveDelivery(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/my-active-delivery'),
        headers: _secureHeaders(t),
      );
      if (res.statusCode == 200) {
        final d = json.decode(res.body);
        if (d['success'] == true) return d['delivery_order'];
      }
    } catch (_) {}
    return null;
  }

  static Future<http.Response> updateDeliveryStatus(String t, String id, String s) => http.post(
    Uri.parse('$baseUrl/taxi/v3/delivery/update-status'),
    headers: _secureHeaders(t),
    body: json.encode({'order_id': id, 'status': s}),
  );

  static Future<void> updateDriverLocation(String t, double lat, double lng) async {
    try {
      await http.post(
        Uri.parse('$baseUrl/taxi/v3/driver/update-location'),
        headers: _secureHeaders(t),
        body: json.encode({'lat': lat, 'lng': lng}),
      );
    } catch (_) {}
  }

  static Future<int> getPoints(String t) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/hub?_t=$timestamp'),
        headers: _secureNoCacheHeaders(t),
      );

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          final val = data['data']['wallet_balance'];
          if (val is int) return val;
          if (val is double) return val.toInt();
          if (val is String) {
            return int.tryParse(val.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
          }
        }
      }
    } catch (e) {
      print("❌ Error: $e");
    }
    return 0;
  }

  static Future<List<dynamic>> getHistoryV3(String t) async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/history'),
        headers: _secureHeaders(t),
      );
      if (res.statusCode == 200) {
        final d = json.decode(res.body);
        return d['history'] ?? [];
      }
    } catch (_) {}
    return [];
  }

  static Future<Map<String, dynamic>> getDriverEarnings(String t) async {
    try {
      final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      final res = await http.get(
        Uri.parse('$baseUrl/taxi/v3/driver/earnings?_t=$timestamp'),
        headers: _secureNoCacheHeaders(t),
      );

      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
      return {'success': false, 'message': 'خطأ في السيرفر'};
    } catch (e) {
      print("Error fetching earnings: $e");
      return {'success': false, 'message': 'فشل الاتصال'};
    }
  }
}
// =============================================================================
// 🎨 شاشة الفحص الأولى (عصري وحديث)
// =============================================================================
class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  AuthResult? _auth;
  bool _isLoading = true;
  bool _hasBalance = false;

  @override
  void initState() {
    super.initState();
    _initializeApp();

    // ✅ إضافة مستمع لتحديث الشاشة تلقائياً عند تغير الرصيد
    BalanceManager.balanceNotifier.addListener(_onBalanceChanged);
  }

  // دالة جديدة للتعامل مع تغير الرصيد
  void _onBalanceChanged() {
    if (mounted) {
      setState(() {
        _hasBalance = BalanceManager.hasBalance;
      });
      print("🔄 [AuthGate] Balance changed: $_hasBalance");
    }
  }

  @override
  void dispose() {
    // ✅ تنظيف المستمع لمنع تسرب الذاكرة
    BalanceManager.balanceNotifier.removeListener(_onBalanceChanged);
    super.dispose();
  }

  Future<void> _initializeApp() async {
    try {
      // 1. تسجيل الدخول المجهول (سريع جداً)
      if (fb_auth.FirebaseAuth.instance.currentUser == null) {
        try {
          await fb_auth.FirebaseAuth.instance.signInAnonymously().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }

      // 2. جلب بيانات التخزين المحلي
      final storedAuth = await ApiService.getStoredAuthData();
      if (storedAuth == null) {
        if (mounted) setState(() {
          _auth = null;
          _isLoading = false;
        });
        return;
      }

      // 3. 🔥 الفحص المركزي للرصيد (قبل عرض أي شاشة)
      _hasBalance = await BalanceManager.initialize(storedAuth.token);

      // ✅✅✅ 4. تحديث FCM Token فوراً (مع معالجة الأخطاء والتسجيل) ✅✅✅
      try {
        final fcm = await NotificationService.getFcmToken();
        if (fcm != null && fcm.isNotEmpty) {
          // تحديث التوكن في السيرفر مع الانتظار للتأكد من النجاح
          await ApiService.updateFcmToken(storedAuth.token, fcm);
          print("✅ [AuthGate] FCM Token updated successfully: ${fcm.substring(0, 20)}...");
        } else {
          print("⚠️ [AuthGate] FCM Token is null or empty, will retry later");
        }
      } catch (e) {
        print("❌ [AuthGate] Failed to update FCM Token: $e");
        // لا نوقف التطبيق إذا فشل تحديث التوكن
      }

      // 5. تخزين بيانات المصادقة وتحديث الواجهة
      if (mounted) setState(() {
        _auth = storedAuth;
        _isLoading = false;
      });

    } catch (e) {
      print("AuthGate initialization error: $e");
      if (mounted) setState(() {
        _auth = null;
        _isLoading = false;
      });
    }
  }

  void _recharge() {
    launchUrl(
      Uri.parse("https://wa.me/+9647854076931"),
      mode: LaunchMode.externalApplication,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 🔥 شاشة فحص عصري وحديث
    if (_isLoading) {
      return Scaffold(
        body: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF667eea), Color(0xFF764ba2), Color(0xFFf093fb)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                // 🔥 Spinner حديث ومتطور
                Container(
                  width: 120,
                  height: 120,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Colors.white, Colors.white.withOpacity(0.8)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Colors.white.withOpacity(0.4),
                        blurRadius: 20,
                        spreadRadius: 5,
                      ),
                    ],
                  ),
                  child: Center(
                    child: SizedBox(
                      width: 80,
                      height: 80,
                      child: CircularProgressIndicator(
                        valueColor: AlwaysStoppedAnimation<Color>(
                          const Color(0xFF667eea),
                        ),
                        strokeWidth: 4,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 40),
                // 🔥 نص عصري
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 30, vertical: 15),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: Colors.white.withOpacity(0.3),
                      width: 2,
                    ),
                  ),
                  child: const Text(
                    'جارٍ فحص حسابك...\nانتظر لحظات',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'Cairo',
                      height: 1.5,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 20),
                // 🔥 مؤشر تقدم بصري
                Container(
                  width: 200,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                  child: LinearProgressIndicator(
                    backgroundColor: Colors.transparent,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      Colors.white.withOpacity(0.8),
                    ),
                  ),
                ),
                const SizedBox(height: 30),
                Text(
                  'نعمل على توفير أفضل تجربة لك',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.7),
                    fontSize: 14,
                    fontFamily: 'Cairo',
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // حالة 1: لا يوجد بيانات اعتماد
    if (_auth == null) return const DriverAuthGate();

    // حالة 2: الحساب غير معتمد
    if (_auth!.driverStatus != 'approved')
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.access_time, size: 60, color: Colors.orange),
              const SizedBox(height: 20),
              const Text("الحساب قيد المراجعة"),
              const SizedBox(height: 20),
              TextButton(
                onPressed: () async {
                  await ApiService.logout();
                  setState(() => _auth = null);
                },
                child: const Text("خروج"),
              )
            ],
          ),
        ),
      );

    // 🔥 حالة 3: الرصيد = 0 → شاشة الإيقاف الفوري
    // ✅ الآن: إذا تغير الرصيد، _onBalanceChanged ستعيد بناء الشاشة فوراً
    if (!_hasBalance) {
      return ZeroBalanceLockScreen(
        token: _auth!.token,
        onRecharge: _recharge,
      );
    }

    // 🔥 حالة 4: كل شيء طبيعي → الواجهة الرئيسية
    return MainDeliveryLayout(
      authResult: _auth!,
      onLogout: () async {
        await ApiService.logout();
        setState(() => _auth = null);
      },
    );
  }
}













// =============================================================================
// 💬 شاشة الدردشة الفورية المُحسنة (نظام المستند الواحد - لتوفير استهلاك Firebase)
// =============================================================================
class DriverChatPage extends StatefulWidget {
  final String orderId;
  final String customerName;
  final String driverId;
  final String driverName;
  final String? customerFcmToken; // لم نعد نعتمد عليه للإرسال، السيرفر سيتولى ذلك

  const DriverChatPage({
    super.key,
    required this.orderId,
    required this.customerName,
    required this.driverId,
    required this.driverName,
    this.customerFcmToken,
  });

  @override
  State<DriverChatPage> createState() => _DriverChatPageState();
}

class _DriverChatPageState extends State<DriverChatPage> {
  final TextEditingController _msgController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  bool _isSending = false;

  Future<void> _sendMessage() async {
    final text = _msgController.text.trim();
    if (text.isEmpty) return;

    setState(() => _isSending = true);

    final cleanOrderId = widget.orderId.trim();
    final chatDoc = FirebaseFirestore.instance.collection('OrdersChat').doc(cleanOrderId);
    final messageData = {
      'text': text,
      'senderId': widget.driverId,
      'senderName': widget.driverName,
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    };

    try {
      // تحديث المستند بإضافة الرسالة للمصفوفة (يحسب كعملية كتابة واحدة فقط)
      await chatDoc.set({
        'messages': FieldValue.arrayUnion([messageData]),
        'order_id': cleanOrderId,
        'last_updated': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      _msgController.clear();

      // النزول لأسفل القائمة بسلاسة
      if (_scrollController.hasClients) {
        _scrollController.animateTo(0.0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
      }

      // 🔥 إرسال الإشعار للزبون عبر سيرفر بيتي (التوجيه الذكي للسيرفر)
      String notifyUrl = 'https://re.beytei.com/wp-json/beytei-chat/v1/notify';

      http.post(
        Uri.parse(notifyUrl),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'target': 'customer', // 👈 نخبر السيرفر أن الهدف هو الزبون
          'sender_name': widget.driverName,
          'message': text,
          'order_id': cleanOrderId,
        }),
      ).then((response) {
        if (response.statusCode == 200) {
          print("✅ تم إرسال طلب إشعار الدردشة للسيرفر بنجاح");
        } else {
          print("⚠️ فشل إرسال الإشعار من السيرفر: ${response.body}");
        }
      }).catchError((e) {
        print("❌ خطأ في الاتصال بسيرفر الإشعارات: $e");
      });

    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('فشل الإرسال: $e'), backgroundColor: Colors.red));
      }
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  String _formatTime(int? epoch) {
    if (epoch == null) return '';
    final date = DateTime.fromMillisecondsSinceEpoch(epoch);
    return DateFormat('hh:mm a').format(date);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F7FA), // لون خلفية عصري ومريح
      appBar: AppBar(
        title: Row(
          children: [
            Stack(
              children: [
                const CircleAvatar(
                  backgroundColor: Colors.white24,
                  child: Icon(Icons.person, color: Colors.white),
                ),
                Positioned(
                  bottom: 0,
                  right: 0,
                  child: Container(
                    width: 12, height: 12,
                    decoration: BoxDecoration(color: Colors.green, shape: BoxShape.circle, border: Border.all(color: Colors.indigo, width: 2)),
                  ),
                )
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.customerName, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  Text("طلب #${widget.orderId.trim()}", style: const TextStyle(fontSize: 12, color: Colors.white70)),
                ],
              ),
            ),
          ],
        ),
        backgroundColor: Colors.indigo,
        elevation: 0,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(bottom: Radius.circular(20))),
      ),
      body: Column(
        children: [
          // 📜 منطقة عرض الرسائل
          Expanded(
            child: StreamBuilder<DocumentSnapshot>(
              stream: FirebaseFirestore.instance.collection('OrdersChat').doc(widget.orderId.trim()).snapshots(),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }

                if (!snapshot.hasData || !snapshot.data!.exists) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.chat_bubble_outline, size: 80, color: Colors.grey.shade300),
                        const SizedBox(height: 15),
                        Text('ابدأ الدردشة مع الزبون الآن', style: TextStyle(color: Colors.grey.shade500, fontSize: 16)),
                      ],
                    ),
                  );
                }

                final data = snapshot.data!.data() as Map<String, dynamic>;
                List<dynamic> messages = data['messages'] ?? [];

                // ترتيب الرسائل من الأحدث للأقدم
                messages.sort((a, b) => (b['timestamp'] as int).compareTo(a['timestamp'] as int));

                return ListView.builder(
                  reverse: true,
                  controller: _scrollController,
                  padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 20),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final msg = messages[index] as Map<String, dynamic>;
                    final isMe = msg['senderId'] == widget.driverId;
                    return _buildMessageBubble(msg, isMe);
                  },
                );
              },
            ),
          ),

          // ⌨️ منطقة إدخال النص العصرية
          Container(
            padding: const EdgeInsets.only(left: 10, right: 10, bottom: 20, top: 10),
            decoration: BoxDecoration(
              color: Colors.white,
              boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 15, offset: const Offset(0, -5))],
              borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
            ),
            child: SafeArea(
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _msgController,
                      decoration: InputDecoration(
                        hintText: 'اكتب رسالة...',
                        hintStyle: TextStyle(color: Colors.grey.shade400),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(30), borderSide: BorderSide.none),
                        filled: true,
                        fillColor: Colors.grey.shade100,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                      ),
                      maxLines: null,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _sendMessage(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  GestureDetector(
                    onTap: _isSending ? null : _sendMessage,
                    child: Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(colors: [Colors.indigo, Colors.indigoAccent]),
                        shape: BoxShape.circle,
                        boxShadow: [BoxShadow(color: Colors.indigo.withOpacity(0.3), blurRadius: 8, offset: const Offset(0, 4))],
                      ),
                      child: _isSending
                          ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                          : const Icon(Icons.send_rounded, color: Colors.white, size: 24),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // 💬 تصميم فقاعة الرسالة
  Widget _buildMessageBubble(Map<String, dynamic> msg, bool isMe) {
    return Align(
      alignment: isMe ? Alignment.centerLeft : Alignment.centerRight,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
        decoration: BoxDecoration(
          gradient: isMe
              ? const LinearGradient(colors: [Colors.indigo, Color(0xFF5C6BC0)])
              : const LinearGradient(colors: [Colors.white, Colors.white]),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(20),
            topRight: const Radius.circular(20),
            bottomLeft: Radius.circular(isMe ? 0 : 20),
            bottomRight: Radius.circular(isMe ? 20 : 0),
          ),
          boxShadow: [
            BoxShadow(
                color: isMe ? Colors.indigo.withOpacity(0.2) : Colors.black.withOpacity(0.05),
                blurRadius: 8,
                offset: const Offset(0, 3)
            )
          ],
        ),
        child: Column(
          crossAxisAlignment: isMe ? CrossAxisAlignment.start : CrossAxisAlignment.end,
          children: [
            Text(
              msg['text'] ?? '',
              style: TextStyle(color: isMe ? Colors.white : Colors.black87, fontSize: 16, height: 1.3),
            ),
            const SizedBox(height: 6),
            Text(
              _formatTime(msg['timestamp'] as int?),
              style: TextStyle(color: isMe ? Colors.white70 : Colors.grey.shade500, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }
}










// =============================================================================
// شاشة إيقاف الحساب عند 0 نقاط (محسّنة وصحيحة)
// =============================================================================
// شاشة إيقاف الحساب عند 0 نقاط (مع زر تسجيل الخروج)
// =============================================================================
class ZeroBalanceLockScreen extends StatefulWidget {
  final String token;
  final VoidCallback onRecharge;
  const ZeroBalanceLockScreen({super.key, required this.token, required this.onRecharge});

  @override
  State<ZeroBalanceLockScreen> createState() => _ZeroBalanceLockScreenState();
}

class _ZeroBalanceLockScreenState extends State<ZeroBalanceLockScreen> {
  @override
  void initState() {
    super.initState();
    BalanceManager.balanceNotifier.addListener(_autoUnlock);
  }

  void _autoUnlock() {
    if (BalanceManager.current > 0 && mounted) {
      BalanceManager.balanceNotifier.removeListener(_autoUnlock);
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const AuthGate()),
            (route) => false,
      );
    }
  }

  @override
  void dispose() {
    BalanceManager.balanceNotifier.removeListener(_autoUnlock);
    super.dispose();
  }

  Future<void> _refreshBalance(BuildContext context) async {
    try {
      bool success = await BalanceManager.refresh();
      await Future.delayed(const Duration(milliseconds: 500));

      if (!context.mounted) return;

      if (success) {
        if (BalanceManager.hasBalance) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("✅ تم تحديث المحفظة بنجاح!"), backgroundColor: Colors.green),
          );
          Navigator.pushAndRemoveUntil(
            context,
            MaterialPageRoute(builder: (_) => const AuthGate()),
                (route) => false,
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("⚠️ الرصيد الفعلي لا يزال صفر. يرجى الشحن."), backgroundColor: Colors.orange),
          );
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("❌ فشل الاتصال بالسيرفر. تأكد من جودة الإنترنت وحاول مجدداً."), backgroundColor: Colors.red),
        );
      }
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("❌ حدث خطأ: ${e.toString()}"), backgroundColor: Colors.red),
      );
    }
  }

  // ✅ الدالة الجديدة لتسجيل الخروج
  Future<void> _logout(BuildContext context) async {
    await ApiService.logout(); // مسح البيانات من الذاكرة المحلية
    if (context.mounted) {
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const AuthGate()),
            (route) => false, // إزالة جميع الشاشات السابقة والعودة لبوابة الدخول
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(colors: [Color(0xFF667eea), Color(0xFF764ba2), Color(0xFFf093fb)], begin: Alignment.topLeft, end: Alignment.bottomRight),
        ),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.credit_card, size: 80, color: Colors.white),
              const SizedBox(height: 20),
              Text('رصيدك ${BalanceManager.current} نقطة', style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
              const SizedBox(height: 30),
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.1), borderRadius: BorderRadius.circular(15)),
                child: Column(
                  children: [
                    const Text("لقد نفذت نقاطك", style: TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 10),
                    const Text("للاستمرار في قبول الطلبات، عليك شحن محفظتك", textAlign: TextAlign.center, style: TextStyle(color: Colors.white, fontSize: 16)),
                    const SizedBox(height: 20),
                    OutlinedButton.icon(
                      onPressed: widget.onRecharge,
                      icon: const Icon(Icons.phone, color: Colors.green),
                      label: const Text("شحن عبر واتساب", style: TextStyle(color: Colors.white)),
                      style: OutlinedButton.styleFrom(side: const BorderSide(color: Colors.white, width: 2), padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), foregroundColor: Colors.white),
                    ),
                    const SizedBox(height: 15),

                    // زر التحديث
                    TextButton(
                      onPressed: () => _refreshBalance(context),
                      child: const Text("تم الشحن؟ اضغط للتحديث", style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                    ),

                    const Divider(color: Colors.white30, thickness: 1, height: 20),

                    // توزيع البوسترات لا يتطلب رصيد نقاط طلبات الدلفري.
                    TextButton.icon(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const PosterWorkerAccessPage()),
                      ),
                      icon: const Icon(Icons.map_outlined, color: Colors.white),
                      label: const Text('توزيع البوسترات — حساب مستقل',
                          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                    // ✅ زر تسجيل الخروج الجديد
                    TextButton.icon(
                      onPressed: () => _logout(context),
                      icon: const Icon(Icons.logout, color: Colors.redAccent, size: 20),
                      label: const Text("تسجيل الخروج", style: TextStyle(color: Colors.redAccent, fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// AUTH SYSTEM
// =============================================================================
class DriverAuthGate extends StatefulWidget {
  const DriverAuthGate({super.key});

  @override
  State<DriverAuthGate> createState() => _DriverAuthGateState();
}

class _DriverAuthGateState extends State<DriverAuthGate> {
  bool _isLogin = true;
  void _toggle() => setState(() => _isLogin = !_isLogin);

  void _onSuccess(AuthResult a) {
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => MainDeliveryLayout(
          authResult: a,
          onLogout: () async {
            await ApiService.logout();
            setState(() {});
          },
        ),
      ),
          (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) =>
      _isLogin ? DriverLogin(onToggle: _toggle, onSuccess: _onSuccess) : DriverRegisterV3(onToggle: _toggle);
}

class DriverLogin extends StatefulWidget {
  final VoidCallback onToggle;
  final Function(AuthResult) onSuccess;
  const DriverLogin({super.key, required this.onToggle, required this.onSuccess});

  @override
  State<DriverLogin> createState() => _DriverLoginState();
}

class _DriverLoginState extends State<DriverLogin> {
  final p = TextEditingController(), pass = TextEditingController();
  bool _load = false;

  Future<void> _go() async {
    setState(() => _load = true);

    try {
      final res = await ApiService.login(p.text, pass.text);

      setState(() => _load = false);

      if (res['success'] == true) {
        final a = AuthResult.fromJson(res);

        if (true) { // تم الإلغاء لأن لارافل يتعامل مع السائقين حصراً {
          // 1. حفظ بيانات المصادقة محلياً
          await ApiService.storeAuthData(a);

          // ✅✅✅ 2. تحديث FCM Token فوراً بعد تسجيل الدخول (مع معالجة الأخطاء) ✅✅✅
          try {
            final fcm = await NotificationService.getFcmToken();

            if (fcm != null && fcm.isNotEmpty) {
              // استخدام await لضمان اكتمال التحديث قبل المتابعة
              await ApiService.updateFcmToken(a.token, fcm);
              print("✅ [Login] FCM Token updated successfully: ${fcm.substring(0, 20)}...");
            } else {
              print("⚠️ [Login] FCM Token is null or empty, will retry on next app start");
            }
          } catch (e) {
            // لا نوقف التطبيق إذا فشل تحديث التوكن، لكن نسجل الخطأ
            print("❌ [Login] Failed to update FCM Token: $e");
          }

          // 3. الانتقال للشاشة الرئيسية
          widget.onSuccess(a);

        } else {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('ليس حساب سائق'))
          );
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(res['message'] ?? 'فشل تسجيل الدخول'))
        );
      }
    } catch (e) {
      setState(() => _load = false);
      print("❌ [Login] Exception: $e");
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('حدث خطأ: ${e.toString()}'))
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.local_shipping, size: 80, color: Colors.indigo),
            const SizedBox(height: 30),
            TextField(
              controller: p,
              decoration: const InputDecoration(labelText: "رقم الهاتف", prefixIcon: Icon(Icons.phone)),
              keyboardType: TextInputType.phone,
            ),
            const SizedBox(height: 15),
            TextField(
              controller: pass,
              decoration: const InputDecoration(labelText: "كلمة المرور", prefixIcon: Icon(Icons.lock)),
              obscureText: true,
            ),
            const SizedBox(height: 30),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _load ? null : _go,
                child: _load
                    ? const CircularProgressIndicator(color: Colors.white)
                    : const Text("دخول"),
              ),
            ),
            TextButton(
                onPressed: widget.onToggle,
                child: const Text("ليس لديك حساب؟ سجل الآن")
            ),
            const Divider(height: 28),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const PosterWorkerAccessPage(),
                ),
              ),
              icon: const Icon(Icons.route_outlined),
              label: const Text('توزيع البوسترات — تسجيل أو دخول مستقل'),
            ),
          ],
        ),
      ),
    );
  }
}
class DriverRegisterV3 extends StatefulWidget {
  final VoidCallback onToggle;
  const DriverRegisterV3({super.key, required this.onToggle});

  @override
  State<DriverRegisterV3> createState() => _DriverRegisterV3State();
}

class _DriverRegisterV3State extends State<DriverRegisterV3> {
  final _formKey = GlobalKey<FormState>();
  final name = TextEditingController(),
      phone = TextEditingController(),
      pass = TextEditingController(),
      model = TextEditingController(),
      color = TextEditingController();
  String vType = 'Car';
  XFile? imgReg, imgId, imgSelfie, imgRes;
  bool _load = false;
  final ImagePicker _picker = ImagePicker();

  Future<void> _pick(String type) async {
    final f = await _picker.pickImage(
      source: type == 'selfie' ? ImageSource.camera : ImageSource.gallery,
      imageQuality: 60,
    );
    if (f != null)
      setState(() {
        if (type == 'reg') imgReg = f;
        if (type == 'id') imgId = f;
        if (type == 'selfie') imgSelfie = f;
        if (type == 'res') imgRes = f;
      });
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (imgReg == null || imgId == null || imgSelfie == null || imgRes == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يجب رفع جميع الصور الأربعة')));
      return;
    }
    setState(() => _load = true);
    final fields = {
      'name': name.text,
      'phone': phone.text,
      'password': pass.text,
      'vehicle_type': vType,
      'car_model': model.text,
      'car_color': color.text
    };
    final files = {
      'vehicle_registration_image': imgReg!,
      'personal_id_image': imgId!,
      'selfie_image': imgSelfie!,
      'residence_card_image': imgRes!
    };
    final res = await ApiService.registerDriverV3(fields, files);
    setState(() => _load = false);
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('تم التسجيل بنجاح! انتظر الموافقة.'),
        backgroundColor: Colors.green,
      ));
      widget.onToggle();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(res['message'] ?? 'فشل'),
        backgroundColor: Colors.red,
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("تسجيل سائق جديد (V3)")),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Form(
          key: _formKey,
          child: Column(
            children: [
              TextFormField(
                controller: name,
                decoration: const InputDecoration(labelText: "الاسم الكامل"),
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: phone,
                decoration: const InputDecoration(labelText: "الهاتف"),
                keyboardType: TextInputType.phone,
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: pass,
                decoration: const InputDecoration(labelText: "كلمة المرور"),
                obscureText: true,
                validator: (v) => v!.length < 6 ? "قصيرة جداً" : null,
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField(
                value: vType,
                items: const [
                  DropdownMenuItem(value: 'Car', child: Text('دراجة')),
                  DropdownMenuItem(value: 'Tuktuk', child: Text('تكتك')),
                ],
                onChanged: (v) => setState(() => vType = v!),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: model,
                decoration: const InputDecoration(labelText: "موديل المركبة"),
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: color,
                decoration: const InputDecoration(labelText: "اللون"),
                validator: (v) => v!.isEmpty ? "مطلوب" : null,
              ),
              const SizedBox(height: 20),
              const Text(
                "المستمسكات المطلوبة",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 10),
              GridView.count(
                shrinkWrap: true,
                crossAxisCount: 2,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.5,
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  _imgBtn("السنوية", imgReg, () => _pick('reg')),
                  _imgBtn("الهوية", imgId, () => _pick('id')),
                  _imgBtn("السيلفي", imgSelfie, () => _pick('selfie')),
                  _imgBtn("بطاقة السكن", imgRes, () => _pick('res')),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _load ? null : _submit,
                  child: _load ? const CircularProgressIndicator(color: Colors.white) : const Text("إرسال الطلب"),
                ),
              ),
              TextButton(onPressed: widget.onToggle, child: const Text("لديك حساب؟ سجل دخول")),
            ],
          ),
        ),
      ),
    );
  }

  Widget _imgBtn(String t, XFile? f, VoidCallback tap) => InkWell(
    onTap: tap,
    child: Container(
      decoration: BoxDecoration(
        color: f != null ? Colors.green[100] : Colors.grey[200],
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.grey),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            f != null ? Icons.check_circle : Icons.camera_alt,
            color: f != null ? Colors.green : Colors.grey,
          ),
          Text(t),
        ],
      ),
    ),
  );
}

// =============================================================================
// MAIN LAYOUT
// =============================================================================
// =============================================================================
// MAIN LAYOUT
// =============================================================================
// =============================================================================
// MAIN LAYOUT - الإصدار النهائي (مع orderRefreshCounter)
// =============================================================================

class DriverActiveOrdersPager extends StatelessWidget {
  final List<dynamic> orders;
  final AuthResult authResult;
  final VoidCallback onDeliveryFinished;
  final VoidCallback onDataChanged;
  final VoidCallback onGoToAvailableOrders;

  const DriverActiveOrdersPager({
    super.key,
    required this.orders,
    required this.authResult,
    required this.onDeliveryFinished,
    required this.onDataChanged,
    required this.onGoToAvailableOrders,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        PageView.builder(
          itemCount: orders.length,
          itemBuilder: (context, index) {
            return DriverCurrentDeliveryScreen(
              key: ValueKey('active_order_${orders[index]['id']}'),
              initialDelivery: orders[index],
              authResult: authResult,
              onDeliveryFinished: onDeliveryFinished,
              onDataChanged: onDataChanged,
            );
          },
        ),

        // مؤشر يوضح للمندوب أنه يمتلك أكثر من طلب
        if (orders.length > 1)
          Positioned(
            top: 10,
            left: 0,
            right: 0,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(orders.length, (index) => Container(
                margin: const EdgeInsets.symmetric(horizontal: 4),
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.indigo.withOpacity(0.8),
                  border: Border.all(color: Colors.white, width: 2),
                ),
              )),
            ),
          ),

        // زر إضافي للعودة لشاشة الطلبات المتاحة إذا أراد دمج طلب آخر
        if (orders.length < 3) // بناءً على الحد الأقصى
          Positioned(
            bottom: 20,
            left: 20,
            child: FloatingActionButton.extended(
              onPressed: onGoToAvailableOrders,
              backgroundColor: Colors.amber,
              icon: const Icon(Icons.add_shopping_cart, color: Colors.black87),
              label: const Text("دمج طلب", style: TextStyle(color: Colors.black87, fontWeight: FontWeight.bold)),
            ),
          ),
      ],
    );
  }
}
// =============================================================================
// الشاشة الرئيسية للمندوب (Main Delivery Layout) - الإصدار النهائي
// =============================================================================
class MainDeliveryLayout extends StatefulWidget {
  final AuthResult authResult;
  final VoidCallback onLogout;

  const MainDeliveryLayout({
    super.key,
    required this.authResult,
    required this.onLogout,
  });

  @override
  State<MainDeliveryLayout> createState() => _MainDeliveryLayoutState();
}

class _MainDeliveryLayoutState extends State<MainDeliveryLayout> with WidgetsBindingObserver {
  int _idx = 0;
  List<dynamic> _activeOrders = [];
  Timer? _locationTimer;
  bool _isRefreshingOrders = false;
  bool _isViewingAvailableWhileActive = false;
  Map<String, dynamic>? _realCompetitionSummary;
  DateTime? _lastCompetitionRead;
  bool _competitionLoading = false;

  static const _deliveriesKey = ValueKey('deliveries_screen');
  static const _earningsKey = ValueKey('earnings_screen');
  static const _historyKey = ValueKey('history_screen');
  static const _pointsKey = ValueKey('points_screen');
  static const _currentDeliveryKey = ValueKey('current_delivery_screen');

  @override
  void initState() {
    super.initState();
    print("🔹 [MAIN-LAYOUT] initState: تهيئة الواجهة الرئيسية");

    // إضافة مراقب دورة حياة التطبيق
    WidgetsBinding.instance.addObserver(this);

    _chk();
    _loadCompetitionSummary();
    _startLocationTracking();
    orderRefreshCounter.addListener(_handleGlobalRefresh);

    // 🔥 فحص حالة الاتصال عند الدخول وإظهار التنبيه إذا كان مغلقاً
    _checkInitialOnlineStatus();
  }

  @override
  void dispose() {
    _locationTimer?.cancel();
    orderRefreshCounter.removeListener(_handleGlobalRefresh);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // 🔥 التنبيه عند الدخول إذا كان السائق غير متصل
  Future<void> _checkInitialOnlineStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final isOnline = prefs.getBool('driver_is_online') ?? true;

    if (!isOnline && mounted) {
      Future.delayed(const Duration(milliseconds: 800), () {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Row(
                children: [
                  Icon(Icons.wifi_off, color: Colors.white, size: 28),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'أنت غير متصل حالياً!\nقم بتفعيل زر "متصل" في الأعلى لاستقبال الطلبات الجديدة.',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                    ),
                  ),
                ],
              ),
              backgroundColor: Colors.orange.shade800,
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 6),
              margin: const EdgeInsets.only(bottom: 100, left: 20, right: 20),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
            ),
          );
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      print("📱 [APP] عاد التطبيق للواجهة (استيقظ)! جاري التحديث التلقائي...");
      orderRefreshCounter.value++;
      _loadCompetitionSummary();
    }
  }

  void _handleGlobalRefresh() {
    if (mounted) _chk();
  }

  void _startLocationTracking() {
    _locationTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (_activeOrders.isNotEmpty && _idx == 0) {
        try {
          final position = await geolocator.Geolocator.getCurrentPosition(
            desiredAccuracy: geolocator.LocationAccuracy.high,
          );
          ApiService.updateDriverLocation(widget.authResult.token, position.latitude, position.longitude);
        } catch (_) {}
      }
    });
  }

  Future<void> _chk() async {
    final orders = await ApiService.getMyActiveDeliveriesList(widget.authResult.token);
    if (mounted) {
      if (_activeOrders.isEmpty && orders.isEmpty) return;
      setState(() {
        _activeOrders = orders;
        if (_activeOrders.isEmpty) {
          _isViewingAvailableWhileActive = false;
        }
      });
    }
  }

  void _onDeliveryAccepted(Map<String, dynamic> order) {
    setState(() {
      _isViewingAvailableWhileActive = false;
      _idx = 0;
    });
    _chk();
    BalanceManager.refresh();
  }

  void _handleDeliveryFinished() {
    _chk();
    BalanceManager.refresh();
    orderRefreshCounter.value++;
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      // الصفحة الأولى: الطلبات
      (_activeOrders.isNotEmpty && !_isViewingAvailableWhileActive)
          ? DriverActiveOrdersPager(
        key: _currentDeliveryKey,
        orders: _activeOrders,
        authResult: widget.authResult,
        onDeliveryFinished: _handleDeliveryFinished,
        onDataChanged: _chk,
        onGoToAvailableOrders: () {
          setState(() => _isViewingAvailableWhileActive = true);
        },
      )
          : Column(
        children: [
          // 🔥 هنا يتم عرض مفتاح الاتصال العصري + الرصيد في الأعلى بشكل أنيق
          ModernOnlineToggle(token: widget.authResult.token),
          _buildCompactBalanceHeader(),
          _buildCompetitionSummaryHeader(),
          // حساب بوسترات مستقل، لا يستخدم توكن الطلبات أو محفظة الدلفري.
          const PosterDistributionEntry(),

          Expanded(
            child: Stack(
              children: [
                DriverAvailableDeliveriesV3Screen(
                  key: _deliveriesKey,
                  authResult: widget.authResult,
                  activeOrdersCount: _activeOrders.length,
                  onDeliveryAccepted: _onDeliveryAccepted,
                  onRefresh: _chk,
                ),
                if (_isViewingAvailableWhileActive)
                  Positioned(
                    bottom: 20,
                    right: 20,
                    child: FloatingActionButton.extended(
                      onPressed: () => setState(() => _isViewingAvailableWhileActive = false),
                      backgroundColor: Colors.indigo,
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      label: const Text(
                        "العودة لطلباتي",
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),

      // الصفحات الأخرى
      EarningsTab(key: _earningsKey, token: widget.authResult.token),
      HistoryTabV3(
        key: _historyKey,
        token: widget.authResult.token,
        onOpenActive: (order) {
          setState(() {
            if (!_activeOrders.any((o) => o['id'] == order['id'])) {
              _activeOrders.add(order);
            }
            _isViewingAvailableWhileActive = false;
            _idx = 0;
          });
        },
      ),
      PointsTab(key: _pointsKey, token: widget.authResult.token, onLogout: widget.onLogout),
    ];

    return Scaffold(
      backgroundColor: Colors.grey.shade50, // خلفية عامة أنيقة
      appBar: AppBar(
        title: Text(
          _idx == 0
              ? ((_activeOrders.isNotEmpty && !_isViewingAvailableWhileActive)
              ? "طلبات جارية (${_activeOrders.length})"
              : "الطلبات المتاحة")
              : (_idx == 1 ? "أرباحي" : (_idx == 2 ? "السجل" : "حسابي")),
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        centerTitle: true,
        elevation: 0,
        actions: [
          if (_idx == 0 && (_activeOrders.isEmpty || _isViewingAvailableWhileActive))
            IconButton(
              icon: _isRefreshingOrders
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                  : const Icon(Icons.refresh),
              onPressed: () async {
                setState(() => _isRefreshingOrders = true);
                orderRefreshCounter.value++;
                await Future.delayed(const Duration(seconds: 2));
                if (mounted) setState(() => _isRefreshingOrders = false);
              },
            ),
          if (_idx != 0 || (_activeOrders.isNotEmpty && !_isViewingAvailableWhileActive))
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: () {
                if (_idx == 0) _chk();
              },
            ),
        ],
      ),
      body: pages[_idx],
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _idx,
        type: BottomNavigationBarType.fixed,
        selectedItemColor: Colors.indigo,
        unselectedItemColor: Colors.grey,
        backgroundColor: Colors.white,
        elevation: 10,
        onTap: (i) => setState(() => _idx = i),
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.home_rounded), label: "الرئيسية"),
          BottomNavigationBarItem(icon: Icon(Icons.account_balance_wallet_rounded), label: "أرباحي"),
          BottomNavigationBarItem(icon: Icon(Icons.history_rounded), label: "السجل"),
          BottomNavigationBarItem(icon: Icon(Icons.person_rounded), label: "حسابي"),
        ],
      ),
    );
  }

  Future<void> _loadCompetitionSummary() async {
    if (_competitionLoading) return;
    final now = DateTime.now();
    if (_lastCompetitionRead != null &&
        now.difference(_lastCompetitionRead!) < const Duration(minutes: 3)) return;
    _competitionLoading = true;
    _lastCompetitionRead = now;
    try {
      final response = await http.get(
        Uri.parse('https://de.beytei.com/api/driver/stats/performance'),
        headers: {'Authorization': 'Bearer ${widget.authResult.token}', 'Accept': 'application/json'},
      ).timeout(const Duration(seconds: 12));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (mounted && data is Map && data['success'] == true) {
          setState(() => _realCompetitionSummary = Map<String,dynamic>.from(data));
        }
      }
    } catch (_) {
      // Ranking is optional; never block live delivery actions on a failed read.
    } finally { _competitionLoading = false; }
  }

  Widget _buildCompetitionSummaryHeader() {
    final info = _realCompetitionSummary;
    final my = info?['my_data'] is Map ? info!['my_data'] as Map : <String,dynamic>{};
    final ratings = info?['ratings'] is Map ? info!['ratings'] as Map : <String,dynamic>{};
    final rank = (double.tryParse('${my['current_score'] ?? 0}') ?? 0) > 0
        ? (int.tryParse('${my['current_rank'] ?? 0}') ?? 0)
        : 0;
    final total = int.tryParse('${my['zone_driver_count'] ?? 0}') ?? 0;
    final stars = double.tryParse('${ratings['average'] ?? 0}') ?? 0.0;
    final ratedCount = int.tryParse('${ratings['total_count'] ?? 0}') ?? 0;
    return InkWell(
      onTap: () => Navigator.push(context,
          MaterialPageRoute(builder: (_) => const DriverPerformanceScreen())).then((_) => _loadCompetitionSummary()),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(color: Colors.white,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.amber.shade300)),
        child: Row(children: [
          const Icon(Icons.emoji_events, color: Colors.orange, size: 27),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('مركزك وتقييمك في منطقتك',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            Text(rank > 0 ? 'المركز #$rank من $total' : 'اضغط لمعرفة مركزك',
                style: const TextStyle(color: Colors.black54, fontSize: 12)),
          ])),
          const Icon(Icons.star, color: Colors.amber, size: 19),
          Text(ratedCount > 0 ? stars.toStringAsFixed(2) : '—',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
          const SizedBox(width: 6),
          const Icon(Icons.arrow_forward_ios, size: 14, color: Colors.grey),
        ]),
      ),
    );
  }

  // 🔥 ويدجت مصغر وأنيق لعرض الرصيد بجانب مفتاح الاتصال
  Widget _buildCompactBalanceHeader() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.indigo.shade50,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.indigo.shade100),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: const BoxDecoration(color: Colors.indigo, shape: BoxShape.circle),
            child: const Icon(Icons.stars_rounded, color: Colors.white, size: 18),
          ),
          const SizedBox(width: 10),
          const Text("رصيدك الحالي:", style: TextStyle(color: Colors.indigo, fontWeight: FontWeight.w600, fontSize: 14)),
          const SizedBox(width: 6),
          ValueListenableBuilder<int>(
            valueListenable: BalanceManager.balanceNotifier,
            builder: (context, balance, child) {
              return Text(
                '$balance نقطة',
                style: const TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold, fontSize: 16),
              );
            },
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// 🔥 ويدجت مفتاح الاتصال العصري والحديث (Modern Online Toggle)
// =============================================================================
class ModernOnlineToggle extends StatefulWidget {
  final String token;
  const ModernOnlineToggle({super.key, required this.token});

  @override
  State<ModernOnlineToggle> createState() => _ModernOnlineToggleState();
}

class _ModernOnlineToggleState extends State<ModernOnlineToggle> {
  bool _isOnline = true;
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _checkAndLoadStatus();
  }

  Future<void> _checkAndLoadStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final savedStatus = prefs.getBool('driver_is_online') ?? true;
    final lastToggleTime = prefs.getInt('last_toggle_time') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;

    // ⏱️ مدة 8 ساعات بالميلي ثانية
    const eightHoursInMillis = 28800000;

    if (savedStatus && (now - lastToggleTime > eightHoursInMillis)) {
      // إيقاف تلقائي بعد 8 ساعات
      await prefs.setBool('driver_is_online', false);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = false);
      await _updateServerStatus(false);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Row(
              children: [
                Icon(Icons.timer_off, color: Colors.white),
                SizedBox(width: 10),
                Expanded(child: Text('تم إيقاف استقبال الطلبات تلقائياً بعد 8 ساعات من العمل')),
              ],
            ),
            backgroundColor: Colors.blue,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else {
      setState(() => _isOnline = savedStatus);
    }
  }

  Future<void> _handleToggle(bool value) async {
    setState(() => _isLoading = true);

    // 1. إرسال الطلب للسيرفر أولاً والانتظار (لا نغير أي شيء محلياً حتى نوافق)
    final res = await ApiService.toggleDriverOnline(widget.token, value);

    setState(() => _isLoading = false);

    // 2. فحص النتيجة: هل وافق السيرفر؟
    if (res['success'] == true) {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;

      // ✅ الموافقة تمت: نحدث الذاكرة المحلية ولون الزر
      await prefs.setBool('driver_is_online', value);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = value);

      // إظهار رسالة النجاح
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(value ? Icons.wifi : Icons.wifi_off, color: Colors.white, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text(value ? 'أنت متاح الآن لاستقبال الطلبات' : 'تم إيقاف استقبال الطلبات مؤقتاً')),
              ],
            ),
            backgroundColor: value ? Colors.green.shade700 : Colors.grey.shade700,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
        );
      }
    } else {
      // ❌ الرفض: السيرفر رفض التغيير (الزر سيعود لحالته السابقة تلقائياً)
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.error_outline, color: Colors.white, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text('❌ فشل تغيير الحالة: ${res['message'] ?? 'تأكد من الإنترنت'}')),
              ],
            ),
            backgroundColor: Colors.red.shade800,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
        );
      }
    }
  }
  Future<void> _updateServerStatus(bool status) async {
    try {
      await ApiService.toggleDriverOnline(widget.token, status);
    } catch (e) {
      print("❌ [API] toggleDriverOnline Error: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: _isOnline ? Colors.green.withOpacity(0.15) : Colors.grey.withOpacity(0.1),
            blurRadius: 15,
            offset: const Offset(0, 5),
          ),
        ],
        border: Border.all(
          color: _isOnline ? Colors.green.shade300 : Colors.grey.shade200,
          width: 1.5,
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _isOnline ? Colors.green.shade50 : Colors.grey.shade100,
                  shape: BoxShape.circle,
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(
                      _isOnline ? Icons.wifi : Icons.wifi_off,
                      color: _isOnline ? Colors.green : Colors.grey,
                      size: 26,
                    ),
                    if (_isOnline)
                      Positioned(
                        right: 0,
                        top: 0,
                        child: Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: Colors.green,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _isOnline ? 'أنت متصل الآن' : 'غير متاح',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                      color: _isOnline ? Colors.green.shade800 : Colors.grey.shade700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _isOnline ? 'تستقبل إشعارات الطلبات الجديدة' : 'لن تصلك طلبات حتى تعيد التشغيل',
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                  ),
                ],
              ),
            ],
          ),
          _isLoading
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
              : Switch(
            value: _isOnline,
            onChanged: _handleToggle,
            activeColor: Colors.white,
            activeTrackColor: Colors.green.shade600,
            inactiveThumbColor: Colors.white,
            inactiveTrackColor: Colors.grey.shade400,
          ),
        ],
      ),
    );
  }
}











// =============================================================================



// شاشة الطلبات المتاحة (محسّنة)
// =============================================================================

// =============================================================================
// شاشة الطلبات المتاحة (بدون تحديث تلقائي + تحديث يدوي محسّن)
// =============================================================================
// =============================================================================
// شاشة الطلبات المتاحة (خصم 1 نقطة فقط + إصلاح الوقت والتفاصيل)
// =============================================================================
// =============================================================================
// 🔥 إصلاح شاشة الطلبات المتاحة (بدون شاشة سوداء)
// =============================================================================
// =============================================================================
// شاشة الطلبات المتاحة (محسّنة)
// =============================================================================
// شاشة الطلبات المتاحة V3 (محسّنة + تشخيص مطبوع)

// =============================================================================
// شاشة الطلبات المتاحة V3 (مع إظهار ملاحظات الزبون بأسلوب عصري ملفت)
// =============================================================================
class DriverAvailableDeliveriesV3Screen extends StatefulWidget {
  final AuthResult authResult;
  final Function(Map<String, dynamic>) onDeliveryAccepted;
  final VoidCallback onRefresh;
  final int activeOrdersCount; // لمعرفة عدد الطلبات الحالية للمندوب

  const DriverAvailableDeliveriesV3Screen({
    super.key,
    required this.authResult,
    required this.onDeliveryAccepted,
    required this.onRefresh,
    this.activeOrdersCount = 0,
  });

  @override
  State<DriverAvailableDeliveriesV3Screen> createState() =>
      _DriverAvailableDeliveriesV3ScreenState();
}

class _DriverAvailableDeliveriesV3ScreenState extends State<DriverAvailableDeliveriesV3Screen> {
  List<dynamic> _ordersList = [];
  bool _isLoading = false;
  bool _isFirstLoad = true;
  Set<String> _newOrderIds = {};
  final Set<String> _alertedNotesOrders = <String>{};

  // 🔥 مجموعة لتتبع الطلبات التي تم فك قفلها حتى لا يتكرر الاهتزاز والشعار
  final Set<String> _unlockedOrderIds = {};

  final int _costInPoints = 1;
  bool _isProcessingOrder = false;

  Timer? _liveUiTimer;
  Timer? _healthTimer;
  Timer? _offerSyncTimer;
  bool _offerSyncInProgress = false;
  String _healthStatus = 'جاري فحص اتصال بيتي...';
  bool _healthIsReady = false;

  @override
  void initState() {
    super.initState();
    _loadDataSafe(isInitial: true);

    orderRefreshCounter.addListener(_handleNotification);
    BalanceManager.balanceNotifier.addListener(_onBalanceChange);

    // Countdown UI uses the server's current eligibility, not a local
    // 120-second unlock alarm derived from the order creation time.
    _liveUiTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
    _refreshDriverHealth();
    _healthTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _refreshDriverHealth();
    });
    // Missed-push fallback ONLY while this offers screen is mounted.
    // Keep 25-second server assignment unchanged; do not poll per second.
    _offerSyncTimer = Timer.periodic(const Duration(seconds: 6), (_) async {
      if (!mounted || _isProcessingOrder || _offerSyncInProgress) return;
      _offerSyncInProgress = true;
      try {
        await _loadDataSafe(isSilent: true);
      } finally {
        _offerSyncInProgress = false;
      }
    });
  }

  Future<void> _refreshDriverHealth() async {
    final res = await ApiService.getDriverConnectionHealth(widget.authResult.token);
    if (!mounted) return;
    final status = res['status'] is Map ? res['status'] as Map : <String, dynamic>{};
    final serverConnected = res['success'] == true;
    final ready = serverConnected && status['eligible_by_basic_dispatch_rules'] == true;
    String label;
    if (!serverConnected) {
      label = 'مشكلة في الاتصال بسيرفر بيتي';
    } else if (status['account_active'] != true) {
      label = 'حساب السائق غير مفعل';
    } else if (status['online'] != true) {
      label = 'السائق غير متصل حالياً';
    } else if (status['wallet_positive'] != true) {
      label = 'رصيد النقاط غير كافٍ';
    } else if (status['fcm_token_registered'] != true) {
      label = 'توكن إشعارات Firebase غير مسجل';
    } else if (status['busy'] == true) {
      label = 'السائق مشغول حالياً';
    } else if (status['batch_accept_allowed'] == false) {
      label = (status['batch_reason'] ?? 'استقبال الطلبات المزدوجة غير متاح حالياً').toString();
    } else {
      label = 'السيرفر متصل وأهلية الاستقبال الأساسية سليمة';
    }
    setState(() {
      _healthStatus = label;
      _healthIsReady = ready;
    });
  }

  void _onBalanceChange() {
    if (mounted && _isFirstLoad) setState(() => _isFirstLoad = false);
  }

  @override
  void dispose() {
    _liveUiTimer?.cancel();
    _healthTimer?.cancel();
    _offerSyncTimer?.cancel();
    orderRefreshCounter.removeListener(_handleNotification);
    BalanceManager.balanceNotifier.removeListener(_onBalanceChange);
    super.dispose();
  }

  // BEYTEI_BATCH_ACCEPT_V1: no locally invented 120-second lock.
  // The Laravel batch policy decides whether the current offer is eligible.
  // If rejected, the actual reason comes from the server API.
  int _getRemainingLockSeconds(String? dateStr) => 0;

  Future<void> _handleNotification() async {
    print("🔄 [Auto-Refresh] إشعار وصل! جاري تحديث التطبيق فوراً...");
    if (!mounted) return;

    setState(() {
      _isLoading = true;
    });

    // No artificial 1.2-second pause: refresh available offers immediately.
    if (mounted) {
      await _loadDataSafe(isSilent: true);
      Vibration.hasVibrator().then((hasVib) {
        if (hasVib == true) Vibration.vibrate(duration: 100);
      });
    }
  }

  Future<void> _loadDataSafe({bool isInitial = false, bool isSilent = false}) async {
    if (!mounted) return;
    if (isInitial) setState(() => _isFirstLoad = true);
    if (!isInitial && !isSilent) setState(() => _isLoading = true);

    try {
      final result = await ApiService.getAvailableDeliveriesOnly(widget.authResult.token);

      if (!mounted) return;

      if (result['success'] == true) {
        final dynamic ordersRaw = result['orders'];
        final List<dynamic> newOrders = (ordersRaw is List) ? ordersRaw : [];

        if (_ordersList.isNotEmpty && newOrders.isNotEmpty) {
          final currentIds = _ordersList.map((o) => o['id'].toString()).toSet();
          final incomingIds = newOrders.map((o) => o['id'].toString()).toSet();
          final newlyAdded = Set<String>.from(incomingIds.difference(currentIds));
          if (newlyAdded.isNotEmpty) _newOrderIds = newlyAdded;
        }

        newOrders.sort((a, b) {
          try {
            final dateA = DateTime.tryParse(a['date_created']?.toString() ?? '') ?? DateTime.now();
            final dateB = DateTime.tryParse(b['date_created']?.toString() ?? '') ?? DateTime.now();
            return dateB.compareTo(dateA);
          } catch (e) {
            return 0;
          }
        });

        setState(() {
          _ordersList = List.from(newOrders);
          _isLoading = false;
          _isFirstLoad = false;
        });

        // Highlight notes once per incoming order, including on first load.
        // No extra network request, popup spam, or change to dispatch timing.
        final unseen = newOrders.where((raw) => raw is Map &&
            BeyteiDeliveryItemDetailsV6.hasNotes(Map<String, dynamic>.from(raw)) &&
            !_alertedNotesOrders.contains(raw['id'].toString())).toList();
        if (unseen.isNotEmpty) {
          for (final raw in unseen) _alertedNotesOrders.add(raw['id'].toString());
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 5),
              backgroundColor: const Color(0xFFE65100),
              content: Row(children: [
                const Icon(Icons.warning_amber_rounded, color: Colors.white),
                const SizedBox(width: 8),
                Expanded(child: Text(unseen.length == 1
                    ? 'تنبيه: الطلب الجديد يحتوي على ملاحظات من الزبون'
                    : 'تنبيه: ${unseen.length} طلبات تحتوي على ملاحظات، راجعها قبل القبول',
                    style: const TextStyle(fontWeight: FontWeight.bold))),
              ]),
            ));
          });
        }

      } else {
        if (!isSilent && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result['message'] ?? 'فشل جلب الطلبات'), backgroundColor: Colors.red));
        }
        if (mounted && _ordersList.isEmpty) setState(() => _ordersList = []);
      }
    } catch (e) {
      if (!isSilent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('حدث خطأ: ${e.toString()}'), backgroundColor: Colors.red));
      }
    } finally {
      if (mounted) setState(() { _isLoading = false; _isFirstLoad = false; });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!BalanceManager.isInitialized) return const Center(child: CircularProgressIndicator());

    if (BalanceManager.current < _costInPoints) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.block, size: 60, color: Colors.red),
            const SizedBox(height: 20),
            const Text("رصيدك منتهي", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            Text("يتطلب $_costInPoints نقطة قبول الطلبات"),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => launchUrl(Uri.parse("https://wa.me/+9647854076931"), mode: LaunchMode.externalApplication),
              child: const Text("شحن الرصيد"),
            ),
          ],
        ),
      );
    }

    if (_isFirstLoad) return const Center(child: CircularProgressIndicator());

    if (_ordersList.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.inbox, size: 60, color: Colors.grey),
            const SizedBox(height: 15),
            const Text("لا توجد طلبات متاحة حالياً"),
            const SizedBox(height: 20),
            ElevatedButton.icon(onPressed: _loadDataSafe, icon: const Icon(Icons.refresh), label: const Text("تحديث")),
          ],
        ),
      );
    }

    return Column(
      children: [
        Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: _healthIsReady ? Colors.green.shade50 : Colors.orange.shade50,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(children: [
            Icon(_healthIsReady ? Icons.check_circle : Icons.wifi_off,
                color: _healthIsReady ? Colors.green : Colors.deepOrange, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text(_healthStatus,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold))),
            IconButton(
              tooltip: 'إعادة فحص الاتصال',
              onPressed: _refreshDriverHealth,
              icon: const Icon(Icons.refresh, size: 19),
            ),
          ]),
        ),
        if (widget.activeOrdersCount > 0 && widget.activeOrdersCount < 3)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: Colors.amber.shade100,
            child: Row(
              children: [
                const Icon(Icons.timer, color: Colors.orange),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    "تستطيع قبول ودمج طلبات إضافية بعد انتهاء وقت الانتظار الموضح على كل طلب!",
                    style: TextStyle(color: Colors.deepOrange, fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),

        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          color: Colors.grey[200],
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text("الطلبات المتاحة: ${_ordersList.length}", style: const TextStyle(fontWeight: FontWeight.bold)),
              if (_isLoading) const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
              else InkWell(onTap: _loadDataSafe, child: const Icon(Icons.refresh, size: 20)),
            ],
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () async => await _loadDataSafe(),
            child: ListView.builder(
              padding: const EdgeInsets.all(10),
              itemCount: _ordersList.length,
              itemBuilder: (context, index) => _buildOrderCard(_ordersList[index]),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOrderCard(Map<String, dynamic> order) {
    final id = order['id'].toString();
    final isNew = _newOrderIds.contains(id);
    final shopName = order['pickup_location_name']?.toString() ?? 'المتجر';
    final address = order['destination_address']?.toString() ?? 'العنوان';
    final deliveryFee = order['delivery_fee']?.toString() ?? '---';

    // 🔥 استخراج الملاحظات للتحقق منها
    final bool hasNotes = BeyteiDeliveryItemDetailsV6.hasNotes(order);

    // 🔥 حساب وقت فك القفل بشكل حي ومباشر
    int remainingSeconds = _getRemainingLockSeconds(order['date_created']);
    bool isUnlocked = remainingSeconds == 0;
    bool canAccept = isUnlocked && widget.activeOrdersCount < 3;

    // تحديد نص الزر
    String btnText = "قبول الطلب";
    if (widget.activeOrdersCount >= 3) {
      btnText = "الحد الأقصى";
    } else if (!isUnlocked) {
      final m = remainingSeconds ~/ 60;
      final s = remainingSeconds % 60;
      btnText = "انتظر $m:${s.toString().padLeft(2, '0')}";
    }

    return Card(
      elevation: isNew ? 8 : 2,
      shadowColor: isNew ? Colors.green.withOpacity(0.5) : Colors.black12,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: isNew ? const BorderSide(color: Colors.green, width: 2) : BorderSide.none),
      margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: Colors.indigo.shade50, borderRadius: BorderRadius.circular(12)),
                  child: const Icon(Icons.storefront, color: Colors.indigo, size: 28),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(shopName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                      const SizedBox(height: 4),
                      Row(children: [const Icon(Icons.access_time, size: 14, color: Colors.grey), const SizedBox(width: 4), Text(_calculateTimeAgo(order['date_created']), style: const TextStyle(fontSize: 12, color: Colors.blueGrey))]),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(color: Colors.green.shade50, borderRadius: BorderRadius.circular(20), border: Border.all(color: Colors.green.shade200)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.monetization_on, size: 16, color: Colors.green),
                      const SizedBox(width: 4),
                      Text(deliveryFee, style: TextStyle(fontWeight: FontWeight.bold, color: Colors.green.shade800, fontSize: 14)),
                    ],
                  ),
                ),
              ],
            ),
            const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Divider(height: 1)),
            if (widget.activeOrdersCount > 0)
              Row(
                children: [
                  const Icon(Icons.location_on, size: 18, color: Colors.redAccent),
                  const SizedBox(width: 8),
                  Expanded(child: Text(address, style: const TextStyle(fontSize: 14, color: Colors.black87), maxLines: 2)),
                ],
              ),

            // Visible before the driver opens details: actual customer remarks.
            if (hasNotes)
              BeyteiDeliveryItemDetailsV6.notesBanner(order,
                  compact: true, onTap: () => _showDetailsDialog(order, deliveryFee)),
            BeyteiDeliveryItemDetailsV6.choicesBanner(order),

            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  flex: 1,
                  child: OutlinedButton.icon(
                    onPressed: () => _showDetailsDialog(order, deliveryFee),
                    icon: const Icon(Icons.info_outline, size: 18),
                    label: const Text("التفاصيل", style: TextStyle(fontWeight: FontWeight.bold)),
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), foregroundColor: Colors.indigo, side: const BorderSide(color: Colors.indigo)),
                  ),
                ),
                const SizedBox(width: 12),

                // 🔥 الزر المتحدث تلقائياً
                Expanded(
                  flex: 2,
                  child: ElevatedButton.icon(
                    icon: Icon(canAccept ? Icons.check_circle_outline : Icons.lock_clock, size: 20),
                    label: Text(
                        btnText,
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: canAccept ? Colors.indigo : Colors.grey.shade400,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      elevation: canAccept ? 2 : 0,
                    ),
                    onPressed: (_isProcessingOrder || !canAccept || BalanceManager.current < _costInPoints)
                        ? null
                        : () => _acceptDeliveryWithNotesWarning(order),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _formatFractionWeight(String qtyStr) {
    double? qty = double.tryParse(qtyStr);
    if (qty == null) return qtyStr;

    if (qty == 0.25) return "ربع كيلو";
    if (qty == 0.5) return "نصف كيلو";
    if (qty == 0.75) return "كيلو إلا ربع";
    if (qty == 1.25) return "كيلو وربع";
    if (qty == 1.5) return "كيلو ونصف";
    if (qty == 1.75) return "كيلو و 750 غرام";
    if (qty == 2.25) return "كيلوين وربع";
    if (qty == 2.5) return "كيلوين ونصف";

    return "$qty كيلو";
  }

  void _showDetailsDialog(Map<String, dynamic> order, String priceStr) {
    final String orderId = order['id']?.toString() ?? '...';
    final String sourceType = order['source_type']?.toString() ?? 'restaurant';

    // 🔥 استخراج الملاحظات بأمان
    final bool hasNotes = BeyteiDeliveryItemDetailsV6.hasNotes(order);

    final List<dynamic> items = BeyteiDeliveryItemDetailsV6.orderItems(order);

    final double deliveryFee = double.tryParse(order['delivery_fee']?.toString() ?? '0') ?? 0;
    final double orderTotal = double.tryParse(order['order_total']?.toString() ?? '0') ?? 0;
    final double totalToCollect = double.tryParse(order['total_to_collect']?.toString() ?? '0') ?? 0;

    // BEYTEI_V48_1_DRIVER_FINANCIAL_BREAKDOWN — عرض فقط، دون حساب نسب الخصم.
    double v48PendingMoney(String key) =>
        double.tryParse(order[key]?.toString() ?? '0') ?? 0;
    final bool isV48Pending =
        (int.tryParse(order['v47_promotion_campaign_id']?.toString() ?? '') ?? 0) > 0 &&
            order['v47_restaurant_payable_iqd'] != null &&
            order['v47_customer_total_iqd'] != null;
    final double pendingFoodGross = v48PendingMoney('v47_original_food_iqd');
    final double pendingRestaurantDiscount = v48PendingMoney('v47_merchant_food_discount_iqd');
    final double pendingRestaurantDelivery = v48PendingMoney('v47_merchant_delivery_subsidy_iqd');
    final double pendingPlatformDelivery = v48PendingMoney('v47_platform_delivery_subsidy_iqd');
    final double pendingRestaurantPayable = v48PendingMoney('v47_restaurant_payable_iqd');
    final double pendingPlatformCredit = v48PendingMoney('discount_amount');
    final double pendingCustomerPayable = v48PendingMoney('v47_customer_total_iqd');


    double finalItemsPrice = orderTotal > 0 ? orderTotal : (totalToCollect > deliveryFee ? totalToCollect - deliveryFee : 0);
    double finalGrandTotal = totalToCollect > 0 ? totalToCollect : (finalItemsPrice + deliveryFee);

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          maxChildSize: 0.92,
          builder: (_, controller) => Container(
            padding: const EdgeInsets.all(24),
            child: ListView(
              controller: controller,
              children: [
                Center(child: Container(width: 50, height: 5, margin: const EdgeInsets.only(bottom: 20), decoration: BoxDecoration(color: Colors.grey[300], borderRadius: BorderRadius.circular(10)))),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text("تفاصيل الطلب #$orderId", style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.black87)),
                    Row(
                      children: [
                        Text(sourceType == 'market' ? "مسواك" : "مطعم", style: TextStyle(color: Colors.grey[700], fontWeight: FontWeight.bold, fontSize: 16)),
                        const SizedBox(width: 6),
                        Icon(sourceType == 'market' ? Icons.shopping_cart : Icons.fastfood, color: Colors.orange, size: 22),
                      ],
                    ),
                  ],
                ),
                const Divider(height: 25, color: Colors.black12),

                if (hasNotes)
                  BeyteiDeliveryItemDetailsV6.notesBanner(order),

                if (items.isNotEmpty)
                  ...items.map((item) => BeyteiDeliveryItemDetailsV6.itemTile(item,
                      isMarket: sourceType == 'market')).toList()
                else
                  Center(child: Padding(padding: const EdgeInsets.all(20.0), child: Text(order['items_description'] ?? "لا توجد تفاصيل للمنتجات", style: const TextStyle(fontSize: 16, height: 1.5), textAlign: TextAlign.center))),

                const Divider(height: 30, color: Colors.black12),

                _summaryRow(isV48Pending ? "قيمة الوجبات الأصلية:" : "سعر الطلب:",
                    isV48Pending ? pendingFoodGross : finalItemsPrice),
                if (isV48Pending) ...[
                  _summaryRow("خصم المطعم:", pendingRestaurantDiscount),
                  if (pendingRestaurantDelivery > 0)
                    _summaryRow("مساهمة المطعم في التوصيل:", pendingRestaurantDelivery),
                  _summaryRow("المطلوب دفعه للمطعم:", pendingRestaurantPayable, isBold: true),
                  _summaryRow("خصم بيتي للمحفظة:", pendingPlatformCredit),
                  if (pendingPlatformDelivery > 0)
                    _summaryRow("من تعويض بيتي للتوصيل:", pendingPlatformDelivery),
                ],
                const SizedBox(height: 12),
                _summaryRow("سعر التوصيل:", deliveryFee),
                const Padding(padding: EdgeInsets.symmetric(vertical: 15), child: Divider(color: Colors.black12)),
                _summaryRow(isV48Pending ? "المطلوب من الزبون:" : "الإجمالي الكلي:",
                    isV48Pending ? pendingCustomerPayable : finalGrandTotal,
                    isBold: true, color: Colors.green.shade700, size: 18),

                const SizedBox(height: 30),
                SizedBox(
                    width: double.infinity, height: 55,
                    child: ElevatedButton(
                        onPressed: () => Navigator.pop(ctx),
                        style: ElevatedButton.styleFrom(backgroundColor: Colors.grey[100], foregroundColor: Colors.black87, elevation: 0, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
                        child: const Text("إغلاق", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))
                    )
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _summaryRow(String label, double amount, {bool isBold = false, Color? color, double size = 16}) {
    return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: size, fontWeight: isBold ? FontWeight.bold : FontWeight.w500, color: Colors.black87)),
          Text("${NumberFormat('#,###').format(amount)} د.ع", style: TextStyle(fontSize: size, fontWeight: FontWeight.bold, color: color ?? Colors.black87)),
        ]
    );
  }

  Future<void> _acceptDeliveryWithNotesWarning(Map<String, dynamic> order) async {
    if (_isProcessingOrder) return;
    final notes = BeyteiDeliveryItemDetailsV6.orderNotes(order);
    if (notes.isNotEmpty) {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Row(children: [
            Icon(Icons.warning_amber_rounded, color: Color(0xFFE65100)),
            SizedBox(width: 6),
            Expanded(child: Text('انتبه لملاحظات الزبون')),
          ]),
          content: SingleChildScrollView(child: Text(notes.join('\n\n'),
              style: const TextStyle(fontSize: 15, height: 1.6))),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('رجوع')),
            ElevatedButton(onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('قرأت الملاحظات — قبول الطلب')),
          ],
        ),
      );
      if (!mounted || approved != true) return;
    }
    if (!_ordersList.any((item) => item['id'].toString() == order['id'].toString())) return;
    await _acceptDelivery(order['id'].toString());
  }

  Future<void> _acceptDelivery(String id) async {
    if (_isProcessingOrder) return;
    if (BalanceManager.current < _costInPoints) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('⚠️ رصيدك غير كافٍ'), backgroundColor: Colors.red));
      return;
    }

    // BEYTEI_FAST_ACCEPT_V1: wallet is authoritative on Laravel; no local
    // optimistic debit/refund when a network timeout has an unknown result.
    setState(() => _isProcessingOrder = true);
    try {
      final res = await ApiService.acceptDeliveryV3(
          widget.authResult.token, id, fee: _costInPoints);

      Map<String, dynamic>? acceptedOrder;
      if (res['success'] == true && res['delivery_order'] is Map) {
        acceptedOrder = Map<String, dynamic>.from(res['delivery_order']);
      } else if (res['code'] == 'NETWORK_UNCERTAIN') {
        // A lost HTTP response does not mean that Laravel rejected the order.
        final active = await ApiService.getMyActiveDeliveriesList(widget.authResult.token);
        for (final raw in active) {
          if (raw is Map && raw['id']?.toString() == id) {
            acceptedOrder = Map<String, dynamic>.from(raw);
            break;
          }
        }
        if (acceptedOrder == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('تعذر تأكيد القبول بسبب الاتصال. حدّث الطلبات النشطة قبل المحاولة مجدداً.'),
                backgroundColor: Colors.orange),
            );
            await _loadDataSafe(isSilent: true);
          }
          return;
        }
      }

      if (acceptedOrder != null) {
        final acceptedSnapshot = _ordersList.any((o) => o['id'].toString() == id)
            ? Map<String, dynamic>.from(
                _ordersList.firstWhere((o) => o['id'].toString() == id))
            : <String, dynamic>{};
        if (!mounted) return;
        setState(() {
          _ordersList.removeWhere((o) => o['id'].toString() == id);
          _newOrderIds.remove(id);
        });
        final newBalance = res['current_balance'];
        if (newBalance is num) BalanceManager.setCurrent(newBalance.toInt());
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('✅ تم قبول الطلب بنجاح'),
              backgroundColor: Colors.green));
        widget.onDeliveryAccepted(
          BeyteiDeliveryItemDetailsV6.preserveDetails(
            acceptedOrder, acceptedSnapshot));
        return;
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text((res['message'] ?? 'تعذر قبول الطلب').toString()),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 4),
        ));
        await _loadDataSafe(isSilent: true);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر التأكد من القبول. يرجى تحديث الطلبات النشطة.'),
              backgroundColor: Colors.orange));
      }
    } finally {
      if (mounted) setState(() => _isProcessingOrder = false);
    }
  }

  String _calculateTimeAgo(String? dateStr) {
    if (dateStr == null || dateStr.isEmpty) return "الآن";
    try {
      final date = DateTime.tryParse(dateStr);
      if (date == null) return "غير محدد";
      final diff = DateTime.now().difference(date);
      if (diff.inMinutes < 1) return "الآن";
      if (diff.inMinutes < 60) return "منذ ${diff.inMinutes} دقيقة";
      if (diff.inHours < 24) return "منذ ${diff.inHours} ساعة";
      return "${date.day}/${date.month} ${date.hour}:${date.minute}";
    } catch (_) {
      return "وقت غير صالح";
    }
  }
}
class DriverCurrentDeliveryScreen extends StatefulWidget {
  final Map<String, dynamic> initialDelivery;
  final AuthResult authResult;
  final VoidCallback onDeliveryFinished;
  final VoidCallback onDataChanged;

  const DriverCurrentDeliveryScreen({
    super.key,
    required this.initialDelivery,
    required this.authResult,
    required this.onDeliveryFinished,
    required this.onDataChanged,
  });

  @override
  State<DriverCurrentDeliveryScreen> createState() => _DriverCurrentDeliveryScreenState();
}

class _DriverCurrentDeliveryScreenState extends State<DriverCurrentDeliveryScreen> {
  late Map<String, dynamic> _currentDelivery;
  bool _isLoading = false;
  bool _isSendingNotice = false;
  StreamSubscription<geolocator.Position>? _positionStream;
  String _distanceToTargetString = "جاري الحساب...";
  int _callAttempts = 0;
  bool _canShowNumber = false;

  // 🆕 متغيرات نظام دليل المطاعم
  List<Map<String, dynamic>> _restaurantsDirectory = [];
  bool _isLoadingDirectory = false;
  String? _lastDirectoryUpdate;

  // 🆕 مؤقت التحويل (4 دقائق)
  Timer? _transferTimer;
  int _secondsUntilTransfer = 0;
  bool _canTransfer = false;

  @override
  void initState() {
    super.initState();
    _currentDelivery = widget.initialDelivery;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startLiveTracking();
      _debugCoordinates();
      if (mounted && BeyteiDeliveryItemDetailsV6.hasNotes(_currentDelivery)) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
          content: Row(children: [
            Icon(Icons.warning_amber_rounded, color: Colors.white),
            SizedBox(width: 10),
            Expanded(child: Text('تنبيه: هذا الطلب يحتوي على ملاحظات مهمة من الزبون')),
          ]),
          duration: Duration(seconds: 5),
          backgroundColor: Color(0xFFE65100),
          behavior: SnackBarBehavior.floating,
        ));
      }
    });
    Future.delayed(const Duration(minutes: 2), () {
      if (mounted) setState(() => _canShowNumber = true);
    });

    // 🆕 تحميل دليل المطاعم وبدء مؤقت التحويل
    _loadRestaurantsDirectory();
    _startTransferTimer();
  }

  // 🆕 دالة تحميل دليل المطاعم من السيرفر
  Future<void> _loadRestaurantsDirectory({bool showLoading = false}) async {
    if (showLoading) setState(() => _isLoadingDirectory = true);

    try {
      final result = await ApiService.getRestaurantsDirectory(widget.authResult.token);

      if (result['success'] == true && result['directory'] != null) {
        if (mounted) {
          setState(() {
            _restaurantsDirectory = List<Map<String, dynamic>>.from(result['directory']);
            _lastDirectoryUpdate = result['server_time']?.toString() ?? DateTime.now().toIso8601String();
            _isLoadingDirectory = false;
          });

          final stats = result['stats'] ?? {};
          print("✅ [Directory] تم تحميل ${stats['total_restaurants'] ?? _restaurantsDirectory.length} مطعم");
          print("   📊 باركود: ${stats['with_barcode'] ?? 0} | هاتف: ${stats['with_phone'] ?? 0}");

          if (showLoading) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('✅ تم تحديث الدليل: ${_restaurantsDirectory.length} مطعم'),
                backgroundColor: Colors.green,
                duration: const Duration(seconds: 2),
              ),
            );
          }
        }
      } else {
        if (mounted) {
          setState(() => _isLoadingDirectory = false);
          if (showLoading) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('❌ ${result['message'] ?? 'فشل تحديث الدليل'}'),
                backgroundColor: Colors.red,
              ),
            );
          }
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoadingDirectory = false);
        if (showLoading) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red),
          );
        }
      }
    }
  }

  // 🆕 دالة المطابقة المحلية - تبحث عن المطعم في الدليل
  Map<String, dynamic>? _findRestaurantInDirectory(String restaurantName) {
    if (_restaurantsDirectory.isEmpty || restaurantName.isEmpty) return null;

    final normalizedName = restaurantName.trim().toLowerCase();

    for (var rest in _restaurantsDirectory) {
      final restName = (rest['name']?.toString() ?? '').trim().toLowerCase();
      if (restName == normalizedName) {
        return rest;
      }
    }

    for (var rest in _restaurantsDirectory) {
      final restName = (rest['name']?.toString() ?? '').trim().toLowerCase();
      if (restName.contains(normalizedName) || normalizedName.contains(restName)) {
        return rest;
      }
    }

    return null;
  }

  // 🆕 دالة بدء مؤقت التحويل الذكي (مربوط بـ SharedPreferences)
  Future<void> _startTransferTimer() async {
    final String orderId = _currentDelivery['id'].toString();
    final prefs = await SharedPreferences.getInstance();
    final String key = 'transfer_timer_end_$orderId';

    int? endTimeMs = prefs.getInt(key);
    final int nowMs = DateTime.now().millisecondsSinceEpoch;

    if (endTimeMs == null) {
      endTimeMs = nowMs + (240 * 1000); // 4 دقائق = 240 ثانية
      await prefs.setInt(key, endTimeMs);
    }

    void updateState() {
      final int currentNow = DateTime.now().millisecondsSinceEpoch;
      final int diffSeconds = (endTimeMs! - currentNow) ~/ 1000;

      if (mounted) {
        setState(() {
          if (diffSeconds <= 0) {
            _secondsUntilTransfer = 0;
            _canTransfer = true;
          } else {
            _secondsUntilTransfer = diffSeconds;
            _canTransfer = false;
          }
        });
      }
    }

    updateState();
    _transferTimer?.cancel();
    if (!_canTransfer) {
      _transferTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        updateState();
        if (_secondsUntilTransfer <= 0) {
          timer.cancel();
        }
      });
    }
  }

  @override
  void dispose() {
    _positionStream?.cancel();
    _transferTimer?.cancel();
    super.dispose();
  }

  // ========================================================================
  // 🔥 عرض تفاصيل الطلب مع الملاحظات
  // ========================================================================
  void _showOrderDetailsDialog() {
    final String orderId = _currentDelivery['id']?.toString() ?? '...';
    final String sourceType = _currentDelivery['source_type']?.toString() ?? 'restaurant';

    // 🔥 قراءة ملاحظات الزبون بأمان
    final bool hasNotes = BeyteiDeliveryItemDetailsV6.hasNotes(_currentDelivery);

    final List<dynamic> items = BeyteiDeliveryItemDetailsV6.orderItems(_currentDelivery);

    final double orderTotal = double.tryParse(_currentDelivery['order_total']?.toString() ?? '0') ?? 0;
    final double deliveryFee = double.tryParse(_currentDelivery['delivery_fee']?.toString() ?? '0') ?? 0;
    final double totalToCollect = double.tryParse(_currentDelivery['total_to_collect']?.toString() ?? '0') ?? 0;
    final double discountAmount = double.tryParse(_currentDelivery['discount_amount']?.toString() ?? '0') ?? 0;
    final double finalOrderTotal = double.tryParse(_currentDelivery['final_order_total']?.toString() ?? '0') ?? 0;

    // V48.1 — إظهار مبالغ WordPress الموثقة والمخزنة في Laravel كما هي.
    double v48ActiveMoney(String key) =>
        double.tryParse(_currentDelivery[key]?.toString() ?? '0') ?? 0;
    final bool isV48Active =
        (int.tryParse(_currentDelivery['v47_promotion_campaign_id']?.toString() ?? '') ?? 0) > 0 &&
            _currentDelivery['v47_restaurant_payable_iqd'] != null &&
            _currentDelivery['v47_customer_total_iqd'] != null;
    final double activeFoodGross = v48ActiveMoney('v47_original_food_iqd');
    final double activeRestaurantDiscount = v48ActiveMoney('v47_merchant_food_discount_iqd');
    final double activeRestaurantDelivery = v48ActiveMoney('v47_merchant_delivery_subsidy_iqd');
    final double activePlatformDelivery = v48ActiveMoney('v47_platform_delivery_subsidy_iqd');
    final double activeRestaurantPayable = v48ActiveMoney('v47_restaurant_payable_iqd');
    final double activeCustomerPayable = v48ActiveMoney('v47_customer_total_iqd');


    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          maxChildSize: 0.92,
          builder: (_, controller) => Container(
            padding: const EdgeInsets.all(20),
            child: ListView(
              controller: controller,
              children: [
                Center(
                    child: Container(
                        width: 50, height: 5,
                        margin: const EdgeInsets.only(bottom: 15),
                        decoration: BoxDecoration(color: Colors.grey[300], borderRadius: BorderRadius.circular(10))
                    )
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text("تفاصيل الطلب #$orderId", style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                    Row(
                      children: [
                        Icon(sourceType == 'market' ? Icons.shopping_cart : Icons.fastfood, color: Colors.orange, size: 20),
                        const SizedBox(width: 5),
                        Text(sourceType == 'market' ? "مسواك" : "مطعم", style: TextStyle(color: Colors.grey[700], fontWeight: FontWeight.bold, fontSize: 16)),
                      ],
                    ),
                  ],
                ),
                const Divider(height: 25),

                if (hasNotes)
                  BeyteiDeliveryItemDetailsV6.notesBanner(_currentDelivery),

                if (items.isNotEmpty)
                  ...items.map((item) => BeyteiDeliveryItemDetailsV6.itemTile(item,
                      isMarket: sourceType == 'market')).toList()
                else
                  Center(
                      child: Padding(
                        padding: const EdgeInsets.all(10.0),
                        child: Text(
                          _currentDelivery['items_description'] ?? "لا توجد تفاصيل للمنتجات",
                          style: const TextStyle(fontSize: 16, height: 1.5),
                          textAlign: TextAlign.center,
                        ),
                      )
                  ),
                const Divider(height: 30),
                if (isV48Active) ...[
                  _buildSummaryRow("قيمة الوجبات الأصلية:", activeFoodGross),
                  const SizedBox(height: 8),
                  _buildSummaryRow("خصم المطعم:", activeRestaurantDiscount,
                      color: Colors.orange.shade700),
                  if (activeRestaurantDelivery > 0) ...[
                    const SizedBox(height: 8),
                    _buildSummaryRow("مساهمة المطعم في التوصيل:", activeRestaurantDelivery,
                        color: Colors.orange.shade700),
                  ],
                  const SizedBox(height: 8),
                  _buildSummaryRow("المطلوب دفعه للمطعم:", activeRestaurantPayable,
                      isBold: true, color: Colors.black87),
                ] else
                  _buildSummaryRow("سعر الطلبات الأصلي (يُدفع للمطعم):", orderTotal),
                if (isV48Active || discountAmount > 0) ...[
                  const SizedBox(height: 8),
                  _buildSummaryRow(isV48Active ? "خصم بيتي (تعويض محفظتك):" : "قيمة الخصم (ستُضاف لمحفظتك):",
                      discountAmount, color: Colors.red.shade700),
                  if (isV48Active && activePlatformDelivery > 0) ...[
                    const SizedBox(height: 8),
                    _buildSummaryRow("من تعويض بيتي للتوصيل:", activePlatformDelivery,
                        color: Colors.red.shade700),
                  ],
                  const SizedBox(height: 8),
                  if (!isV48Active)
                    _buildSummaryRow("سعر الطلبات بعد الخصم:", finalOrderTotal, isBold: true),
                ],
                const SizedBox(height: 12),
                _buildSummaryRow("أجرة التوصيل:", deliveryFee),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 15),
                  child: Divider(),
                ),
                _buildSummaryRow("المطلوب من الزبون الكلي:",
                    isV48Active ? activeCustomerPayable : totalToCollect,
                    isBold: true, color: Colors.green.shade700, size: 18),
                const SizedBox(height: 10),
                Text("هذا هو المبلغ الذي يجب أن تستلمه من الزبون بالكامل.", style: TextStyle(fontSize: 12, color: Colors.grey.shade600), textAlign: TextAlign.center),
                const SizedBox(height: 30),
                SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                        onPressed: () => Navigator.pop(ctx),
                        style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.grey[100],
                            foregroundColor: Colors.black87,
                            elevation: 0,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))
                        ),
                        child: const Text("إغلاق", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))
                    )
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSummaryRow(String label, double amount, {bool isBold = false, Color? color, double size = 16}) {
    return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: size, fontWeight: isBold ? FontWeight.bold : FontWeight.w500)),
          Text("${NumberFormat('#,###').format(amount)} د.ع", style: TextStyle(fontSize: size, fontWeight: FontWeight.bold, color: color ?? Colors.black87)),
        ]
    );
  }

  double? _safeParseDouble(dynamic value) {
    if (value == null) return null;
    if (value is double) {
      return (value == 0.0) ? null : value;
    }
    if (value is int) {
      return (value == 0) ? null : value.toDouble();
    }
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty || trimmed.toLowerCase() == "null" || trimmed == "0" || trimmed == "0.0") {
        return null;
      }
      final parsed = double.tryParse(trimmed);
      return (parsed != null && parsed != 0.0) ? parsed : null;
    }
    return null;
  }

  LatLng? _getPickupPoint() {
    final lat = _safeParseDouble(_currentDelivery['pickup_lat']);
    final lng = _safeParseDouble(_currentDelivery['pickup_lng']);
    if (lat != null && lng != null && lat.abs() > 0.001 && lng.abs() > 0.001) {
      return LatLng(lat, lng);
    }
    return null;
  }

  LatLng? _getDestinationPoint() {
    final lat = _safeParseDouble(_currentDelivery['destination_lat']);
    final lng = _safeParseDouble(_currentDelivery['destination_lng']);
    if (lat != null && lng != null && lat.abs() > 0.001 && lng.abs() > 0.001) {
      return LatLng(lat, lng);
    }
    return null;
  }

  LatLng? _getTargetPoint() {
    final status = _currentDelivery['order_status'];
    if (status == 'accepted' || status == 'at_store') {
      return _getPickupPoint();
    } else if (status == 'picked_up') {
      return _getDestinationPoint();
    }
    return null;
  }

  void _debugCoordinates() {
    print("🔍 === بدء تشخيص الإحداثيات ===");
    final pickupParsed = _getPickupPoint();
    print("📍 المطعم: ${pickupParsed?.toString() ?? 'NULL'}");
    final destParsed = _getDestinationPoint();
    print("🎯 الزبون: ${destParsed?.toString() ?? 'NULL'}");
    print("🔍 === نهاية التشخيص ===");
  }

  Future<void> _startLiveTracking() async {
    final hasPermission = await PermissionService.handleLocationPermission(context);
    if (!hasPermission) return;

    const locationSettings = geolocator.LocationSettings(
      accuracy: geolocator.LocationAccuracy.high,
      distanceFilter: 20,
    );

    _positionStream = geolocator.Geolocator.getPositionStream(
        locationSettings: locationSettings
    ).listen((geolocator.Position pos) {
      if (!mounted) return;
      final newLoc = LatLng(pos.latitude, pos.longitude);
      final target = _getTargetPoint();
      String distString = "...";

      if (target != null) {
        final distMeters = geolocator.Geolocator.distanceBetween(
          newLoc.latitude,
          newLoc.longitude,
          target.latitude,
          target.longitude,
        );
        distString = distMeters < 1000
            ? "${distMeters.round()} متر"
            : "${(distMeters / 1000).toStringAsFixed(1)} كم";
      } else {
        distString = "العنوان نصي";
      }

      setState(() => _distanceToTargetString = distString);

      ApiService.updateDriverLocation(
        widget.authResult.token,
        newLoc.latitude,
        newLoc.longitude,
      );
    });
  }

  Future<void> _updateStatus(String newStatus, {String? reason}) async {
    print("🔍 [DEBUG] ==========================================");
    print("🔍 [DEBUG] محاولة تحديث الحالة إلى: $newStatus");
    print("🔍 [DEBUG] Order ID المرسل: ${_currentDelivery['id']}");
    print("🔍 [DEBUG] ==========================================");

    setState(() => _isLoading = true);
    try {
      final response = await ApiService.updateDeliveryStatus(
        widget.authResult.token,
        _currentDelivery['id'].toString(),
        newStatus,
      );

      final data = json.decode(response.body);

      if (mounted && response.statusCode == 200 && data['success'] == true) {
        print("✅ [DEBUG] نجاح! تم تحديث الحالة بنجاح.");
        if (newStatus == 'delivered' || newStatus == 'cancelled') {
          widget.onDeliveryFinished();
        } else {
          if (data['delivery_order'] != null) {
            setState(() => _currentDelivery = BeyteiDeliveryItemDetailsV6.preserveDetails(
                data['delivery_order'], _currentDelivery));
          }
          widget.onDataChanged();
        }
      } else {
        throw Exception(data['message'] ?? 'فشل التحديث من السيرفر');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("خطأ: ${e.toString()}"), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // Beytei Waze fix V5.3.1: launch directly; Android package visibility can
  // make canLaunchUrl return false even when Waze is installed.
  // Beytei navigation V5.3.2: explicit Android package intent.
  // This prevents browser/app-choice handlers from hijacking a Waze click.
  // Do not use canLaunchUrl/canResolveActivity to infer installation.
  Future<bool> _tryNativeNavigation(String url, String appPackage) async {
    if (!Platform.isAndroid) return false;
    try {
      await AndroidIntent(
        action: 'action_view',
        data: url,
        package: appPackage,
      ).launch();
      return true;
    } catch (error) {
      debugPrint('BEYTEI_NAV: $appPackage launch failed: $error');
      return false;
    }
  }

  Future<bool> _tryWebNavigation(Uri uri) async {
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (error) {
      debugPrint('BEYTEI_NAV: web fallback failed: $error');
      return false;
    }
  }

  Future<void> _openNavigation({
    double? latitude,
    double? longitude,
    String? address,
  }) async {
    final validCoords = latitude != null &&
        longitude != null &&
        latitude.isFinite &&
        longitude.isFinite &&
        latitude >= -90 && latitude <= 90 &&
        longitude >= -180 && longitude <= 180 &&
        (latitude != 0 || longitude != 0);
    final cleanAddress = (address ?? '').trim();

    if (!validCoords && cleanAddress.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('لا تتوفر إحداثيات أو عنوان صالح لفتح الخريطة'),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return;
    }

    final coords = validCoords
        ? '${latitude!.toStringAsFixed(6)},${longitude!.toStringAsFixed(6)}'
        : null;
    final destination = coords ?? cleanAddress;

    if (Platform.isAndroid) {
      // Target the installed Waze package itself. No "is installed" guessing.
      final wazeDeepLink = coords != null
          ? 'waze://?ll=$coords&navigate=yes'
          : 'waze://?q=${Uri.encodeQueryComponent(cleanAddress)}&navigate=yes';
      if (await _tryNativeNavigation(wazeDeepLink, 'com.waze')) return;

      // If Waze cannot handle the request, open Google Maps directly.
      final googleDeepLink =
          'google.navigation:q=${Uri.encodeQueryComponent(destination)}&mode=d';
      if (await _tryNativeNavigation(
        googleDeepLink,
        'com.google.android.apps.maps',
      )) return;
    }

    // Cross-platform fallbacks, used on iOS or when neither Android app opens.
    final wazeUniversalLink = Uri.https(
      'waze.com',
      '/ul',
      coords != null
          ? <String, String>{'ll': coords, 'navigate': 'yes'}
          : <String, String>{'q': cleanAddress, 'navigate': 'yes'},
    );
    if (await _tryWebNavigation(wazeUniversalLink)) return;

    final googleMapsLink = Uri.https(
      'www.google.com',
      '/maps/dir/',
      <String, String>{
        'api': '1',
        'destination': destination,
        'travelmode': 'driving',
      },
    );
    if (await _tryWebNavigation(googleMapsLink)) return;

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'تعذر فتح الخرائط. تحقق من إعدادات فتح التطبيقات أو جرّب خرائط Google.',
          ),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _launchWazeWithCoords(double lat, double lng) async {
    await _openNavigation(latitude: lat, longitude: lng);
  }

  Future<void> _launchWazeWithAddress(String address) async {
    await _openNavigation(address: address);
  }

  Future<void> _launchRestaurantMap() async {
    final pickup = _getPickupPoint();
    if (pickup != null) {
      await _launchWazeWithCoords(pickup.latitude, pickup.longitude);
    } else {
      final pickupName = _currentDelivery['pickup_location_name'] ?? '';
      if (pickupName.isNotEmpty && pickupName != 'غير محدد') {
        await _launchWazeWithAddress(pickupName);
      } else {
        _showMapError("المطعم");
      }
    }
  }

  Future<void> _launchCustomerMap() async {
    final destination = _getDestinationPoint();
    if (destination != null) {
      await _launchWazeWithCoords(destination.latitude, destination.longitude);
    } else {
      final destAddress = _currentDelivery['destination_address'] ?? '';
      if (destAddress.isNotEmpty && destAddress != 'غير معروف') {
        await _launchWazeWithAddress(destAddress);
      } else {
        _showMapError("الزبون");
      }
    }
  }

  Future<void> _launchWaze() async {
    final target = _getTargetPoint();
    if (target != null) {
      await _launchWazeWithCoords(target.latitude, target.longitude);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("❌ الإحداثيات غير متوفرة - الحالة: ${_currentDelivery['order_status']}"),
            backgroundColor: Colors.orange,
          ),
        );
      }
    }
  }

  void _showMapError(String target) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text("❌ تعذر إيجاد إحداثيات أو عنوان واضح لـ $target"),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _callCustomer() async {
    final phone = _currentDelivery['end_customer_phone'] ?? _currentDelivery['customer_phone'];
    if (phone == null || phone.toString().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("رقم الهاتف غير متوفر")));
      return;
    }
    setState(() => _callAttempts++);
    final Uri launchUri = Uri(scheme: 'tel', path: phone);
    if (await canLaunchUrl(launchUri)) {
      await launchUrl(launchUri);
    }
    if (_callAttempts >= 3) {
      setState(() => _canShowNumber = true);
    }
  }

  Future<void> _callRestaurant() async {
    final restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? '';
    final restaurantData = _findRestaurantInDirectory(restaurantName);
    final phone = restaurantData?['phone']?.toString() ?? '';

    if (phone.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("❌ رقم هاتف المطعم غير متوفر في الدليل"), backgroundColor: Colors.orange),
      );
      return;
    }

    final Uri launchUri = Uri(scheme: 'tel', path: phone);
    if (await canLaunchUrl(launchUri)) {
      await launchUrl(launchUri);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("❌ لا يمكن الاتصال بهذا الرقم"), backgroundColor: Colors.red),
        );
      }
    }
  }

  Future<void> _startInternalCall() async {
    if (_isLoading) return;

    setState(() => _isLoading = true);

    try {
      final String orderId = _currentDelivery['source_order_id']?.toString() ?? _currentDelivery['id'].toString();
      final String driverName = widget.authResult.displayName ?? 'سائق بيتي';
      final String driverPhone = widget.authResult.userId?.toString() ?? '';
      final String sourceType = _currentDelivery['source_type']?.toString() ?? 'restaurant';
      final String customerPhone = _currentDelivery['end_customer_phone']?.toString() ?? _currentDelivery['customer_phone']?.toString() ?? '';

      final String callUrl = 'https://re.beytei.com/wp-json/beytei-calls/v1/start';

      final response = await http.post(
        Uri.parse(callUrl),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: json.encode({
          'secret_key': 'BEYTEI_SECURE_2025',
          'order_id': orderId,
          'caller_type': 'driver',
          'caller_name': driverName.startsWith('مندوب منصة بيتي')
              ? driverName
              : 'مندوب منصة بيتي - $driverName',
          'caller_phone': driverPhone,
        }),
      ).timeout(const Duration(seconds: 15));

      if (!mounted) return;

      if (response.statusCode == 200) {
        final data = json.decode(response.body);

        if (data['success'] == true || data['success'] == 'true') {
          final String roomName = data['room_name']?.toString() ?? '';
          final String livekitUrl = data['livekit_url']?.toString() ?? 'wss://call.beytei.com';
          final String token = data['token']?.toString() ?? '';

          if (roomName.isEmpty || token.isEmpty) {
            _showError('فشل بدء المكالمة: بيانات المكالمة غير مكتملة من السيرفر.');
            return;
          }

          if (mounted) {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => DriverCallPage(
                  roomName: roomName,
                  livekitUrl: livekitUrl,
                  token: token,
                  customerName: 'الزبون',
                  customerPhone: customerPhone,
                  orderId: orderId,
                  sourceType: sourceType,
                  callUuid: data['uuid']?.toString() ?? '',
                ),
              ),
            );
          }
        } else {
          _showError(data['message'] ?? 'الزبون غير متصل أو لا يملك التطبيق');
        }
      } else {
        _showError('خطأ في الخادم: ${response.statusCode}');
      }
    } catch (e) {
      _showError('تأكد من اتصالك بالإنترنت أو حاول لاحقاً: $e');
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _showError(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: Colors.red.shade700,
        behavior: SnackBarBehavior.floating,
      ),
    );
    setState(() => _isLoading = false);
  }

  Widget _buildMapButtons() {
    final status = _currentDelivery['order_status'];
    if (status == 'accepted' || status == 'at_store') {
      return Row(
        children: [
          Expanded(
            child: ElevatedButton.icon(
              onPressed: _launchRestaurantMap,
              icon: const Icon(Icons.store, size: 18),
              label: const Text("خريطة المتجر", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade50,
                foregroundColor: Colors.blue,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                side: BorderSide(color: Colors.blue.shade300),
                elevation: 1,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: ElevatedButton.icon(
              onPressed: _launchCustomerMap,
              icon: const Icon(Icons.person_pin, size: 18),
              label: const Text("خريطة الزبون", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green.shade50,
                foregroundColor: Colors.green.shade800,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                side: BorderSide(color: Colors.green.shade300),
                elevation: 1,
              ),
            ),
          ),
        ],
      );
    } else if (status == 'picked_up') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: _launchCustomerMap,
          icon: const Icon(Icons.person_pin, size: 20),
          label: const Text("خريطة الزبون", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.green,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 14),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            elevation: 2,
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  // Notices are optional and handled by the server. A queued response is
  // NOT proof that WordPress or a phone has received the notification.
  Future<void> _sendDeliveryNotice(String kind) async {
    if (_isSendingNotice || _isLoading) return;
    final orderId = _currentDelivery['id']?.toString() ?? '';
    if (orderId.isEmpty) return;
    setState(() => _isSendingNotice = true);
    try {
      final result = await ApiService.sendDeliveryNotice(
          widget.authResult.token, orderId, kind);
      if (!mounted) return;
      final ok = result['success'] == true;
      final message = (result['message'] ??
          (ok ? 'تم تسجيل التنبيه للإرسال' : 'تعذر تسجيل التنبيه')).toString();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: ok ? Colors.green : Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _isSendingNotice = false);
    }
  }

  Widget _buildActionButton() {
    final status = _currentDelivery['order_status'];
    final isRestaurant = _currentDelivery['source_type']?.toString() == 'restaurant';
    final buttonStyle = ElevatedButton.styleFrom(
      padding: const EdgeInsets.symmetric(vertical: 18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
      elevation: 5,
    );

    final restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? '';
    final restaurantData = _findRestaurantInDirectory(restaurantName);
    final bool requiresBarcode = restaurantData?['requires_scan'] == true || (restaurantData?['barcode']?.toString().isNotEmpty ?? false);

    switch (status) {
      case 'accepted':
        return Column(
          children: [
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: Icon(requiresBarcode ? Icons.qr_code_scanner : Icons.store, size: 28),
                label: Text(requiresBarcode ? 'مسح باركود المطعم' : 'وصلت للمتجر'),
                onPressed: _isLoading ? null : () {
                  if (requiresBarcode) {
                    _showBarcodeScannerDialog(restaurantData?['barcode']?.toString() ?? '');
                  } else {
                    _updateStatus('at_store');
                  }
                },
                style: buttonStyle.copyWith(
                  backgroundColor: WidgetStatePropertyAll(requiresBarcode ? Colors.deepPurple : Colors.blue),
                  foregroundColor: const WidgetStatePropertyAll(Colors.white),
                ),
              ),
            ),
            if (isRestaurant) ...[
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: (_isLoading || _isSendingNotice)
                      ? null : () => _sendDeliveryNotice('restaurant_prepare'),
                  icon: const Icon(Icons.notifications_active, size: 20),
                  label: const Text('بلّغ المطعم: جهّز الطلب'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    foregroundColor: Colors.deepOrange,
                    side: const BorderSide(color: Colors.deepOrange),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            if (_canTransfer)
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.swap_horiz, size: 20),
                  label: const Text('تحويل لمطعم آخر'),
                  onPressed: _isLoading ? null : _showTransferStoreDialog,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    foregroundColor: Colors.orange,
                    side: const BorderSide(color: Colors.orange, width: 2),
                  ),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  '⏱️ يمكن التحويل بعد ${(_secondsUntilTransfer ~/ 60)}:${(_secondsUntilTransfer % 60).toString().padLeft(2, '0')}',
                  style: const TextStyle(color: Colors.grey, fontSize: 14),
                ),
              ),
          ],
        );

      case 'at_store':
        return Column(children: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              icon: const Icon(Icons.delivery_dining, size: 28),
              label: const Text('استلمت الطلب (الذهاب للزبون)'),
              onPressed: _isLoading ? null : () => _updateStatus('picked_up'),
              style: buttonStyle.copyWith(
                backgroundColor: const WidgetStatePropertyAll(Colors.orange),
                foregroundColor: const WidgetStatePropertyAll(Colors.white),
              ),
            ),
          ),
          if (isRestaurant) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: (_isLoading || _isSendingNotice)
                    ? null : () => _sendDeliveryNotice('restaurant_prepare'),
                icon: const Icon(Icons.notifications_active, size: 20),
                label: const Text('بلّغ المطعم: جهّز الطلب'),
              ),
            ),
          ],
        ]);
      case 'picked_up':
        return Column(
          children: [
            if (isRestaurant) ...[
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: (_isLoading || _isSendingNotice)
                      ? null : () => _sendDeliveryNotice('customer_near'),
                  icon: const Icon(Icons.near_me, size: 20),
                  label: const Text('أنا قريب من الزبون'),
                ),
              ),
              const SizedBox(height: 12),
            ],
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.check_circle, size: 28),
                label: const Text('تم التسليم (المبلغ كامل)'),
                onPressed: _isLoading ? null : () => _updateStatus('delivered'),
                style: buttonStyle.copyWith(
                  backgroundColor: const WidgetStatePropertyAll(Colors.green),
                  foregroundColor: const WidgetStatePropertyAll(Colors.white),
                ),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.receipt_long, size: 20),
                label: const Text('تم التسليم (يوجد خصم / رفع فاتورة)'),
                onPressed: _isLoading ? null : _showReceiptUploadDialog,
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  foregroundColor: Colors.indigo,
                  side: const BorderSide(color: Colors.indigo, width: 2),
                ),
              ),
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }

  void _showBarcodeScannerDialog(String expectedBarcode) {
    final String restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? 'المطعم';
    MobileScannerController? cameraController;
    bool isProcessing = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          if (cameraController == null) {
            cameraController = MobileScannerController(
              detectionSpeed: DetectionSpeed.normal,
              facing: CameraFacing.back,
              torchEnabled: false,
            );
          }

          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Row(
              children: [
                const Icon(Icons.qr_code_scanner, color: Colors.deepPurple),
                const SizedBox(width: 10),
                Expanded(
                  child: Text('مسح باركود $restaurantName', style: const TextStyle(fontSize: 16)),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 300,
              child: Column(
                children: [
                  const Text('وجّه الكاميرا نحو الباركود الملصق في المطعم', textAlign: TextAlign.center, style: TextStyle(fontSize: 14, color: Colors.grey)),
                  const SizedBox(height: 15),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(15),
                      child: Stack(
                        children: [
                          MobileScanner(
                            controller: cameraController!,
                            onDetect: (capture) {
                              if (isProcessing) return;
                              final List<Barcode> barcodes = capture.barcodes;
                              if (barcodes.isNotEmpty && barcodes.first.rawValue != null) {
                                final scannedCode = barcodes.first.rawValue!;
                                setDialogState(() { isProcessing = true; });
                                _verifyBarcode(scannedCode, expectedBarcode, ctx, () {
                                  setDialogState(() { isProcessing = false; });
                                });
                              }
                            },
                          ),
                          Center(
                            child: Container(
                              width: 200,
                              height: 200,
                              decoration: BoxDecoration(
                                border: Border.all(color: isProcessing ? Colors.orange : Colors.green, width: 4),
                                borderRadius: BorderRadius.circular(15),
                              ),
                            ),
                          ),
                          Positioned(
                            bottom: 10, left: 0, right: 0,
                            child: Container(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              color: Colors.black54,
                              child: Text(
                                isProcessing ? '⏳ جاري التحقق...' : '🔍 جاري المسح...',
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  cameraController?.dispose();
                  Navigator.pop(ctx);
                },
                child: const Text('إلغاء'),
              ),
            ],
          );
        },
      ),
    ).then((_) {
      cameraController?.dispose();
    });
  }

  void _verifyBarcode(String scanned, String expected, BuildContext ctx, VoidCallback onRetry) {
    if (scanned.trim() == expected.trim()) {
      Navigator.pop(ctx);
      _updateStatus('at_store');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.white),
              SizedBox(width: 10),
              Expanded(child: Text('✅ تم التحقق بنجاح! تم تسجيل وصولك للمطعم.', style: TextStyle(fontWeight: FontWeight.bold))),
            ],
          ),
          backgroundColor: Colors.green.shade700,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.error_outline, color: Colors.white),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: const [
                    Text('❌ باركود خاطئ!', style: TextStyle(fontWeight: FontWeight.bold)),
                    SizedBox(height: 4),
                    Text('الباركود الذي قمت بمسحه غير مطابق لهذا الطلب.', style: TextStyle(fontSize: 12)),
                  ],
                ),
              ),
            ],
          ),
          backgroundColor: Colors.red.shade800,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 4),
        ),
      );
      Future.delayed(const Duration(seconds: 1), onRetry);
    }
  }

  void _showTransferStoreDialog() {
    String? selectedStoreName;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 28),
                SizedBox(width: 10),
                Expanded(child: Text('تحويل لمطعم آخر', style: TextStyle(fontSize: 16))),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(10), border: Border.all(color: Colors.red.shade300, width: 2)),
                  child: const Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('⚠️ تحذير هام!', style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold, fontSize: 14)),
                      SizedBox(height: 5),
                      Text('• يجب الحصول على موافقة الزبون قبل تحويل الطلب.\n• بدون موافقة الزبون، سيتم إيقاف حسابك.\n• اختر المطعم الجديد من القائمة المنسدلة فقط.', style: TextStyle(fontSize: 12, color: Colors.black87, height: 1.5)),
                    ],
                  ),
                ),
                const SizedBox(height: 15),
                Autocomplete<Map<String, dynamic>>(
                  optionsBuilder: (TextEditingValue textEditingValue) {
                    if (textEditingValue.text.isEmpty) return const Iterable<Map<String, dynamic>>.empty();
                    final query = textEditingValue.text.toLowerCase();
                    return _restaurantsDirectory.where((rest) {
                      final name = (rest['name']?.toString() ?? '').toLowerCase();
                      return name.contains(query);
                    });
                  },
                  displayStringForOption: (option) => option['name']?.toString() ?? '',
                  onSelected: (option) {
                    setDialogState(() { selectedStoreName = option['name']?.toString(); });
                  },
                  fieldViewBuilder: (context, textEditingController, focusNode, onFieldSubmitted) {
                    return TextField(
                      controller: textEditingController,
                      focusNode: focusNode,
                      onChanged: (val) {
                        if (selectedStoreName != null && val != selectedStoreName) {
                          setDialogState(() { selectedStoreName = null; });
                        }
                      },
                      decoration: InputDecoration(
                        labelText: 'اسم المطعم الجديد',
                        hintText: 'ابحث عن اسم المطعم...',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        prefixIcon: const Icon(Icons.search),
                      ),
                    );
                  },
                  optionsViewBuilder: (context, onSelected, options) {
                    return Align(
                      alignment: Alignment.topLeft,
                      child: Material(
                        elevation: 4,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 200, maxWidth: 250),
                          child: ListView.builder(
                            padding: EdgeInsets.zero,
                            shrinkWrap: true,
                            itemCount: options.length,
                            itemBuilder: (BuildContext context, int index) {
                              final option = options.elementAt(index);
                              return ListTile(
                                leading: const Icon(Icons.store, color: Colors.indigo),
                                title: Text(option['name']?.toString() ?? ''),
                                onTap: () => onSelected(option),
                              );
                            },
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
              ElevatedButton(
                onPressed: selectedStoreName == null ? null : () async {
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (ctx2) => AlertDialog(
                      title: const Text('تأكيد نهائي'),
                      content: Text('هل أنت متأكد من تحويل الطلب إلى:\n"$selectedStoreName"؟'),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(ctx2, false), child: const Text('لا')),
                        ElevatedButton(
                          onPressed: () => Navigator.pop(ctx2, true),
                          style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
                          child: const Text('نعم، تحويل'),
                        ),
                      ],
                    ),
                  );

                  if (confirmed != true) return;

                  Navigator.pop(ctx);
                  setState(() => _isLoading = true);

                  try {
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.remove('transfer_timer_end_${_currentDelivery['id']}');

                    final res = await ApiService.transferOrderToNewRestaurant(
                      widget.authResult.token,
                      _currentDelivery['id'].toString(),
                      selectedStoreName!,
                    );

                    if (res['success'] == true) {
                      setState(() {
                        _currentDelivery = BeyteiDeliveryItemDetailsV6.preserveDetails(
                            res['delivery_order'], _currentDelivery);
                        _isLoading = false;
                      });
                      widget.onDataChanged();
                      _startTransferTimer();
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('✅ تم التحويل إلى $selectedStoreName. امسح الباركود الجديد.'), backgroundColor: Colors.green),
                      );
                    } else {
                      setState(() => _isLoading = false);
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res['message'] ?? 'فشل التحويل'), backgroundColor: Colors.red));
                    }
                  } catch (e) {
                    setState(() => _isLoading = false);
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red));
                  }
                },
                style: ElevatedButton.styleFrom(backgroundColor: selectedStoreName == null ? Colors.grey : Colors.orange),
                child: const Text('تحويل'),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showCancellationReasonDialog() {
    final TextEditingController reasonController = TextEditingController();
    bool isCancelling = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: const Text('سبب الإلغاء', style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold)),
              content: TextField(
                controller: reasonController,
                maxLines: 3,
                enabled: !isCancelling,
                decoration: InputDecoration(
                  hintText: 'اكتب سبب إلغاء الطلب هنا...',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              actions: [
                TextButton(
                    onPressed: isCancelling ? null : () => Navigator.pop(ctx),
                    child: const Text('تراجع')
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                  onPressed: isCancelling ? null : () async {
                    if (reasonController.text.trim().isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يجب كتابة سبب الإلغاء'), backgroundColor: Colors.orange));
                      return;
                    }
                    setDialogState(() => isCancelling = true);
                    bool success = await _cancelOrderWithReason(reasonController.text.trim());
                    if (success) {
                      if (ctx.mounted) Navigator.pop(ctx);
                    } else {
                      setDialogState(() => isCancelling = false);
                    }
                  },
                  child: isCancelling
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                      : const Text('تأكيد الإلغاء'),
                ),
              ],
            );
          }
      ),
    );
  }

  Future<bool> _cancelOrderWithReason(String reason) async {
    try {
      final res = await ApiService.cancelOrderWithReason(
        widget.authResult.token,
        _currentDelivery['id'].toString(),
        reason,
      );

      if (res['success'] == true) {
        widget.onDeliveryFinished();
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('✅ تم إلغاء الطلب'), backgroundColor: Colors.green));
        return true;
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res['message'] ?? 'فشل الإلغاء'), backgroundColor: Colors.red));
        return false;
      }
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red));
      return false;
    }
  }

  void _showReceiptUploadDialog() {
    File? imageFile;
    bool isUploading = false;
    final double discountAmount = double.tryParse(_currentDelivery['discount_amount']?.toString() ?? '0') ?? 0;
    final String formattedDiscount = NumberFormat('#,###').format(discountAmount);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setModalState) {
            return Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom, left: 20, right: 20, top: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text("إثبات تسليم بخصم", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 10),
                  if (discountAmount > 0)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      margin: const EdgeInsets.only(bottom: 15),
                      decoration: BoxDecoration(color: Colors.green.shade50, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.green.shade200)),
                      child: Row(
                        children: [
                          const Icon(Icons.account_balance_wallet, color: Colors.green, size: 28),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text("مبلغ التعويض", style: TextStyle(fontSize: 12, color: Colors.grey)),
                                Text("$formattedDiscount د.ع", style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.green)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  Container(
                    padding: const EdgeInsets.all(12),
                    margin: const EdgeInsets.only(bottom: 15),
                    decoration: BoxDecoration(color: Colors.orange.shade50, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.orange.shade200)),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline, color: Colors.orange.shade700, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            "⏳ سيتم إضافة المبلغ إلى رصيدك 'المعلق' بانتظار مراجعة التيم ليدر. بعد الموافقة، سينتقل إلى رصيدك 'المعتمد' ويُخصم من ذمتك للمنصة عند التصفير.",
                            style: TextStyle(color: Colors.orange.shade900, fontSize: 12, fontWeight: FontWeight.w500, height: 1.4),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Text("يُرجى التقاط صورة واضحة لفاتورة المطعم التي توضح قيمة الخصم.", style: TextStyle(color: Colors.grey, height: 1.5)),
                  const SizedBox(height: 25),
                  InkWell(
                    onTap: () async {
                      final ImagePicker picker = ImagePicker();
                      final XFile? image = await picker.pickImage(source: ImageSource.camera, imageQuality: 50);
                      if (image != null) {
                        setModalState(() { imageFile = File(image.path); });
                      }
                    },
                    child: Container(
                      height: 180,
                      width: double.infinity,
                      decoration: BoxDecoration(color: Colors.grey.shade50, border: Border.all(color: Colors.indigo.shade200, width: 2, style: BorderStyle.solid), borderRadius: BorderRadius.circular(15)),
                      child: imageFile == null
                          ? const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [Icon(Icons.camera_alt, size: 50, color: Colors.indigo), SizedBox(height: 10), Text("التقط صورة الفاتورة", style: TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold))],
                      )
                          : ClipRRect(borderRadius: BorderRadius.circular(13), child: Image.file(imageFile!, fit: BoxFit.cover)),
                    ),
                  ),
                  const SizedBox(height: 30),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      onPressed: isUploading
                          ? null
                          : () async {
                        if (imageFile == null) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("يرجى التقاط صورة الفاتورة أولاً")));
                          return;
                        }
                        setModalState(() => isUploading = true);
                        final bytes = await imageFile!.readAsBytes();
                        final base64Image = base64Encode(bytes);

                        final res = await ApiService.uploadReceiptForCompensation(widget.authResult.token, _currentDelivery['id'].toString(), base64Image, 0.0);

                        setModalState(() => isUploading = false);
                        Navigator.pop(ctx);

                        if (res['success'] == true) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text("✅ تم رفع الفاتورة!\nسيتم إضافة $formattedDiscount د.ع إلى رصيدك المعلق بانتظار مراجعة التيم ليدر.", style: const TextStyle(fontSize: 13)),
                              backgroundColor: Colors.green,
                              duration: const Duration(seconds: 5),
                            ),
                          );
                          widget.onDeliveryFinished();
                        } else {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res['message'] ?? "فشل الرفع"), backgroundColor: Colors.red));
                        }
                      },
                      style: ElevatedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 15), backgroundColor: Colors.indigo, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                      child: isUploading
                          ? const CircularProgressIndicator(color: Colors.white)
                          : const Text("تأكيد التسليم ورفع الفاتورة", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ========================================================================
  // 🏗️ بناء الواجهة الرئيسية (مع إظهار ملاحظة الزبون مباشرة على الشاشة)
  // ========================================================================
  @override
  Widget build(BuildContext context) {
    final status = _currentDelivery['order_status'] ?? 'pending';
    IconData stateIcon = Icons.local_shipping;
    String stateTitle = "جارِ التوصيل";
    Color stateColor = Colors.blue;
    String locationText = _currentDelivery['pickup_location_name'] ?? '';

    if (status == 'accepted') {
      stateIcon = Icons.store_mall_directory;
      stateTitle = "تجه للمتجر";
      stateColor = Colors.blue;
      locationText = "المتجر: ${_currentDelivery['pickup_location_name']}";
    } else if (status == 'picked_up') {
      stateIcon = Icons.person_pin_circle;
      stateTitle = "تجه للزبون";
      stateColor = Colors.orange;
      locationText = "الزبون: ${_currentDelivery['destination_address']}";
    }

    final restaurantName = _currentDelivery['pickup_location_name']?.toString() ?? '';
    final customerAddress = (_currentDelivery['destination_address'] ?? '').toString().trim();
    final restaurantData = _findRestaurantInDirectory(restaurantName);
    final bool hasRestaurantPhone = restaurantData?['phone']?.toString().isNotEmpty ?? false;

    // 🔥 استخراج الملاحظة للشاشة الرئيسية
    final bool hasActiveNotes = BeyteiDeliveryItemDetailsV6.hasNotes(_currentDelivery);

    return Scaffold(
      backgroundColor: Colors.grey[100],
      appBar: AppBar(
        title: Text(stateTitle, style: const TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
        backgroundColor: stateColor,
        foregroundColor: Colors.white,
        elevation: 0,
        actions: [
          IconButton(
            icon: _isLoadingDirectory
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                : const Icon(Icons.refresh),
            tooltip: "تحديث دليل المطاعم",
            onPressed: _isLoadingDirectory ? null : () => _loadRestaurantsDirectory(showLoading: true),
          ),
          IconButton(
            icon: const Icon(Icons.call),
            tooltip: "اتصل بالزبون",
            onPressed: _callCustomer,
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20.0),
        child: Column(
          children: [
            // V8: do not hide customer remarks under the distance card.
            if (hasActiveNotes) BeyteiDeliveryItemDetailsV6.notesBanner(_currentDelivery,
                onTap: _showOrderDetailsDialog),
            BeyteiDeliveryItemDetailsV6.choicesBanner(_currentDelivery),
            if ((_currentDelivery['source_type'] ?? 'restaurant') == 'restaurant' &&
                ['accepted', 'at_store'].contains(
                    (_currentDelivery['order_status'] ?? _currentDelivery['status'] ?? '').toString()))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      backgroundColor: const Color(0xFFE8F4FD),
                      foregroundColor: const Color(0xFF0876C9),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                      side: const BorderSide(color: Color(0xFFB8DDF6)),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    onPressed: () async {
                      final saved = await Navigator.push<bool>(context, MaterialPageRoute(
                        builder: (_) => DriverOrderAdjustmentPage(
                          order: _currentDelivery,
                          bearerToken: widget.authResult.token,
                        ),
                      ));
                      if (saved != true || !mounted) return;
                      try {
                        final active = await ApiService.getMyActiveDeliveriesList(
                          widget.authResult.token,
                        );
                        if (!mounted) return;
                        for (final entry in active) {
                          if (entry is Map &&
                              entry['id']?.toString() == _currentDelivery['id']?.toString()) {
                            setState(() => _currentDelivery =
                                BeyteiDeliveryItemDetailsV6.preserveDetails(
                                    Map<String, dynamic>.from(entry), _currentDelivery));
                            break;
                          }
                        }
                      } catch (_) {
                        // The edit was already saved; a refresh failure must not
                        // hide the current order or blank the driver's screen.
                      }
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('تم حفظ التعديل بنجاح'),
                        ));
                      }
                    },
                    child: const Row(children: [
                      Icon(Icons.edit_note, size: 26),
                      SizedBox(width: 10),
                      Expanded(child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('تعديل محتويات الطلب',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                          SizedBox(height: 3),
                          Text('إزالة غير المتوفر · تعديل السعر · إضافة منتج',
                              style: TextStyle(fontSize: 12)),
                        ],
                      )),
                      Icon(Icons.chevron_left, size: 22),
                    ]),
                  ),
                ),
              ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(30),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.1), blurRadius: 10, offset: const Offset(0, 5))],
              ),
              child: Column(
                children: [
                  CircleAvatar(radius: 40, backgroundColor: stateColor.withOpacity(0.1), child: Icon(stateIcon, size: 40, color: stateColor)),
                  const SizedBox(height: 15),
                  Text(_distanceToTargetString, style: TextStyle(fontSize: 36, fontWeight: FontWeight.bold, color: stateColor)),
                  const SizedBox(height: 5),
                  Text("المسافة المتبقية", style: TextStyle(color: Colors.grey[600], fontSize: 14)),
                  const Divider(height: 30),
                  Text(locationText, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  if ((status == 'accepted' || status == 'at_store') &&
                      customerAddress.isNotEmpty &&
                      customerAddress != 'العنوان' &&
                      customerAddress != 'غير معروف')
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(top: 14),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEDF7FF),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFBFDFF8)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Row(children: [
                            Icon(Icons.location_on_outlined, size: 19, color: Color(0xFF0876C9)),
                            SizedBox(width: 7),
                            Text('عنوان الزبون', style: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0876C9))),
                          ]),
                          const SizedBox(height: 7),
                          Text(customerAddress,
                            textDirection: ui.TextDirection.rtl,
                            textAlign: TextAlign.right,
                            maxLines: 5,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 15, height: 1.45,
                                fontWeight: FontWeight.w600, color: Color(0xFF172D44)),
                          ),
                        ],
                      ),
                    ),
                  if (restaurantData != null) ...[
                    const SizedBox(height: 15),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(color: Colors.blue.shade50, borderRadius: BorderRadius.circular(10), border: Border.all(color: Colors.blue.shade200)),
                      child: Column(
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(restaurantData['requires_scan'] == true ? Icons.qr_code : Icons.store, color: Colors.blue, size: 20),
                              const SizedBox(width: 8),
                              Text(
                                restaurantData['requires_scan'] == true ? '🔐 يتطلب مسح باركود' : '✅ لا يتطلب باركود',
                                style: TextStyle(color: Colors.blue.shade800, fontWeight: FontWeight.bold, fontSize: 14),
                              ),
                            ],
                          ),
                          if (hasRestaurantPhone) ...[
                            const SizedBox(height: 5),
                            Text('📞 ${restaurantData['phone']}', style: TextStyle(color: Colors.blue.shade700, fontSize: 13)),
                          ],
                        ],
                      ),
                    ),
                  ],
                  if (_lastDirectoryUpdate != null) ...[
                    const SizedBox(height: 8),
                    Text('🕐 آخر تحديث: $_lastDirectoryUpdate', style: TextStyle(color: Colors.grey.shade500, fontSize: 11)),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      final String realOrderId = _currentDelivery['source_order_id']?.toString() ?? _currentDelivery['id'].toString();
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => DriverChatPage(
                            orderId: realOrderId,
                            customerName: _currentDelivery['customer_name'] ?? 'الزبون',
                            driverId: widget.authResult.userId,
                            driverName: widget.authResult.displayName ?? 'سائق بيتي',
                            customerFcmToken: _currentDelivery['end_customer_fcm'] ?? _currentDelivery['customer_fcm_token'],
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.chat_bubble_rounded, size: 20),
                    label: const Text("محادثة", style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.indigo, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), elevation: 2),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: ElevatedButton.icon(
                    onPressed: _startInternalCall,
                    icon: const Icon(Icons.headset_mic, size: 20),
                    label: const Text("مجاني", style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.lightBlue, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), elevation: 2),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 55,
                  height: 50,
                  child: ElevatedButton(
                    onPressed: _callCustomer,
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.green, padding: EdgeInsets.zero, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), side: const BorderSide(color: Colors.green, width: 2), elevation: 0),
                    child: const Icon(Icons.phone),
                  ),
                ),
                if (hasRestaurantPhone) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 55,
                    height: 50,
                    child: ElevatedButton(
                      onPressed: _callRestaurant,
                      style: ElevatedButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.orange, padding: EdgeInsets.zero, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), side: const BorderSide(color: Colors.orange, width: 2), elevation: 0),
                      child: const Icon(Icons.store_mall_directory),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 20),
            _buildMapButtons(),
            const SizedBox(height: 15),
            Card(
              elevation: 2,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              child: ListTile(
                onTap: _showOrderDetailsDialog,
                leading: const CircleAvatar(backgroundColor: Colors.orange, child: Icon(Icons.shopping_basket, color: Colors.white)),
                title: const Text("عرض محتويات الطلب", style: TextStyle(fontWeight: FontWeight.bold)),
                trailing: const Icon(Icons.arrow_forward_ios, size: 16),
              ),
            ),
            const SizedBox(height: 40),
            SizedBox(
              width: double.infinity,
              height: 55,
              child: OutlinedButton.icon(
                onPressed: _launchWaze,
                icon: const Icon(Icons.map, size: 26),
                label: const Text("فتح الخريطة العامة في Waze", style: TextStyle(fontSize: 18)),
                style: OutlinedButton.styleFrom(side: BorderSide(color: stateColor, width: 2), foregroundColor: stateColor, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
              ),
            ),
            const SizedBox(height: 16),
            _buildActionButton(),
            const SizedBox(height: 20),
            if (status != 'delivered' && status != 'cancelled')
              TextButton.icon(
                onPressed: _showCancellationReasonDialog,
                icon: const Icon(Icons.cancel, color: Colors.red, size: 18),
                label: const Text("إلغاء الرحلة (مع سبب)", style: TextStyle(color: Colors.red, fontSize: 16, fontWeight: FontWeight.bold)),
              ),
          ],
        ),
      ),
    );
  }
}


class DriverPerformanceScreen extends StatefulWidget {
  const DriverPerformanceScreen({Key? key}) : super(key: key);

  @override
  State<DriverPerformanceScreen> createState() =>
      _DriverPerformanceScreenState();
}

class _DriverPerformanceScreenState extends State<DriverPerformanceScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  bool _isLoading = true;

  Map<String, dynamic>? _myStats;
  Map<String, dynamic>? _leaderboard;
  Map<String, dynamic>? _overtakeData;
  Map<String, dynamic>? _previousChampion;
  Map<String, dynamic>? _zoneIncentives;
  Map<String, dynamic>? _weeklyProgress;
  Map<String, dynamic>? _customerRatings;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _fetchAllData();
  }

  Future<String?> _getToken() async {
    // The actual driver login stores the api_token in FlutterSecureStorage.
    final auth = await ApiService.getStoredAuthData();
    return auth?.token;
  }

  Future<void> _fetchAllData() async {
    if (!mounted) return;
    setState(() { _isLoading = true; _loadError = null; });
    try {
      final token = await _getToken();
      if (token == null || token.isEmpty) {
        throw StateError('جلسة الدخول منتهية. يرجى تسجيل الدخول مجدداً.');
      }
      final headers = {'Authorization': 'Bearer $token', 'Accept': 'application/json'};
      // Just two reads, on page open or explicit refresh. No periodic polling.
      final responses = await Future.wait([
        http.get(Uri.parse('https://de.beytei.com/api/driver/stats/performance'), headers: headers)
            .timeout(const Duration(seconds: 20)),
        http.get(Uri.parse('https://de.beytei.com/api/driver/stats/leaderboard'), headers: headers)
            .timeout(const Duration(seconds: 20)),
      ]);
      final perfResponse = responses[0];
      if (perfResponse.statusCode != 200) {
        throw StateError('تعذر جلب المنافسة: HTTP ${perfResponse.statusCode}');
      }
      final perf = json.decode(perfResponse.body);
      if (perf is! Map || perf['success'] != true) {
        throw StateError('بيانات المنافسة غير صالحة');
      }
      Map<String, dynamic>? leaders;
      if (responses[1].statusCode == 200) {
        final result = json.decode(responses[1].body);
        if (result is Map && result['success'] == true) {
          leaders = Map<String, dynamic>.from(result);
        }
      }
      if (!mounted) return;
      setState(() {
        _myStats = Map<String, dynamic>.from(perf['my_data'] ?? {});
        _customerRatings = Map<String, dynamic>.from(perf['ratings'] ?? {});
        _weeklyProgress = Map<String, dynamic>.from(perf['weekly_progress'] ?? {});
        _overtakeData = perf['overtake'] is Map ? Map<String,dynamic>.from(perf['overtake']) : null;
        _previousChampion = perf['previous_week_champion'] is Map ? Map<String,dynamic>.from(perf['previous_week_champion']) : null;
        _zoneIncentives = perf['zone_incentives'] is Map ? Map<String,dynamic>.from(perf['zone_incentives']) : null;
        _leaderboard = leaders;
      });
    } catch (e) {
      if (mounted) setState(() => _loadError = e.toString());
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: ui.TextDirection.rtl,  // ← استخدم ui. هنا
      child: Scaffold(
        backgroundColor: const Color(0xFF0F1729),
        body: _isLoading
            ? const Center(child: CircularProgressIndicator(color: Color(0xFFFFD700)))
            : _loadError != null
            ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error_outline, color: Colors.orangeAccent, size: 44),
            const SizedBox(height: 12),
            Text(_loadError!, style: const TextStyle(color: Colors.white), textAlign: TextAlign.center),
            const SizedBox(height: 12),
            ElevatedButton(onPressed: _fetchAllData, child: const Text('إعادة المحاولة')),
          ],
        )))
            : CustomScrollView(
          slivers: [
            _buildAppBar(),
            SliverToBoxAdapter(child: _buildHeroStatsCard()),
            SliverToBoxAdapter(child: _buildWeeklyProgressCard()),
            SliverToBoxAdapter(child: _buildOvertakeChallengeCard()),
            if (_previousChampion != null)
              SliverToBoxAdapter(child: _buildChampionCard()),
            SliverToBoxAdapter(child: _buildTabsHeader()),
            SliverFillRemaining(
              child: TabBarView(
                controller: _tabController,
                children: [
                  _buildLeaderboardTab(),
                  _buildRewardsTab(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
  // ═══════════════════════════════════════════════════════
  // AppBar مع تأثيرات Gradient
  // ═══════════════════════════════════════════════════════
  Widget _buildAppBar() {
    return SliverAppBar(
      expandedHeight: 120,
      floating: false,
      pinned: true,
      backgroundColor: const Color(0xFF0F1729),
      flexibleSpace: FlexibleSpaceBar(
        title: const Text(
          'أدائي ومنافساتي',
          style: TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: 20,
          ),
        ),
        background: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: [
                Color(0xFF1A237E),
                Color(0xFF3949AB),
                Color(0xFF5C6BC0),
              ],
            ),
          ),
          child: Stack(
            children: [
              Positioned(
                top: -30,
                right: -30,
                child: Container(
                  width: 120,
                  height: 120,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withOpacity(0.1),
                  ),
                ),
              ),
              Positioned(
                bottom: -20,
                left: -20,
                child: Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withOpacity(0.08),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        IconButton(
          icon: const Icon(Icons.refresh, color: Colors.white),
          onPressed: _fetchAllData,
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  // البطاقة الرئيسية (Hero Stats)
  // ═══════════════════════════════════════════════════════
  Widget _buildHeroStatsCard() {
    final score = double.tryParse('${_myStats?['current_score'] ?? 0}') ?? 0.0;
    final rank = score > 0
        ? (int.tryParse('${_myStats?['current_rank'] ?? 0}') ?? 0)
        : 0;
    final highest = int.tryParse('${_myStats?['highest_rank_achieved'] ?? 0}') ?? 0;
    final consecutive = int.tryParse('${_myStats?['consecutive_perfect_orders'] ?? 0}') ?? 0;
    final ratingAverage = double.tryParse('${_customerRatings?['average'] ?? 0}') ?? 0.0;
    final ratingCount = int.tryParse('${_customerRatings?['total_count'] ?? 0}') ?? 0;
    final zoneName = _myStats?['zone_name']?.toString() ?? '';
    final zoneCount = _myStats?['zone_driver_count']?.toString() ?? '-';

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFFFD700),
              Color(0xFFFFA000),
              Color(0xFFFF6F00),
            ],
          ),
          borderRadius: BorderRadius.circular(24),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFFFD700).withOpacity(0.3),
              blurRadius: 20,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Column(
          children: [
            // الترتيب الرئيسي
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  rank == 1
                      ? Icons.emoji_events
                      : rank == 2
                      ? Icons.workspace_premium
                      : Icons.military_tech,
                  size: 40,
                  color: Colors.white,
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'ترتيبك الحالي',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 14,
                      ),
                    ),
                    Text(
                      rank > 0 ? '#$rank' : '—',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 42,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text('من $zoneCount سائق • $zoneName',
                style: const TextStyle(color: Colors.white, fontSize: 13)),
            const SizedBox(height: 12),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const Icon(Icons.star, color: Colors.white, size: 24),
              const SizedBox(width: 8),
              Text(ratingCount == 0 ? 'لا توجد تقييمات بعد'
                  : '${ratingAverage.toStringAsFixed(2)} / 5  •  $ratingCount تقييم',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 17)),
            ]),
            const SizedBox(height: 20),
            const Divider(color: Colors.white24, thickness: 1),
            const SizedBox(height: 20),

            // الإحصائيات
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildStatItem('نقاطي', score.toStringAsFixed(1), Icons.stars),
                _buildStatItem(
                    'أعلى ترتيب', '#$highest', Icons.trending_up),
                _buildStatItem(
                    'سلسلة مثالية', '$consecutive', Icons.local_fire_department),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatItem(String label, String value, IconData icon) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.2),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: Colors.white, size: 24),
        ),
        const SizedBox(height: 8),
        Text(
          value,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.bold,
          ),
        ),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 11,
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  // بطاقة التحدي (Overtake Challenge) - لحظية
  // ═══════════════════════════════════════════════════════
  Widget _buildWeeklyProgressCard() {
    final completed = int.tryParse('${_weeklyProgress?['completed'] ?? 0}') ?? 0;
    final target = int.tryParse('${_weeklyProgress?['target'] ?? 50}') ?? 50;
    final double fraction = target > 0 ? (completed / target).clamp(0.0, 1.0).toDouble() : 0.0;
    return Card(
      color: const Color(0xFF1E293B),
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Padding(padding: const EdgeInsets.all(16), child: Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('طلباتك المكتملة خلال آخر 7 أيام',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
        const SizedBox(height: 9),
        LinearProgressIndicator(value: fraction, minHeight: 10,
            backgroundColor: Colors.white24, color: Colors.tealAccent),
        const SizedBox(height: 8),
        Text('$completed / $target طلب — حصة الطلبات في نقاط المنافسة',
            style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 5),
        const Text('هذا شريط طلبات حقيقي من السيرفر، وليس عدد الطلبات التي تضمن تجاوز المنافس.',
            style: TextStyle(color: Colors.white54, fontSize: 11)),
      ],
      )),
    );
  }

  // V12: only show the driver directly AHEAD. Counts come from Laravel's
  // simulated 4.5+ average reviews and fast completed deliveries, never locally.
  Widget _buildOvertakeChallengeCard() {
    final myScore = double.tryParse('${_myStats?['current_score'] ?? 0}') ?? 0.0;
    final myRank = myScore > 0
        ? (int.tryParse('${_myStats?['current_rank'] ?? 0}') ?? 0)
        : 0;
    final data = _overtakeData;
    final isLeader = myRank == 1 && data == null;

    if (data == null) {
      return Container(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [Color(0xFF192F60), Color(0xFF29498D)]),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: const Color(0xFF4567A8)),
        ),
        child: Row(
          children: [
            Container(
              width: 52, height: 52,
              decoration: BoxDecoration(color: const Color(0x33F8C85D), borderRadius: BorderRadius.circular(16)),
              child: Icon(isLeader ? Icons.emoji_events_rounded : Icons.query_stats_rounded,
                  color: const Color(0xFFFFD36A), size: 29),
            ),
            const SizedBox(width: 14),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(isLeader ? 'أنت متصدر منطقتك!' : 'تحدي المركز القادم',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Colors.white)),
              const SizedBox(height: 5),
              Text(isLeader
                  ? 'حافظ على المركز الأول بإكمال الطلبات وتقديم خدمة ممتازة.'
                  : 'ستظهر الطلبات المطلوبة عندما يكتمل تحديث الترتيب في منطقتك.',
                  style: const TextStyle(fontSize: 12.5, color: Color(0xFFCDD9F1), height: 1.5)),
            ])),
          ],
        ),
      );
    }

    final action = data['action_required'] is Map
        ? Map<String, dynamic>.from(data['action_required'])
        : <String, dynamic>{};
    final nextRank = int.tryParse('${data['target_rank'] ?? 0}') ?? 0;
    final targetName = '${data['target_driver_name'] ?? 'السائق المنافس'}';
    final needed = int.tryParse('${action['needed_orders']}');
    final targetScore = double.tryParse('${data['target_score'] ?? 0}') ?? 0.0;
    final ratingLabel = '${action['required_rating'] ?? 'متوسط تقييم 4.5 نجوم أو أعلى'}';
    final prizeKey = nextRank == 1 ? 'prize_1st' : nextRank == 2 ? 'prize_2nd' : 'prize_3rd';
    final rawPrize = nextRank >= 1 && nextRank <= 3
        ? (_zoneIncentives?[prizeKey]?.toString().trim() ?? '') : '';
    final hasPrize = rawPrize.isNotEmpty && rawPrize != '0';
    final prizeText = rawPrize.contains('نقطة') || rawPrize.contains('نقاط')
        ? rawPrize : '$rawPrize نقطة';

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [Color(0xFF152A5B), Color(0xFF21478E), Color(0xFF3266C4)],
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: const Color(0xFF6289CC).withOpacity(0.65)),
        boxShadow: [BoxShadow(color: const Color(0xFF1D4A96).withOpacity(0.28), blurRadius: 18, offset: const Offset(0, 8))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42, height: 42,
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.12), borderRadius: BorderRadius.circular(13)),
                child: const Icon(Icons.emoji_events_rounded, color: Color(0xFFFFD369), size: 24),
              ),
              const SizedBox(width: 10),
              const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('تحدي المركز القادم',
                    style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
                SizedBox(height: 3),
                Text('خطوتك التالية نحو الصدارة',
                    style: TextStyle(color: Color(0xFFBFD1F4), fontSize: 11.5)),
              ])),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(color: const Color(0xFF24417A), borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: Colors.white24)),
                child: Text('المركز #$nextRank',
                    style: const TextStyle(fontWeight: FontWeight.w800, color: Color(0xFFFFD369), fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.095),
              borderRadius: BorderRadius.circular(15),
              border: Border.all(color: Colors.white.withOpacity(0.13)),
            ),
            child: Row(
              children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('مركزك الحالي', style: TextStyle(color: Color(0xFFBFCEE9), fontSize: 11)),
                  const SizedBox(height: 3),
                  Text('#$myRank', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 25)),
                  Text('${myScore.toStringAsFixed(2)} نقطة',
                      style: const TextStyle(color: Color(0xFFE2ECFF), fontSize: 11.5)),
                ])),
                const Icon(Icons.arrow_back_rounded, color: Color(0xFFFFD369), size: 29),
                const SizedBox(width: 9),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('المركز الأعلى', style: TextStyle(color: Color(0xFFBFCEE9), fontSize: 11)),
                  const SizedBox(height: 3),
                  Text('#$nextRank', style: const TextStyle(color: Color(0xFFFFD369), fontWeight: FontWeight.w900, fontSize: 25)),
                  Text('$targetName · ${targetScore.toStringAsFixed(2)} نقطة',
                      overflow: TextOverflow.ellipsis,
                      maxLines: 2,
                      style: const TextStyle(color: Color(0xFFE2ECFF), fontSize: 11.5)),
                ])),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Center(child: Column(children: [
            if (needed != null) ...[
              Text('$needed',
                  style: const TextStyle(fontSize: 57, fontWeight: FontWeight.w900, color: Colors.white, height: 1.05)),
              const SizedBox(height: 4),
              const Text('طلبات مكتملة تقريباً لتجاوز المركز الأعلى',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 13.5)),
            ] else ...[
              const Icon(Icons.insights_rounded, color: Color(0xFFFFD369), size: 40),
              const SizedBox(height: 8),
              const Text('الهدف يحتاج أداءً أعلى',
                  style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 16)),
              const SizedBox(height: 3),
              const Text('لم يتوفر تقدير كافٍ ضمن نطاق المحاكاة الحالي.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Color(0xFFDFE9FF), fontSize: 12)),
            ],
          ])),
          const SizedBox(height: 15),
          Wrap(
            spacing: 8, runSpacing: 8,
            children: [
              _buildChallengeTag(Icons.star_rounded, ratingLabel),
              _buildChallengeTag(Icons.delivery_dining_rounded, 'توصيل مكتمل'),
              _buildChallengeTag(Icons.schedule_rounded, 'وصول سريع للمطعم'),
            ],
          ),
          if (hasPrize) ...[
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              decoration: BoxDecoration(color: const Color(0xFF112651).withOpacity(0.75),
                  borderRadius: BorderRadius.circular(13)),
              child: Row(children: [
                const Icon(Icons.redeem_rounded, color: Color(0xFFFFD369), size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text('جائزة المركز #$nextRank: $prizeText — بعد اعتماد الإدارة',
                    style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFFFFE5A2), fontSize: 12.5))),
              ]),
            ),
          ],
          const SizedBox(height: 14),
          const Text('تقدير من بيانات السيرفر الحالية، وليس وعداً بالتجاوز؛ يتغيّر مع طلبات وتقييمات المنافس.',
              textAlign: TextAlign.start,
              style: TextStyle(fontSize: 11.3, color: Color(0xFFC4D6F7), height: 1.5)),
        ],
      ),
    );
  }

  Widget _buildChallengeTag(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.11),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withOpacity(0.11)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 15, color: const Color(0xFFFFD369)),
        const SizedBox(width: 5),
        Flexible(child: Text(label,
            style: const TextStyle(fontSize: 11.3, color: Colors.white, fontWeight: FontWeight.w600))),
      ]),
    );
  }

  Widget _buildCompareItem(String name, dynamic score, bool isMe) {
    return Column(
      children: [
        Text(
          name,
          style: TextStyle(
            color: isMe ? Colors.amber : Colors.white,
            fontWeight: FontWeight.bold,
            fontSize: 14,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '${(double.tryParse('$score') ?? 0).toStringAsFixed(1)} نقطة',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  // بطاقة بطل الأسبوع السابق
  // ═══════════════════════════════════════════════════════
  Widget _buildChampionCard() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: const Color(0xFFFFD700).withOpacity(0.3)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFFFD700), Color(0xFFFFA000)],
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.emoji_events,
                  color: Colors.white, size: 32),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'بطل الأسبوع السابق 👑',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _previousChampion!['driver_name'] ?? 'غير محدد',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    'الجائزة: ${_previousChampion!['prize'] ?? '-'}',
                    style: const TextStyle(
                      color: Color(0xFFFFD700),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.arrow_back_ios,
              color: Colors.white.withOpacity(0.3),
              size: 16,
            ),
          ],
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  // Tabs Header
  // ═══════════════════════════════════════════════════════
  Widget _buildTabsHeader() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(16),
        ),
        child: TabBar(
          controller: _tabController,
          indicator: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF3B82F6), Color(0xFF1E40AF)],
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          labelColor: Colors.white,
          unselectedLabelColor: Colors.grey,
          indicatorSize: TabBarIndicatorSize.tab,
          tabs: const [
            Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.leaderboard, size: 18),
                  SizedBox(width: 6),
                  Text('المتصدرون', style: TextStyle(fontSize: 13)),
                ],
              ),
            ),
            Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.card_giftcard, size: 18),
                  SizedBox(width: 6),
                  Text('الجوائز', style: TextStyle(fontSize: 13)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  // Tab 1: لوحة المتصدرين
  // ═══════════════════════════════════════════════════════
  // V13: The server provides only the top three drivers in this zone.
  // The client also filters zero scores and truncates to three as a safe
  // display fallback for older server versions.
  Widget _buildLeaderboardTab() {
    final raw = _leaderboard?['leaders'];
    final candidates = raw is List ? raw : const [];
    final leaders = candidates
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .where((entry) => (double.tryParse('${entry['score'] ?? 0}') ?? 0) > 0)
        .toList();

    leaders.sort((a, b) {
      final scoreA = double.tryParse('${a['score'] ?? 0}') ?? 0;
      final scoreB = double.tryParse('${b['score'] ?? 0}') ?? 0;
      final byScore = scoreB.compareTo(scoreA);
      if (byScore != 0) return byScore;
      final idA = int.tryParse('${a['driver_id'] ?? 0}') ?? 0;
      final idB = int.tryParse('${b['driver_id'] ?? 0}') ?? 0;
      return idA.compareTo(idB);
    });

    final topThree = leaders.take(3).toList();
    if (topThree.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(20),
          child: Text('لا يوجد متصدرون بنقاط موجبة حالياً',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70)),
        ),
      );
    }

    final myDriverId = _myStats?['driver_id']?.toString();
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      itemCount: topThree.length,
      itemBuilder: (context, index) {
        final leader = topThree[index];
        final isMe = myDriverId != null &&
            leader['driver_id']?.toString() == myDriverId;
        return _buildLeaderItem(leader, index + 1, isMe);
      },
    );
  }

  Widget _buildLeaderItem(Map<String, dynamic> leader, int rank, bool isMe) {
    final rankColor = rank == 1
        ? const Color(0xFFFFD700)
        : rank == 2
        ? const Color(0xFFC0C0C0)
        : const Color(0xFFCD7F32);
    final rankIcon = rank == 1
        ? Icons.looks_one
        : rank == 2
        ? Icons.looks_two
        : Icons.looks_3;
    final score = double.tryParse('${leader['score'] ?? 0}') ?? 0;
    final name = (leader['name'] ?? 'سائق').toString();

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isMe ? const Color(0xFF1E3A8A) : const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
            color: isMe ? const Color(0xFFFFD700) : Colors.white12,
            width: isMe ? 2 : 1),
      ),
      child: Row(
        children: [
          Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              color: rankColor.withOpacity(0.22),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(rankIcon, color: rankColor, size: 30),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(isMe ? '$name (أنت)' : name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white, fontSize: 15,
                        fontWeight: FontWeight.bold)),
                const SizedBox(height: 5),
                Text('المركز $rank',
                    style: const TextStyle(color: Colors.white70,
                        fontSize: 12)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(score.toStringAsFixed(2),
                style: TextStyle(color: rankColor,
                    fontSize: 19, fontWeight: FontWeight.w900)),
            const Text('نقطة',
                style: TextStyle(color: Colors.white70, fontSize: 11)),
          ]),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  // Tab 2: الجوائز المتاحة
  // ═══════════════════════════════════════════════════════
  Widget _buildRewardsTab() {
    if (_zoneIncentives == null) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.info_outline,
                size: 64, color: Colors.white.withOpacity(0.3)),
            const SizedBox(height: 16),
            const Text(
              'نظام الحوافز غير مفعل في منطقتك حالياً',
              style: TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ],
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      children: [
        _buildPrizeCard(
          title: 'المركز الأول 🥇',
          prize: _zoneIncentives!['prize_1st'] ?? '-',
          color1: const Color(0xFFFFD700),
          color2: const Color(0xFFFFA000),
          icon: Icons.emoji_events,
        ),
        const SizedBox(height: 12),
        _buildPrizeCard(
          title: 'المركز الثاني 🥈',
          prize: _zoneIncentives!['prize_2nd'] ?? '-',
          color1: const Color(0xFFC0C0C0),
          color2: const Color(0xFF9E9E9E),
          icon: Icons.workspace_premium,
        ),
        const SizedBox(height: 12),
        _buildPrizeCard(
          title: 'المركز الثالث 🥉',
          prize: _zoneIncentives!['prize_3rd'] ?? '-',
          color1: const Color(0xFFCD7F32),
          color2: const Color(0xFF8B4513),
          icon: Icons.military_tech,
        ),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.help_outline, color: Colors.amber, size: 20),
                  SizedBox(width: 8),
                  Text(
                    'كيف تفوز؟',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _buildRuleItem(
                  'تقييم 5 نجوم من الزبون', Icons.star, Colors.amber),
              _buildRuleItem(
                  'الوصول السريع للمطعم', Icons.speed, Colors.green),
              _buildRuleItem(
                  'قبول أكبر عدد من الطلبات', Icons.check_circle, Colors.blue),
              _buildRuleItem(
                  'الفائز يُحدد كل جمعة 11:59 مساءً', Icons.calendar_today,
                  Colors.purple),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPrizeCard({
    required String title,
    required String prize,
    required Color color1,
    required Color color2,
    required IconData icon,
  }) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [color1, color2],
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: color1.withOpacity(0.3),
            blurRadius: 15,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.2),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, color: Colors.white, size: 32),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  prize,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRuleItem(String text, IconData icon, Color color) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: color.withOpacity(0.2),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, color: color, size: 18),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }
}


class HistoryTabV3 extends StatelessWidget {
  final String token;
  // 🔥 دالة لفتح الطلب في الرئيسية
  final Function(Map<String, dynamic>) onOpenActive;

  const HistoryTabV3({
    super.key,
    required this.token,
    required this.onOpenActive
  });

  String _mask(String? p) => (p == null || p.length < 8) ? "****" : "${p.substring(0, 4)}****${p.substring(p.length - 3)}";

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Column(
        children: [
          const TabBar(
            labelColor: Colors.indigo,
            tabs: [
              Tab(text: "نشطة"),
              Tab(text: "أرشيف"),
            ],
          ),
          Expanded(
            child: FutureBuilder<List<dynamic>>(
              future: ApiService.getHistoryV3(token),
              builder: (c, s) {
                if (s.connectionState == ConnectionState.waiting)
                  return const Center(child: CircularProgressIndicator());

                final all = s.data ?? [];
                // الطلبات النشطة
                final active = all
                    .where((o) => ['accepted', 'at_store', 'picked_up'].contains(o['status']))
                    .toList();

                final archive = all
                    .where((o) => ['delivered', 'cancelled'].contains(o['status']))
                    .toList();

                return TabBarView(
                  children: [
                    _list(active, isArchive: false),
                    _list(archive, isArchive: true)
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _list(List<dynamic> list, {required bool isArchive}) {
    if (list.isEmpty) return const Center(child: Text("لا توجد بيانات"));

    return ListView.builder(
      itemCount: list.length,
      itemBuilder: (c, i) {
        final o = list[i];
        final status = o['status'];
        final isDone = status == 'delivered';

        return Card(
          margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: ListTile(
            // 🔥 عند الضغط على طلب نشط، نرسله للرئيسية
            onTap: isArchive
                ? null
                : () {
              // تحويل هيكل البيانات ليتناسب مع Active Order
              final activeMap = {
                'id': o['id'],

                // 🔥 التعديل هنا: تمرير رقم طلب المطعم لتعمل الدردشة والمكالمة برقم صحيح
                'source_order_id': o['source_order_id'] ?? o['id'],
                // 🔥 التعديل هنا: تمرير توكن الزبون لتعمل الإشعارات
                'end_customer_fcm': o['end_customer_fcm'] ?? o['customer_fcm_token'],

                'order_status': o['status'],
                'delivery_fee': o['delivery_fee'],
                'pickup_location_name': o['pickup_location'],
                'items_description': o['items_description'] ?? o['order_items'] ?? 'تفاصيل الطلب',
                'order_items': o['order_items'] ?? o['items_description'] ?? '',
                'line_items': o['line_items'] ?? o['items'] ?? [],
                'items': o['items'] ?? o['line_items'] ?? [],
                'notes': o['notes'] ?? '',
                'order_total': o['order_total'] ?? 0,
                'final_order_total': o['final_order_total'] ?? 0,
                'discount_amount': o['discount_amount'] ?? 0,
                // V48.1: تمرير قيم سيرفر السائقين مباشرة دون تغييرها.
                'v47_promotion_campaign_id': o['v47_promotion_campaign_id'],
                'v47_original_food_iqd': o['v47_original_food_iqd'],
                'v47_platform_food_discount_iqd': o['v47_platform_food_discount_iqd'],
                'v47_merchant_food_discount_iqd': o['v47_merchant_food_discount_iqd'],
                'v47_platform_delivery_subsidy_iqd': o['v47_platform_delivery_subsidy_iqd'],
                'v47_merchant_delivery_subsidy_iqd': o['v47_merchant_delivery_subsidy_iqd'],
                'v47_restaurant_payable_iqd': o['v47_restaurant_payable_iqd'],
                'v47_customer_total_iqd': o['v47_customer_total_iqd'],
                'platform_markup': o['platform_markup'] ?? 0,
                'total_to_collect': o['total_to_collect'] ?? 0,
                'source_type': o['source_type'] ?? 'restaurant',
                'destination_address': o['destination_address'] ?? 'العنوان',
                'destination_lat': o['destination_lat'],
                'destination_lng': o['destination_lng'],
                'pickup_lat': o['pickup_lat'],
                'pickup_lng': o['pickup_lng'],
                'customer_phone': o['customer_phone'],
                'end_customer_phone': o['end_customer_phone'],
                'customer_name': o['customer_name'] ?? 'زبون',
              };
              onOpenActive(activeMap);
            },
            leading: Icon(
              isArchive ? (isDone ? Icons.check_circle : Icons.cancel) : Icons.directions_bike,
              color: isDone ? Colors.green : (status == 'cancelled' ? Colors.red : Colors.blue),
            ),
            title: Text("طلب #${o['id']} - $status"),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text("تاريخ: ${o['date']}"),
                Text("المصدر: ${o['pickup_location']}"),
                if (isArchive) Text("هاتف: ${_mask(o['customer_phone'])}"),
                if (!isArchive) const Text("اضغط للفتح", style: TextStyle(color: Colors.green, fontWeight: FontWeight.bold)),
              ],
            ),
            trailing: Text(
              "${o['delivery_fee']} التوصيل ",
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        );
      },
    );
  }
}
class PointsTab extends StatefulWidget {
  final String token;
  final VoidCallback onLogout;
  const PointsTab({super.key, required this.token, required this.onLogout});

  @override
  State<PointsTab> createState() => _PointsTabState();
}

class _PointsTabState extends State<PointsTab> {
  bool _isGeneratingBarcode = false;
  bool _isLoadingFinances = true;

  // 🔥 المحافظ الأربع الجديدة
  double _liability = 0;           // 🔴 مطلوب للمنصة (ديون)
  double _pendingComp = 0;         // ⏳ تعويضات معلقة (بانتظار المراجعة)
  double _lockedComp = 0;          // 🔒 تعويضات مقفلة (قيد التدقيق)
  double _unlockedComp = 0;        // ✅ تعويضات مفتوحة (جاهزة)

  @override
  void initState() {
    super.initState();
    _fetchFinancialProfile();
  }

  Future<void> _fetchFinancialProfile() async {
    setState(() => _isLoadingFinances = true);
    final res = await ApiService.getFinancialProfile(widget.token);
    if (mounted) {
      setState(() {
        _isLoadingFinances = false;
        if (res['success'] == true) {
          _liability = (res['liability'] ?? 0).toDouble();
          _pendingComp = (res['pending_compensation'] ?? 0).toDouble();
          _lockedComp = (res['locked_compensation'] ?? 0).toDouble();
          _unlockedComp = (res['unlocked_compensation'] ?? 0).toDouble();
        }
      });
    }
  }

  Future<void> _generateSettlement() async {
    setState(() => _isGeneratingBarcode = true);
    try {
      final res = await ApiService.generateSettlementBarcode(widget.token);
      setState(() => _isGeneratingBarcode = false);

      if (res['success'] == true) {
        _showBarcodeDialog(res);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(res['message'] ?? 'لا توجد مبالغ لتصفيتها'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } catch (e) {
      setState(() => _isGeneratingBarcode = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('حدث خطأ في الاتصال بالسيرفر'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // 🔥 نافذة عرض الباركود الشاملة (باركود فقط بدون نص)
  void _showBarcodeDialog(Map<String, dynamic> res) {
    final String tokenStr = res['barcode_token'] ?? '';
    final double liability = (res['current_liability'] ?? 0).toDouble();
    final double pendingComp = (res['pending_compensation'] ?? 0).toDouble();
    final double lockedCashback = (res['current_locked_cashback'] ?? res['locked_cashback'] ?? 0).toDouble();
    final double unlockedCashback = (res['current_cashback'] ?? res['unlocked_cashback'] ?? 0).toDouble();
    final double totalApproved = lockedCashback + unlockedCashback;

    // حساب الصافي الحقيقي
    final double netAmount = totalApproved - liability;

    String netText = "";
    Color netColor = Colors.black;
    IconData netIcon = Icons.balance;

    if (netAmount > 0) {
      netText = "المنصة تدفع لك: ${NumberFormat('#,###').format(netAmount)} د.ع";
      netColor = Colors.green;
      netIcon = Icons.arrow_downward;
    } else if (netAmount < 0) {
      netText = "أنت تدفع للمنصة: ${NumberFormat('#,###').format(netAmount.abs())} د.ع";
      netColor = Colors.red;
      netIcon = Icons.arrow_upward;
    } else {
      netText = "الحساب متصافي (0 د.ع)";
      netColor = Colors.indigo;
      netIcon = Icons.check_circle;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          'تصفية الحساب الشاملة',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold, fontSize: 18),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 🔴 الديون للمنصة
              _buildFinancialRow(
                icon: Icons.arrow_downward,
                iconColor: Colors.red,
                label: 'مطلوب منك للمنصة (الذمة):',
                value: liability,
                valueColor: Colors.red,
              ),
              const SizedBox(height: 12),

              // ⏳ التعويضات المعلقة
              if (pendingComp > 0)
                Container(
                  padding: const EdgeInsets.all(10),
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade200),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.hourglass_empty, color: Colors.orange.shade700, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '⏳ لديك ${NumberFormat('#,###').format(pendingComp)} د.ع تعويضات معلقة بانتظار مراجعة التيم ليدر',
                          style: TextStyle(color: Colors.orange.shade900, fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                ),

              // 🔒 التعويضات المقفلة
              if (lockedCashback > 0)
                _buildFinancialRow(
                  icon: Icons.lock,
                  iconColor: Colors.orange,
                  label: 'تعويضات مقفلة (قيد التدقيق):',
                  value: lockedCashback,
                  valueColor: Colors.orange,
                ),

              if (lockedCashback > 0) const SizedBox(height: 8),

              // ✅ التعويضات المفتوحة
              if (unlockedCashback > 0)
                _buildFinancialRow(
                  icon: Icons.check_circle,
                  iconColor: Colors.green,
                  label: 'تعويضات جاهزة:',
                  value: unlockedCashback,
                  valueColor: Colors.green,
                ),

              const Padding(padding: EdgeInsets.symmetric(vertical: 15), child: Divider(thickness: 2)),

              // 🔥 الصافي النهائي
              Container(
                padding: const EdgeInsets.all(15),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [netColor.withOpacity(0.1), netColor.withOpacity(0.05)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(color: netColor.withOpacity(0.3), width: 2),
                ),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(netIcon, color: netColor, size: 24),
                        const SizedBox(width: 8),
                        const Text(
                          'الصافي النهائي:',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.black87),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      netText,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: netColor),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      '(التعويضات المعتمدة - الذمم)',
                      style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 20),

              // ⚠️ تحذير
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.amber.shade200),
                ),
                child: const Text(
                  '⚠️ عند مسح هذا الرمز، سيتم تصفير جميع التعويضات نهائياً وتسوية الحساب!',
                  style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.bold),
                  textAlign: TextAlign.center,
                ),
              ),

              const SizedBox(height: 20),

              // 🎯 QR Code الحقيقي فقط (بدون أي نص تحته)
              const Text(
                '📱 امسح هذا الرمز من تطبيق التيم ليدر:',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.black87),
              ),
              const SizedBox(height: 15),

              // ✅ الباركود الفعلي فقط (مُكبر لسهولة المسح وبدون أخطاء)
              Container(
                padding: const EdgeInsets.all(15),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(color: Colors.indigo, width: 3),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.indigo.withOpacity(0.2),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: QrImageView(
                  data: tokenStr,
                  version: QrVersions.auto,
                  size: 250, // حجم مثالي للمسح
                  backgroundColor: Colors.white,
                  // ✅ استخدام الأشكال المدعومة لتجنب أخطاء الكومبايلر
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Color(0xFF1E3C72),
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Color(0xFF2A5298),
                  ),
                ),
              ),

              const SizedBox(height: 15),

              const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.timer, size: 16, color: Colors.redAccent),
                  SizedBox(width: 5),
                  Text(
                    'الرمز صالح لمدة 10 دقائق فقط',
                    style: TextStyle(color: Colors.redAccent, fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: () {
                Navigator.pop(ctx);
                _fetchFinancialProfile();
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.grey.shade200,
                foregroundColor: Colors.black87,
                elevation: 0,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              child: const Text('إغلاق', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }

  // ✅ دالة مساعدة لبناء صف مالي (تعريف واحد فقط لتجنب أخطاء التكرار)
  Widget _buildFinancialRow({
    required IconData icon,
    required Color iconColor,
    required String label,
    required double value,
    required Color valueColor,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(
          children: [
            Icon(icon, color: iconColor, size: 18),
            const SizedBox(width: 8),
            Text(label, style: const TextStyle(color: Colors.grey, fontSize: 13)),
          ],
        ),
        Text(
          '${NumberFormat('#,###').format(value)} د.ع',
          style: TextStyle(fontWeight: FontWeight.bold, color: valueColor, fontSize: 14),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BalanceManager.balanceNotifier,
      builder: (context, balance, child) {
        return RefreshIndicator(
          onRefresh: () async {
            await BalanceManager.refresh();
            await _fetchFinancialProfile();
          },
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: Padding(
              padding: const EdgeInsets.all(20.0),
              child: Column(
                children: [
                  // 1️⃣ المحفظة التشغيلية (النقاط)
                  _buildPointsCard(balance),
                  const SizedBox(height: 25),

                  // 2️⃣ المحافظ المالية الأربع
                  if (_isLoadingFinances)
                    const Padding(padding: EdgeInsets.all(20.0), child: CircularProgressIndicator())
                  else
                    _buildFinancialCards(),

                  const SizedBox(height: 25),

                  // 3️⃣ زر عرض تعويضاتي
                  _buildMyCompensationsButton(),

                  const SizedBox(height: 20),

                  // 4️⃣ زر تصفية الذمة
                  _buildSettlementButton(),

                  const SizedBox(height: 30),

                  // 5️⃣ زر الخروج
                  _buildLogoutButton(),

                  const SizedBox(height: 20),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // 🔥 بطاقة النقاط
  Widget _buildPointsCard(int balance) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(25),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: balance <= 3
              ? [Colors.red.shade400, Colors.red.shade700]
              : [Colors.amber.shade400, Colors.orange.shade600],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.2), blurRadius: 10, offset: const Offset(0, 5))],
      ),
      child: Column(
        children: [
          const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.stars, color: Colors.white, size: 24),
              SizedBox(width: 8),
              Text("رصيد العمل (النقاط)", style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            "$balance",
            style: const TextStyle(fontSize: 45, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          const SizedBox(height: 15),
          ElevatedButton.icon(
            icon: const Icon(Icons.add_circle_outline, color: Colors.white, size: 20),
            label: const Text("شحن النقاط", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            onPressed: () => launchUrl(Uri.parse("https://wa.me/+9647854076931"), mode: LaunchMode.externalApplication),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.white.withOpacity(0.3),
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
          ),
        ],
      ),
    );
  }

  // 🔥 بطاقات المحافظ المالية الأربع
  Widget _buildFinancialCards() {
    return Column(
      children: [
        // الصف الأول: ديون المنصة + التعويضات المعلقة
        Row(
          children: [
            Expanded(
              child: _buildMiniCard(
                icon: Icons.arrow_downward,
                iconColor: Colors.red,
                bgColor: Colors.red.shade50,
                borderColor: Colors.red.shade200,
                title: "مطلوب منك للمنصة",
                value: _liability,
                valueColor: Colors.red,
                subtitle: "ديون (أرباح المنصة)",
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _buildMiniCard(
                icon: Icons.hourglass_empty,
                iconColor: Colors.orange,
                bgColor: Colors.orange.shade50,
                borderColor: Colors.orange.shade200,
                title: "تعويضات معلقة",
                value: _pendingComp,
                valueColor: Colors.orange,
                subtitle: "بانتظار المراجعة",
                showBadge: _pendingComp > 0,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // الصف الثاني: المقفلة + المفتوحة
        Row(
          children: [
            Expanded(
              child: _buildMiniCard(
                icon: Icons.lock,
                iconColor: Colors.amber.shade800,
                bgColor: Colors.amber.shade50,
                borderColor: Colors.amber.shade200,
                title: "تعويضات مقفلة",
                value: _lockedComp,
                valueColor: Colors.amber.shade800,
                subtitle: "قيد التدقيق",
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _buildMiniCard(
                icon: Icons.check_circle,
                iconColor: Colors.green,
                bgColor: Colors.green.shade50,
                borderColor: Colors.green.shade200,
                title: "تعويضات جاهزة",
                value: _unlockedComp,
                valueColor: Colors.green,
                subtitle: "معتمدة",
              ),
            ),
          ],
        ),

        // 🔥 الصافي الكلي
        const SizedBox(height: 15),
        _buildNetAmountCard(),
      ],
    );
  }

  // 🔥 بطاقة الصافي الكلي
  Widget _buildNetAmountCard() {
    final double totalApproved = _lockedComp + _unlockedComp;
    final double netAmount = totalApproved - _liability;

    Color cardColor;
    String title;
    IconData icon;

    if (netAmount > 0) {
      cardColor = Colors.green;
      title = "المنصة تدفع لك";
      icon = Icons.arrow_downward;
    } else if (netAmount < 0) {
      cardColor = Colors.red;
      title = "أنت تدفع للمنصة";
      icon = Icons.arrow_upward;
    } else {
      cardColor = Colors.indigo;
      title = "الحساب متصافي";
      icon = Icons.check_circle;
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [cardColor.withOpacity(0.1), cardColor.withOpacity(0.05)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: cardColor.withOpacity(0.3), width: 2),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: cardColor, size: 24),
              const SizedBox(width: 8),
              Text(
                title,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: cardColor),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            "${NumberFormat('#,###').format(netAmount.abs())} د.ع",
            style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: cardColor),
          ),
          const SizedBox(height: 5),
          Text(
            '(التعويضات المعتمدة - الذمم)',
            style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
          ),
        ],
      ),
    );
  }

  // 🔥 بطاقة صغيرة
  Widget _buildMiniCard({
    required IconData icon,
    required Color iconColor,
    required Color bgColor,
    required Color borderColor,
    required String title,
    required double value,
    required Color valueColor,
    required String subtitle,
    bool showBadge = false,
  }) {
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: borderColor),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 5)],
      ),
      child: Column(
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Icon(icon, color: iconColor, size: 28),
              if (showBadge)
                Positioned(
                  right: -8,
                  top: -8,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(
                      color: Colors.red,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.notifications_active, color: Colors.white, size: 10),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(title, style: const TextStyle(fontSize: 11, color: Colors.grey, fontWeight: FontWeight.bold)),
          const SizedBox(height: 5),
          Text(
            "${NumberFormat('#,###').format(value)}",
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: valueColor),
          ),
          Text(subtitle, style: TextStyle(fontSize: 9, color: valueColor.withOpacity(0.8))),
        ],
      ),
    );
  }

  // 🔥 زر عرض تعويضاتي
  Widget _buildMyCompensationsButton() {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.receipt_long, size: 22),
        label: const Text("عرض تعويضاتي وصور الفواتير", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
        onPressed: () {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => MyCompensationsScreen(token: widget.token),
            ),
          );
        },
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.indigo,
          side: const BorderSide(color: Colors.indigo, width: 2),
          padding: const EdgeInsets.symmetric(vertical: 15),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
    );
  }

  // 🔥 زر تصفية الذمة
  Widget _buildSettlementButton() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: Colors.indigo.shade100, width: 1),
      ),
      child: Column(
        children: [
          const Icon(Icons.handshake, size: 40, color: Colors.indigo),
          const SizedBox(height: 10),
          const Text("تصفية الذمة المالية", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.indigo)),
          const SizedBox(height: 5),
          const Text(
            "لتسديد ما عليك من ديون للمنصة (واستلام تعويضاتك)، قم بتوليد كود التصفية وأعطه للتيم ليدر.",
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 15),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              icon: _isGeneratingBarcode
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white))
                  : const Icon(Icons.qr_code_scanner, color: Colors.white),
              label: const Text("توليد كود التصفية", style: TextStyle(fontSize: 16, color: Colors.white)),
              onPressed: _isGeneratingBarcode ? null : _generateSettlement,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.indigo,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          )
        ],
      ),
    );
  }

  // 🔥 زر الخروج
  Widget _buildLogoutButton() {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.logout),
        label: const Text("تسجيل الخروج"),
        onPressed: widget.onLogout,
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.red,
          side: const BorderSide(color: Colors.red),
          padding: const EdgeInsets.symmetric(vertical: 15),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
    );
  }
}

// =============================================================================
// 🔥 ويدجت مفتاح الاتصال (Online/Offline Toggle)
// =============================================================================
class DriverOnlineToggle extends StatefulWidget {
  final String token;
  const DriverOnlineToggle({super.key, required this.token});

  @override
  State<DriverOnlineToggle> createState() => _DriverOnlineToggleState();
}

class _DriverOnlineToggleState extends State<DriverOnlineToggle> {
  bool _isOnline = true; // الافتراضي متصل
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _checkAndLoadStatus();
  }

  Future<void> _checkAndLoadStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final savedStatus = prefs.getBool('driver_is_online') ?? true;
    final lastToggleTime = prefs.getInt('last_toggle_time') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;

    // ⏱️ مدة 8 ساعات بالميلي ثانية (8 * 60 * 60 * 1000 = 28,800,000)
    const eightHoursInMillis = 28800000;

    // التحقق من مرور 8 ساعات
    if (savedStatus && (now - lastToggleTime > eightHoursInMillis)) {
      // إيقاف تلقائي بعد 8 ساعات
      await prefs.setBool('driver_is_online', false);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = false);

      // إشعار السيرفر بالحالة الجديدة
      await ApiService.toggleDriverOnline(widget.token, false);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('⏱️ تم إيقاف استقبال الطلبات تلقائياً بعد 8 ساعات من العمل'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } else {
      setState(() => _isOnline = savedStatus);
    }
  }

  Future<void> _handleToggle(bool value) async {
    setState(() => _isLoading = true);

    // 1. إرسال الطلب للسيرفر أولاً!
    final res = await ApiService.toggleDriverOnline(widget.token, value);

    setState(() => _isLoading = false);

    // 2. التحقق من السيرفر
    if (res['success'] == true) {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;

      // ✅ حفظ الحالة وتغيير الزر
      await prefs.setBool('driver_is_online', value);
      await prefs.setInt('last_toggle_time', now);
      setState(() => _isOnline = value);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(value ? '✅ أنت متاح الآن لاستقبال الطلبات' : '⏸️ تم إيقاف استقبال الطلبات مؤقتاً'),
            backgroundColor: value ? Colors.green : Colors.grey[700],
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else {
      // ❌ خطأ في السيرفر
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ فشل تغيير الحالة: ${res['message'] ?? 'تأكد من اتصالك بالإنترنت'}'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }
  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 10, offset: const Offset(0, 4)),
        ],
        border: Border.all(
          color: _isOnline ? Colors.green.shade200 : Colors.grey.shade300,
          width: 1.5,
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: _isOnline ? Colors.green.shade50 : Colors.grey.shade100,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  _isOnline ? Icons.wifi : Icons.wifi_off,
                  color: _isOnline ? Colors.green : Colors.grey,
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _isOnline ? 'أنت متصل الآن' : 'غير متاح',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                      color: _isOnline ? Colors.green.shade800 : Colors.grey.shade700,
                    ),
                  ),
                  Text(
                    _isOnline ? 'تستقبل إشعارات الطلبات الجديدة' : 'لن تصلك طلبات حتى تعيد التشغيل',
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                  ),
                ],
              ),
            ],
          ),
          _isLoading
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
              : Switch(
            value: _isOnline,
            onChanged: _handleToggle,
            activeColor: Colors.green,
            activeTrackColor: Colors.green.shade200,
          ),
        ],
      ),
    );
  }
}





// =============================================================================
// 🆕 شاشة تعويضاتي - عرض صور الفواتير وحالة كل تعويض
// =============================================================================
class MyCompensationsScreen extends StatefulWidget {
  final String token;
  const MyCompensationsScreen({super.key, required this.token});
  @override
  State<MyCompensationsScreen> createState() => _MyCompensationsScreenState();
}

class _MyCompensationsScreenState extends State<MyCompensationsScreen> with SingleTickerProviderStateMixin {
  late TabController _tabController;
  bool _isLoadingPending = true;
  bool _isLoadingHistory = true;
  List<dynamic> _pendingOrders = [];
  List<dynamic> _historyOrders = [];
  double _totalPending = 0;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _loadData();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  Future<void> _loadData() async {
    await Future.wait([
      _loadPending(),
      _loadHistory(),
    ]);
  }

  Future<void> _loadPending() async {
    setState(() => _isLoadingPending = true);
    final res = await ApiService.getMyPendingCompensations(widget.token);
    if (mounted) {
      setState(() {
        _isLoadingPending = false;
        if (res['success'] == true) {
          _pendingOrders = res['orders'] ?? [];
          _totalPending = (res['total_pending'] ?? 0).toDouble();
        }
      });
    }
  }

  Future<void> _loadHistory() async {
    setState(() => _isLoadingHistory = true);
    final res = await ApiService.getCompensationHistory(widget.token);
    if (mounted) {
      setState(() {
        _isLoadingHistory = false;
        if (res['success'] == true) {
          _historyOrders = res['history'] ?? [];
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('تعويضاتي', style: TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
        backgroundColor: Colors.indigo,
        foregroundColor: Colors.white,
        bottom: TabBar(
          controller: _tabController,
          labelColor: Colors.white,
          unselectedLabelColor: Colors.white70,
          indicatorColor: Colors.white,
          tabs: [
            Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.hourglass_empty, size: 18),
                  const SizedBox(width: 5),
                  const Text('معلقة'),
                  if (_pendingOrders.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(left: 5),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.red,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${_pendingOrders.length}',
                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                      ),
                    ),
                ],
              ),
            ),
            const Tab(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.history, size: 18),
                  SizedBox(width: 5),
                  Text('السجل'),
                ],
              ),
            ),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildPendingTab(),
          _buildHistoryTab(),
        ],
      ),
    );
  }

  Widget _buildPendingTab() {
    if (_isLoadingPending) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_pendingOrders.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.check_circle_outline, size: 80, color: Colors.green.shade300),
            const SizedBox(height: 20),
            const Text(
              'لا توجد تعويضات معلقة',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.green),
            ),
            const SizedBox(height: 10),
            const Text(
              'جميع تعويضاتك تمت مراجعتها',
              style: TextStyle(color: Colors.grey),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _loadPending,
      child: Column(
        children: [
          // بطاقة الإجمالي
          Container(
            width: double.infinity,
            margin: const EdgeInsets.all(15),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [Colors.orange.shade400, Colors.deepOrange.shade600],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(15),
              boxShadow: [
                BoxShadow(color: Colors.orange.withOpacity(0.3), blurRadius: 10, offset: const Offset(0, 5))
              ],
            ),
            child: Column(
              children: [
                const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.hourglass_empty, color: Colors.white, size: 24),
                    SizedBox(width: 8),
                    Text('إجمالي التعويضات المعلقة', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '${NumberFormat('#,###').format(_totalPending)} د.ع',
                  style: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold, color: Colors.white),
                ),
                const SizedBox(height: 5),
                Text(
                  '${_pendingOrders.length} طلب بانتظار مراجعة التيم ليدر',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),
          ),

          // القائمة
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 15),
              itemCount: _pendingOrders.length,
              itemBuilder: (context, index) {
                return _buildPendingOrderCard(_pendingOrders[index]);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPendingOrderCard(Map<String, dynamic> order) {
    final String orderId = order['order_id']?.toString() ?? '';
    final String sourceOrderId = order['source_order_id']?.toString() ?? '';
    final double discount = (order['discount_amount'] ?? 0).toDouble();
    final String receiptUrl = order['receipt_url']?.toString() ?? '';
    final String orderDate = order['order_date']?.toString() ?? '';
    final String pendingSince = order['pending_since']?.toString() ?? '';
    final String pickup = order['pickup_location']?.toString() ?? '';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 3,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // الرأس
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.orange.shade200),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.hourglass_empty, color: Colors.orange.shade700, size: 16),
                      const SizedBox(width: 5),
                      Text(
                        'معلق',
                        style: TextStyle(color: Colors.orange.shade900, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Text(
                  '#$sourceOrderId',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // المبلغ
            Row(
              children: [
                Icon(Icons.account_balance_wallet, color: Colors.green, size: 20),
                const SizedBox(width: 8),
                Text(
                  'قيمة الخصم:',
                  style: TextStyle(color: Colors.grey.shade700, fontSize: 13),
                ),
                const Spacer(),
                Text(
                  '${NumberFormat('#,###').format(discount)} د.ع',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.green),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // المطعم
            if (pickup.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.store, color: Colors.indigo, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pickup,
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),

            const SizedBox(height: 8),

            // التاريخ
            if (pendingSince.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.access_time, color: Colors.grey, size: 16),
                  const SizedBox(width: 8),
                  Text(
                    'معلق منذ: $pendingSince',
                    style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                  ),
                ],
              ),

            const Divider(height: 20),

            // صورة الفاتورة
            if (receiptUrl.isNotEmpty)
              InkWell(
                onTap: () => _showFullImage(receiptUrl),
                child: Container(
                  width: double.infinity,
                  height: 150,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.network(
                      receiptUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stackTrace) {
                        return Container(
                          color: Colors.grey.shade200,
                          child: const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.broken_image, size: 40, color: Colors.grey),
                                SizedBox(height: 8),
                                Text('فشل تحميل الصورة', style: TextStyle(color: Colors.grey)),
                              ],
                            ),
                          ),
                        );
                      },
                      loadingBuilder: (context, child, loadingProgress) {
                        if (loadingProgress == null) return child;
                        return const Center(child: CircularProgressIndicator());
                      },
                    ),
                  ),
                ),
              )
            else
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(15),
                decoration: BoxDecoration(
                  color: Colors.grey.shade100,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.image_not_supported, color: Colors.grey),
                    SizedBox(width: 8),
                    Text('لا توجد صورة للفاتورة', style: TextStyle(color: Colors.grey)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryTab() {
    if (_isLoadingHistory) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_historyOrders.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.history, size: 80, color: Colors.grey.shade300),
            const SizedBox(height: 20),
            const Text(
              'لا يوجد سجل تعويضات',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.grey),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _loadHistory,
      child: ListView.builder(
        padding: const EdgeInsets.all(15),
        itemCount: _historyOrders.length,
        itemBuilder: (context, index) {
          return _buildHistoryOrderCard(_historyOrders[index]);
        },
      ),
    );
  }

  Widget _buildHistoryOrderCard(Map<String, dynamic> order) {
    final String orderId = order['order_id']?.toString() ?? '';
    final String sourceOrderId = order['source_order_id']?.toString() ?? '';
    final double discount = (order['discount_amount'] ?? 0).toDouble();
    final String receiptUrl = order['receipt_url']?.toString() ?? '';
    final String status = order['status']?.toString() ?? '';
    final String processedAt = order['processed_at']?.toString() ?? '';
    final String? reason = order['reason']?.toString();

    // 🔥🔥🔥 التعديل الجذري: دعم الحالات الثلاث (معتمد، مرفوض، مُصفّى) 🔥🔥🔥
    final bool isApproved = status == 'approved';
    final bool isSettled = status == 'settled';
    final bool isRejected = status == 'rejected';

    Color statusColor;
    IconData statusIcon;
    String statusText;

    if (isApproved) {
      statusColor = Colors.green;
      statusIcon = Icons.check_circle;
      statusText = 'معتمد ✅';
    } else if (isSettled) {
      statusColor = Colors.blue.shade700;
      statusIcon = Icons.handshake;
      statusText = 'مُصفّى (تسوية شاملة) 🤝';
    } else {
      statusColor = Colors.red;
      statusIcon = Icons.cancel;
      statusText = 'مرفوض ❌';
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(15),
        side: BorderSide(color: statusColor.withOpacity(0.3), width: 1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // الرأس (حالة الطلب)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: statusColor.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: statusColor.withOpacity(0.3)),
                  ),
                  child: Row(
                    children: [
                      Icon(statusIcon, color: statusColor, size: 16),
                      const SizedBox(width: 5),
                      Text(
                        statusText,
                        style: TextStyle(color: statusColor, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Text(
                  '#$sourceOrderId',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // المبلغ
            Row(
              children: [
                Icon(Icons.account_balance_wallet, color: statusColor, size: 20),
                const SizedBox(width: 8),
                Text(
                  'قيمة الخصم:',
                  style: TextStyle(color: Colors.grey.shade700, fontSize: 13),
                ),
                const Spacer(),
                Text(
                  '${NumberFormat('#,###').format(discount)} د.ع',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: statusColor),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // تاريخ المعالجة
            if (processedAt.isNotEmpty)
              Row(
                children: [
                  Icon(Icons.event, color: Colors.grey, size: 16),
                  const SizedBox(width: 8),
                  Text(
                    'تمت المعالجة: $processedAt',
                    style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                  ),
                ],
              ),

            // 🔥 سبب الرفض (يظهر فقط إذا كان مرفوضاً)
            if (isRejected && reason != null && reason.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.red.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.info_outline, color: Colors.red.shade700, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'سبب الرفض:',
                            style: TextStyle(color: Colors.red.shade900, fontWeight: FontWeight.bold, fontSize: 12),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            reason,
                            style: TextStyle(color: Colors.red.shade800, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // 🔥 رسالة التصفية (تظهر فقط إذا كان مُصفّى بالتسوية)
            if (isSettled) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.blue.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.handshake, color: Colors.blue.shade700, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'تمت التصفية الشاملة للحساب بواسطة التيم ليدر.',
                        style: TextStyle(color: Colors.blue.shade900, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // صورة الفاتورة (صغيرة)
            if (receiptUrl.isNotEmpty) ...[
              const SizedBox(height: 10),
              InkWell(
                onTap: () => _showFullImage(receiptUrl),
                child: Container(
                  width: double.infinity,
                  height: 100,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.network(
                      receiptUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stackTrace) {
                        return Container(
                          color: Colors.grey.shade200,
                          child: const Icon(Icons.broken_image, color: Colors.grey),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
  void _showFullImage(String url) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        child: Stack(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(15),
              child: InteractiveViewer(
                child: Image.network(
                  url,
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stackTrace) {
                    return Container(
                      color: Colors.grey.shade200,
                      child: const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.broken_image, size: 60, color: Colors.grey),
                            SizedBox(height: 10),
                            Text('فشل تحميل الصورة', style: TextStyle(color: Colors.grey)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            Positioned(
              top: 10,
              right: 10,
              child: CircleAvatar(
                backgroundColor: Colors.black54,
                child: IconButton(
                  icon: const Icon(Icons.close, color: Colors.white),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// =============================================================================
// 💰 EARNINGS TAB (شاشة أرباحي العصرية)
// =============================================================================
class EarningsTab extends StatefulWidget {
  final String token;
  const EarningsTab({super.key, required this.token});

  @override
  State<EarningsTab> createState() => _EarningsTabState();
}

class _EarningsTabState extends State<EarningsTab> {
  bool _isLoading = true;
  double _todayEarnings = 0;
  int _todayTrips = 0;
  double _totalEarnings = 0;
  int _totalTrips = 0;

  @override
  void initState() {
    super.initState();
    _fetchEarnings();
  }

  Future<void> _fetchEarnings() async {
    setState(() => _isLoading = true);
    final res = await ApiService.getDriverEarnings(widget.token);
    if (mounted) {
      setState(() {
        _isLoading = false;
        if (res['success'] == true) {
          _todayEarnings = (res['today_earnings'] ?? 0).toDouble();
          _todayTrips = res['today_trips'] ?? 0;
          _totalEarnings = (res['total_earnings'] ?? 0).toDouble();
          _totalTrips = res['total_trips'] ?? 0;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _fetchEarnings,
      child: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 🔥🔥🔥 البطاقة الجديدة: أدائي ومنافساتي 🎯
            _buildPerformanceEntryCard(context),
            const SizedBox(height: 20),

            // 📅 بطاقة أرباح اليوم (مميزة)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(25),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF00c6ff), Color(0xFF0072ff)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(25),
                boxShadow: [
                  BoxShadow(
                      color: Colors.blue.withOpacity(0.3),
                      blurRadius: 15,
                      offset: const Offset(0, 8))
                ],
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: const [
                      Icon(Icons.today, color: Colors.white, size: 24),
                      SizedBox(width: 8),
                      Text("أرباح اليوم (الصافية)",
                          style: TextStyle(
                              color: Colors.white,
                              fontSize: 18,
                              fontWeight: FontWeight.bold)),
                    ],
                  ),
                  const SizedBox(height: 15),
                  Text(
                    "${NumberFormat('#,###').format(_todayEarnings)}",
                    style: const TextStyle(
                        fontSize: 48,
                        fontWeight: FontWeight.bold,
                        color: Colors.white),
                  ),
                  const Text("دينار عراقي",
                      style: TextStyle(
                          color: Colors.white70, fontSize: 16)),
                  const Padding(
                      padding: EdgeInsets.symmetric(vertical: 15),
                      child:
                      Divider(color: Colors.white30, thickness: 1)),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text("الرحلات المكتملة اليوم:",
                          style: TextStyle(
                              color: Colors.white, fontSize: 16)),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 15, vertical: 5),
                        decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(20)),
                        child: Text("$_todayTrips رحلة",
                            style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 16)),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 30),
            const Text("📊 الإحصائيات الشاملة",
                style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: Colors.indigo)),
            const SizedBox(height: 15),

            // 💰 بطاقة الأرباح الكلية
            Row(
              children: [
                Expanded(
                  child: _buildStatCard(
                    title: "إجمالي الأرباح",
                    value:
                    "${NumberFormat('#,###').format(_totalEarnings)}",
                    unit: "د.ع",
                    icon: Icons.account_balance_wallet,
                    color: Colors.green,
                  ),
                ),
                const SizedBox(width: 15),
                // 🚗 بطاقة الرحلات الكلية
                Expanded(
                  child: _buildStatCard(
                    title: "إجمالي الرحلات",
                    value: "$_totalTrips",
                    unit: "رحلة مكتملة",
                    icon: Icons.local_shipping,
                    color: Colors.orange,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 30),

            // ملاحظة للتوضيح
            Container(
              padding: const EdgeInsets.all(15),
              decoration: BoxDecoration(
                  color: Colors.indigo.shade50,
                  borderRadius: BorderRadius.circular(15),
                  border:
                  Border.all(color: Colors.indigo.shade100)),
              child: Row(
                children: [
                  Icon(Icons.info_outline,
                      color: Colors.indigo.shade400),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      "هذه الأرباح تمثل (أجور التوصيل) الصافية الخاصة بك للطلبات المكتملة فقط.",
                      style: TextStyle(
                          color: Colors.indigo.shade800, fontSize: 13),
                    ),
                  ),
                ],
              ),
            )
          ],
        ),
      ),
    );
  }

  // 🔥🔥🔥 بطاقة الدخول لشاشة الأداء والمنافسات
  Widget _buildPerformanceEntryCard(BuildContext context) {
    return GestureDetector(
      onTap: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => const DriverPerformanceScreen(),
          ),
        );
      },
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            colors: [Color(0xFFFFD700), Color(0xFFFF6F00)],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFFFD700).withOpacity(0.4),
              blurRadius: 15,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.25),
                borderRadius: BorderRadius.circular(15),
              ),
              child: const Icon(Icons.emoji_events,
                  color: Colors.white, size: 32),
            ),
            const SizedBox(width: 15),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const [
                  Text(
                    'أدائي ومنافساتي',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'شاهد ترتيبك، تحدى المنافسين، واربح الجوائز 🏆',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.arrow_back_ios,
                color: Colors.white, size: 20),
          ],
        ),
      ),
    );
  }

  // تصميم البطاقات الصغيرة
  Widget _buildStatCard(
      {required String title,
        required String value,
        required String unit,
        required IconData icon,
        required MaterialColor color}) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withOpacity(0.05),
              blurRadius: 10,
              offset: const Offset(0, 4))
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration:
            BoxDecoration(color: color.shade50, shape: BoxShape.circle),
            child: Icon(icon, color: color.shade600, size: 28),
          ),
          const SizedBox(height: 15),
          Text(title,
              style: TextStyle(
                  color: Colors.grey.shade600,
                  fontSize: 14,
                  fontWeight: FontWeight.bold)),
          const SizedBox(height: 5),
          Text(value,
              style: TextStyle(
                  color: color.shade800,
                  fontSize: 24,
                  fontWeight: FontWeight.bold)),
          Text(unit,
              style: TextStyle(color: Colors.grey.shade500, fontSize: 12)),
        ],
      ),
    );
  }
}
class DriverCallPage extends StatefulWidget {
  final String roomName;
  final String livekitUrl;
  final String token;
  final String customerName;
  final String customerPhone;
  final String orderId;
  final String sourceType;
  final String callUuid; // UUID received from the same /start response as the Apple push

  const DriverCallPage({
    super.key,
    required this.roomName,
    required this.livekitUrl,
    required this.token,
    required this.customerName,
    required this.customerPhone,
    required this.orderId,
    required this.sourceType,
    this.callUuid = '',
  });

  @override
  State<DriverCallPage> createState() => _DriverCallPageState();
}

class _DriverCallPageState extends State<DriverCallPage> {
  Room? _room;
  EventsListener<RoomEvent>? _listener;

  bool _isConnected = false;
  bool _isCustomerConnected = false;
  bool _muted = false;
  bool _speaker = true;
  bool _isEnding = false;
  bool _hasError = false;
  String _errorMessage = '';

  int _callDuration = 0;
  Timer? _durationTimer;
  Timer? _timeoutTimer;

  @override
  void initState() {
    super.initState();
    _initLiveKit();

    // IMPORTANT: 45 seconds is a warning, NOT an automatic hang-up.
    // The previous automatic hang-up could disconnect the driver while
    // CallKit was still ringing or the iPhone was opening its LiveKit room.
    // A real no-answer timeout must be coordinated with iOS CallKit/server.
    _timeoutTimer = Timer(const Duration(seconds: 45), () {
      if (!mounted || _isEnding || _isCustomerConnected) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('الزبون لم يدخل المكالمة بعد؛ يمكنك الانتظار أو إنهاء الاتصال'),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 5),
        ),
      );
      print('⏳ لم يدخل الزبون الغرفة بعد 45 ثانية؛ لم يتم قطع المكالمة');
    });
  }

  void _markCustomerConnected() {
    if (_isEnding || !mounted || _isCustomerConnected) return;
    _timeoutTimer?.cancel();
    setState(() => _isCustomerConnected = true);
    _startDurationTimer();
    print('✅ الزبون دخل غرفة LiveKit - ألغيت مهلة انتظار الرد');
  }

  Future<void> _initLiveKit() async {
    print('📞 بدء اتصال السائق بالغرفة: ${widget.roomName}');
    // Never log a LiveKit JWT: it grants room access.

    final status = await Permission.microphone.request();
    if (_isEnding || !mounted) return;

    if (!status.isGranted) {
      setState(() {
        _hasError = true;
        _errorMessage = 'يرجى منح صلاحية المايكروفون';
      });
      _timeoutTimer?.cancel();
      return;
    }

    try {
      final room = Room();
      _room = room;
      final listener = room.createListener();
      _listener = listener;

      listener.on<ParticipantConnectedEvent>((event) {
        _markCustomerConnected();
      });

      listener.on<TrackSubscribedEvent>((event) {
        if (event.track is AudioTrack) {
          _markCustomerConnected();
        }
      });

      // Matches the customer's Flutter `beytei_call` data message.
      listener.on<DataReceivedEvent>((event) {
        if (_isEnding || event.topic != 'beytei_call') return;
        try {
          final decoded = jsonDecode(utf8.decode(event.data));
          if (decoded is! Map) return;
          if (decoded['action'] != 'call_ended') return;
          if (decoded['room_name']?.toString() != widget.roomName) return;
          print('📴 وصل إشعار إنهاء المكالمة من الزبون');
          unawaited(_finishCall(remoteEnded: true, reason: 'الزبون أنهى المكالمة'));
        } catch (e) {
          print('⚠️ خطأ في قراءة رسالة انتهاء المكالمة: $e');
        }
      });

      listener.on<ParticipantDisconnectedEvent>((event) {
        if (_isEnding) return;
        print('📴 خرج الزبون من غرفة LiveKit');
        unawaited(_finishCall(remoteEnded: true, reason: 'الزبون أنهى المكالمة'));
      });

      listener.on<RoomDisconnectedEvent>((event) {
        if (_isEnding) return;
        print('📴 انقطع الاتصال بغرفة LiveKit: ${event.reason}');
        unawaited(_finishCall(remoteEnded: true, reason: 'انقطع الاتصال'));
      });

      await room.connect(
        widget.livekitUrl,
        widget.token,
        roomOptions: const RoomOptions(
          adaptiveStream: true,
          dynacast: true,
        ),
      );

      if (_isEnding || !mounted) {
        // The screen may have closed while connect() was in flight.
        try { await room.disconnect(); } catch (_) {}
        return;
      }

      setState(() => _isConnected = true);
      if (room.remoteParticipants.isNotEmpty) {
        _markCustomerConnected();
      }

      await room.localParticipant?.setMicrophoneEnabled(true);
      if (_isEnding) {
        try { await room.localParticipant?.setMicrophoneEnabled(false); } catch (_) {}
      }
      print('✅ السائق اتصل بـ LiveKit وفعّل الميكروفون');
    } catch (e) {
      print('❌ فشل اتصال LiveKit للسائق: $e');
      if (mounted && !_isEnding) {
        _timeoutTimer?.cancel();
        setState(() {
          _hasError = true;
          _errorMessage = 'فشل الاتصال: $e';
        });
      }
    }
  }

  void _startDurationTimer() {
    if (_durationTimer?.isActive == true || _isEnding) return;
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && !_isEnding && _isCustomerConnected) {
        setState(() => _callDuration++);
      }
    });
  }

  String _formatDuration(int seconds) {
    final minutes = seconds ~/ 60;
    final secs = seconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  Future<void> _toggleMute() async {
    if (_isEnding) return;
    setState(() => _muted = !_muted);
    try {
      await _room?.localParticipant?.setMicrophoneEnabled(!_muted);
    } catch (e) {
      print('⚠️ فشل تغيير الميكروفون: $e');
    }
  }

  Future<void> _toggleSpeaker() async {
    if (_isEnding) return;
    setState(() => _speaker = !_speaker);
    try {
      await Hardware.instance.setSpeakerphoneOn(_speaker);
    } catch (e) {
      print('⚠️ فشل تغيير السماعة: $e');
    }
  }

  // Existing backend routes: /cancel before answer, /end after connection.
  // A separate native iOS cancellation mechanism is still needed to stop
  // a *ringing, unanswered* CallKit screen reliably on the customer phone.
  Future<void> _sendCallStateToServer({required bool wasConnected}) async {
    try {
      final route = wasConnected ? 'end' : 'cancel';
      final response = await http.post(
        Uri.parse('https://re.beytei.com/wp-json/beytei-calls/v1/$route'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'secret_key': 'BEYTEI_SECURE_2025',
          'order_id': widget.orderId,
          'uuid': widget.callUuid,
          'channel_name': widget.roomName,
          'duration': _callDuration,
        }),
      ).timeout(const Duration(seconds: 5));
      print('📡 Call $route: HTTP ${response.statusCode} | ${response.body}');
      if (response.statusCode != 200) {
        print('⚠️ السيرفر رفض إنهاء/إلغاء المكالمة؛ تحقق من UUID والحالة');
      }
    } catch (e) {
      print('⚠️ تعذر تسجيل انتهاء المكالمة في السيرفر: $e');
    }
  }

  Future<void> _releaseCallResources(
      Room? room,
      EventsListener<RoomEvent>? listener,
      ) async {
    try { await room?.localParticipant?.setMicrophoneEnabled(false); }
    catch (e) { print('⚠️ تعذر إيقاف الميكروفون: $e'); }

    try { await listener?.dispose(); }
    catch (e) { print('⚠️ خطأ في تحرير مستمع LiveKit: $e'); }

    try { await room?.disconnect(); }
    catch (e) { print('⚠️ خطأ في مغادرة LiveKit: $e'); }

    try { await room?.dispose(); }
    catch (e) { print('⚠️ خطأ تحرير غرفة LiveKit: $e'); }
  }

  Future<void> _finishCall({
    required bool remoteEnded,
    String reason = '',
  }) async {
    if (_isEnding) return;
    _isEnding = true;

    final bool wasConnected = _isCustomerConnected;
    _timeoutTimer?.cancel();
    _durationTimer?.cancel();
    _timeoutTimer = null;
    _durationTimer = null;

    final room = _room;
    final listener = _listener;
    _room = null;
    _listener = null;

    print('📴 إغلاق مكالمة السائق: $reason (remoteEnded=$remoteEnded)');

    // Notify customer before disconnecting; reliable data only works once
    // both peers have joined LiveKit.  Keep it short for responsive UI.
    if (!remoteEnded && wasConnected && room?.localParticipant != null) {
      try {
        await room!.localParticipant!.publishData(
          utf8.encode(jsonEncode({
            'action': 'call_ended',
            'room_name': widget.roomName,
            'order_id': widget.orderId,
          })),
          reliable: true,
          topic: 'beytei_call',
        ).timeout(const Duration(milliseconds: 1500));
        print('✅ أرسلت إشارة نهاية المكالمة إلى الزبون');
      } catch (e) {
        print('⚠️ تعذر إرسال إشارة إنهاء المكالمة عبر LiveKit: $e');
      }
    }

    // Always disconnect the microphone and dispose room resources.
    // Do not wait for this to finish before removing the visible screen.
    unawaited(_releaseCallResources(room, listener));

    // Server records call end; for unanswered calls it requests ring cancel.
    // Customer-triggered ending is also recorded, without sending cancel.
    if (!remoteEnded || wasConnected) {
      unawaited(_sendCallStateToServer(wasConnected: wasConnected));
    }

    if (mounted) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      if (remoteEnded && messenger != null) {
        messenger.showSnackBar(SnackBar(
          content: Text(reason.isEmpty ? 'انتهت المكالمة' : reason),
          duration: const Duration(seconds: 3),
        ));
      }
    }
  }

  Future<void> _endCall() => _finishCall(remoteEnded: false, reason: 'إنهاء من السائق');

  @override
  void dispose() {
    _timeoutTimer?.cancel();
    _durationTimer?.cancel();

    // dispose() must NEVER call Navigator.pop() or _endCall().
    if (!_isEnding) {
      _isEnding = true;
      final room = _room;
      final listener = _listener;
      _room = null;
      _listener = null;
      unawaited(_releaseCallResources(room, listener));
    }
    super.dispose();
  }

  String getCallStatusText() {
    if (_isEnding) return 'جاري إنهاء المكالمة...';
    if (_hasError) return _errorMessage;
    if (_isCustomerConnected) return 'متصل الآن 🟢';
    if (_isConnected) return 'يرن عند الزبون... 🔵';
    return 'جاري الاتصال بالسيرفر... ⏳';
  }

  @override
  Widget build(BuildContext context) {
    return WillPopScope(
      onWillPop: () async {
        _endCall();
        return false;
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF0F2027),
        body: SafeArea(
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(icon: const Icon(Icons.arrow_back, color: Colors.white), onPressed: _endCall),
                    Text(_formatDuration(_callDuration), style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
                    IconButton(
                      icon: Icon(_speaker ? Icons.volume_up : Icons.volume_off, color: _speaker ? Colors.green : Colors.white70, size: 28),
                      onPressed: _toggleSpeaker,
                    ),
                  ],
                ),
              ),
              const Spacer(flex: 2),
              Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.2),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white.withOpacity(0.5), width: 2),
                    ),
                    child: CircleAvatar(
                      radius: 70,
                      backgroundColor: Colors.grey.shade800,
                      child: const Icon(Icons.person, size: 70, color: Colors.white70),
                    ),
                  ),
                  const SizedBox(height: 25),
                  Text(widget.customerName, style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: Colors.white)),
                  const SizedBox(height: 8),
                  Text(widget.customerPhone, style: const TextStyle(fontSize: 18, color: Colors.white70)),
                  const SizedBox(height: 20),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
                    decoration: BoxDecoration(
                      color: _hasError ? Colors.red.withOpacity(0.2) : (_isCustomerConnected ? Colors.green.withOpacity(0.2) : Colors.blue.withOpacity(0.2)),
                      borderRadius: BorderRadius.circular(25),
                      border: Border.all(
                        color: _hasError ? Colors.red : (_isCustomerConnected ? Colors.green : Colors.blue),
                        width: 1.5,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _hasError ? Icons.error : (_isCustomerConnected ? Icons.check_circle : Icons.access_time),
                          color: _hasError ? Colors.red : (_isCustomerConnected ? Colors.green : Colors.blue),
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        // ✅ الإصلاح الثاني: استخدام Flexible لمنع كسر الشاشة عند ظهور خطأ طويل
                        Flexible(
                          child: Text(
                            getCallStatusText(),
                            style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w500),
                            maxLines: 2,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const Spacer(flex: 3),
              Container(
                padding: const EdgeInsets.only(bottom: 40, top: 25),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.35),
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(35)),
                  boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.3), blurRadius: 15, spreadRadius: 5)],
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          onTap: _toggleMute,
                          child: Container(
                            padding: const EdgeInsets.all(22),
                            decoration: BoxDecoration(
                              color: _muted ? Colors.red.withOpacity(0.2) : Colors.white10,
                              shape: BoxShape.circle,
                              border: Border.all(color: _muted ? Colors.red : Colors.white70, width: 1.5),
                            ),
                            child: Icon(_muted ? Icons.mic_off : Icons.mic, color: _muted ? Colors.red : Colors.white, size: 30),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(_muted ? "إلغاء الكتم" : "كتم", style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w500)),
                      ],
                    ),
                    GestureDetector(
                      onTap: _endCall,
                      child: Container(
                        padding: const EdgeInsets.all(28),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.shade400,
                          shape: BoxShape.circle,
                          boxShadow: [BoxShadow(color: Colors.red.withOpacity(0.4), blurRadius: 20, spreadRadius: 5)],
                        ),
                        child: const Icon(Icons.call_end, color: Colors.white, size: 38),
                      ),
                    ),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GestureDetector(
                          onTap: _toggleSpeaker,
                          child: Container(
                            padding: const EdgeInsets.all(22),
                            decoration: BoxDecoration(
                              color: _speaker ? Colors.green.withOpacity(0.2) : Colors.white10,
                              shape: BoxShape.circle,
                              border: Border.all(color: _speaker ? Colors.green : Colors.white70, width: 1.5),
                            ),
                            child: Icon(_speaker ? Icons.volume_up : Icons.volume_down, color: _speaker ? Colors.green : Colors.white, size: 30),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(_speaker ? "إيقاف السماعة" : "تفعيل السماعة", style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w500)),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
