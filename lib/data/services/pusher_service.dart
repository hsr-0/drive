import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:get/get.dart';
import 'package:ovoride_driver/core/helper/string_format_helper.dart';
import 'package:ovoride_driver/core/utils/method.dart';
import 'package:ovoride_driver/core/utils/url_container.dart';
import 'package:ovoride_driver/data/model/global/response_model/response_model.dart';
import 'package:ovoride_driver/data/services/api_client.dart';
import 'package:pusher_channels_flutter/pusher_channels_flutter.dart';

class PusherManager {
  static final PusherManager _instance = PusherManager._internal();
  factory PusherManager() => _instance;
  PusherManager._internal();

  final ApiClient apiClient = ApiClient(sharedPreferences: Get.find());
  final PusherChannelsFlutter pusher = PusherChannelsFlutter.getInstance();
  final List<void Function(PusherEvent)> _listeners = [];

  WebSocket? _socket;
  String? _privateAccount;
  int _session = 0;

  void _ensureTaxiChannel(String channel) {
    final id = RegExp(r'^private-rider-(?:driver|rider|user)-(\d+)$').firstMatch(channel)?.group(1);
    if (id == null) return;
    final account = 'private-rider-driver-$id';
    if (_privateAccount == account) return;
    _privateAccount = account;
    _socket?.close();
    unawaited(_listenTaxi(account, ++_session));
  }

  Future<void> _listenTaxi(String channel, int session) async {
    const base = '${UrlContainer.baseUrl}driver/driver';
    while (session == _session && _listeners.isNotEmpty) {
      WebSocket? socket;
      try {
        apiClient.initToken();
        if (apiClient.token.isEmpty) break;
        final headers = {'Authorization': '${apiClient.tokenType} ${apiClient.token}', 'Accept': 'application/json'};
        final config = await http.get(Uri.parse('$base/realtime-config'), headers: headers).timeout(const Duration(seconds: 8));
        if (config.statusCode != 200) break;
        final settings = jsonDecode(config.body)['data'];
        if (settings?['enabled'] != true || settings['tls'] != true || session != _session) break;
        final uri = Uri(scheme: 'wss', host: settings['host'], port: settings['port'], pathSegments: ['app', settings['key']],
          queryParameters: {'protocol':'7','client':'beytei','version':'2'});
        socket = await WebSocket.connect(uri.toString()).timeout(const Duration(seconds: 10));
        if (session != _session) break;
        _socket = socket;
        socket.pingInterval = const Duration(seconds: 30);
        await for (final raw in socket) {
          if (session != _session) break;
          final event = jsonDecode(raw as String);
          final name = event['event'];
          if (name == 'pusher:connection_established') {
            final socketId = jsonDecode(event['data'])['socket_id'];
            final auth = await http.post(Uri.parse('$base/reverb/auth'), headers: headers,
              body: {'channel_name': channel, 'socket_id': socketId.toString()}).timeout(const Duration(seconds: 8));
            if (auth.statusCode != 200 || session != _session) break;
            socket.add(jsonEncode({'event':'pusher:subscribe','data':{'channel':channel,'auth':jsonDecode(auth.body)['auth']}}));
          } else if (name == 'pusher:ping') {
            socket.add(jsonEncode({'event':'pusher:pong','data':{}}));
          } else if (event['channel'] == channel && name is String && !name.startsWith('pusher')) {
            final payload = event['data'];
            _dispatchEvent(PusherEvent(channelName: channel, eventName: name, data: payload is String ? payload : jsonEncode(payload)));
          }
        }
      } catch (_) {
        // Firebase and the existing ride refresh stay available between connections.
      } finally {
        await socket?.close();
        if (identical(socket, _socket)) _socket = null;
      }
      if (session == _session) await Future<void>.delayed(const Duration(seconds: 5));
    }
    if (session == _session) _privateAccount = null;
  }

  bool _isConnecting = false;
  String _channelName = "";

  Future<void> init(String channelName) async {
    _ensureTaxiChannel(channelName);
    if (_isConnecting) return;
    _isConnecting = true;
    _channelName = channelName;

    final apiKey = apiClient.getPushConfig().appKey ?? "";
    final cluster = apiClient.getPushConfig().cluster ?? "";

    await _disconnect();

    await pusher.init(
      apiKey: apiKey,
      cluster: cluster,
      onConnectionStateChange: _onConnectionStateChange,
      onEvent: _dispatchEvent,
      onError: (msg, code, e) => printE("❌ Pusher Error: $msg"),
      onSubscriptionError: (msg, e) => printE("⚠️ Sub Error: $msg"),
      onSubscriptionSucceeded: (channel, data) => printX("✅ Subscribed: $channel"),
      onAuthorizer: onAuthorizer,
      onDecryptionFailure: (_, __) {},
      onMemberAdded: (_, __) {},
      onMemberRemoved: (_, __) {},
    );

    await _connect(channelName);
    _isConnecting = false;
  }

  Future<void> _connect(String channelName) async {
    if (isConnected()) {
      await _subscribe(channelName);
      return;
    }

    for (int i = 0; i < 3; i++) {
      try {
        printX("🔌 Connecting... (${i + 1}/3)");
        await pusher.connect();
        await Future.delayed(const Duration(seconds: 2));

        if (isConnected()) {
          printX("✅ Connected");
          await _subscribe(channelName);
          return;
        }
      } catch (e) {
        printE("⚠️ Connect failed: $e");
        if (i < 2) await Future.delayed(const Duration(seconds: 3));
      }
    }
    printE("❌ Connection failed");
  }

  Future<void> _subscribe(String channelName) async {
    if (pusher.getChannel(channelName) != null) {
      printX("✅ Already subscribed");
      return;
    }
    try {
      await pusher.subscribe(channelName: channelName);
    } catch (e) {
      printE("⚠️ Subscribe error: $e");
    }
  }

  Future<void> _disconnect() async {
    try {
      if (pusher.connectionState.toLowerCase() != 'disconnected') {
        await pusher.disconnect();
      }
    } catch (_) {}
  }

  void _onConnectionStateChange(String current, String previous) {
    printX("🔁 State: $previous → $current");
    if (current.toLowerCase() == 'disconnected' && previous.toLowerCase() == 'connected' && !_isConnecting) {
      Future.delayed(const Duration(seconds: 3), () {
        if (!isConnected() && !_isConnecting) _connect(_channelName);
      });
    }
  }

  String? _lastEvent;
  DateTime? _lastEventAt;

  void _dispatchEvent(PusherEvent event) {
    final signature = '${event.channelName}:${event.eventName}:${event.data}';
    final now = DateTime.now();
    if (_lastEvent == signature && _lastEventAt != null && now.difference(_lastEventAt!).inSeconds < 2) return;
    _lastEvent = signature;
    _lastEventAt = now;
    for (var listener in _listeners) {
      listener(event);
    }
  }

  void addListener(void Function(PusherEvent) listener) {
    if (!_listeners.contains(listener)) _listeners.add(listener);
  }

  void removeListener(void Function(PusherEvent) listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) {
      ++_session;
      _privateAccount = null;
      _socket?.close();
    }
  }

  bool isConnected() => pusher.connectionState.toLowerCase() == 'connected';

  Future<void> checkAndInitIfNeeded(String channelName) async {
    _ensureTaxiChannel(channelName);
    if (_isConnecting) return;

    if (!isConnected()) {
      await init(channelName);
    } else if (pusher.getChannel(channelName) == null) {
      await _subscribe(channelName);
    }
  }

  Future<Map<String, dynamic>?> onAuthorizer(
    String channelName,
    String socketId,
    options,
  ) async {
    try {
      String authUrl = "${UrlContainer.baseUrl}${UrlContainer.pusherAuthenticate}$socketId/$channelName";
      ResponseModel response = await apiClient.request(
        authUrl,
        Method.postMethod,
        null,
        passHeader: true,
      );
      if (response.statusCode == 200) return response.responseJson;
    } catch (e) {
      printE("Auth error: $e");
    }
    return null;
  }
}
