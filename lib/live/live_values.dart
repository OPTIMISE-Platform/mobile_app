/*
 * Copyright 2026 InfAI (CC SES)
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 *  Unless required by applicable law or agreed to in writing, software
 *  distributed under the License is distributed on an "AS IS" BASIS,
 *  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 *  See the License for the specific language governing permissions and
 *  limitations under the License.
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:logger/logger.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/live/client_certificate.dart';
import 'package:mobile_app/live/conversion/converter.dart';
import 'package:mobile_app/live/mqtt_connection.dart';
import 'package:mobile_app/live/raw_output.dart';
import 'package:mobile_app/live/raw_value_source.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/device_search_filter.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/mgw.dart';
import 'package:mobile_app/models/protocol.dart';
import 'package:mobile_app/models/service.dart';
import 'package:mobile_app/native_pipe.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/devices.dart';
import 'package:mobile_app/services/mgw/gateway_host.dart';
import 'package:mobile_app/services/protocols.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/characteristic_conversion.dart';
import 'package:mobile_app/widgets/tabs/sensors/switch_commands.dart';

/// What [LiveValues.watch] returns; [release] gives the device back.
class LiveHandle {
  final void Function() _release;
  bool _released = false;

  LiveHandle._(this._release);

  /// A handle that runs [release] once, for tests of the views.
  @visibleForTesting
  LiveHandle.forTest(void Function() release) : _release = release;

  /// Releasing twice does nothing.
  void release() {
    if (_released) return;
    _released = true;
    _release();
  }
}

/// A live source a view wants but has had no connection to for
/// [LiveValues.outageAfter]: the platform when [gatewayName] is null, else the
/// paired gateway of that name.
typedef LiveOutage = ({String routeKey, String? gatewayName});

/// Keeps the readings of the watched devices current from MQTT events.
///
/// A device behind a paired gateway is read from that gateway's broker
/// (`event/<local_id>/+`), every other from the platform
/// (`event/<owner_id>/<local_id>/+`). Subscriptions are counted per device, a
/// connection exists while one of its devices is watched, and all of them are
/// closed while the app is in the background.
class LiveValues with WidgetsBindingObserver {
  static final instance = LiveValues();

  static final _logger = Logger(printer: SimplePrinter());

  /// Metadata key of a cloud event that carries the time the platform received it.
  static const timestampKey = 'timestamp_rfc3339nano';

  /// The protocol segment a gateway event's payload belongs to.
  static const mgwPayloadSegment = 'data';

  final DateTime Function() _now;
  final Future<({String certPem, String keyPem})?> Function() _certificate;
  final SecurityContext Function(String certPem, String keyPem) _contextOf;
  final Future<({String username, String password})?> Function(String pairingId) _gatewayLogin;
  final Future<String> Function([String suffix]) _clientId;
  final ({String host, int port})? Function() _cloudEndpoint;
  final Future<Protocol?> Function(String id) _protocol;
  final Future<DeviceInstance?> Function(String id) _deviceById;
  Duration _linger;

  /// How long a connection stays up after its last device was released. A
  /// list that reloads drops all its rows for a moment; within this time their
  /// new rows find the connection still up instead of opening a new one and
  /// missing the events in between. Below [outageAfter], so a lingering
  /// connection never shows as an outage.
  static const linger = Duration(seconds: 5);

  /// The parameters are the seams of the tests; the app uses [instance].
  @visibleForTesting
  LiveValues({
    DateTime Function()? now,
    Future<({String certPem, String keyPem})?> Function()? certificate,
    SecurityContext Function(String certPem, String keyPem)? contextOf,
    Future<({String username, String password})?> Function(String pairingId)? gatewayLogin,
    Future<String> Function([String suffix])? clientId,
    ({String host, int port})? Function()? cloudEndpoint,
    Future<Protocol?> Function(String id)? protocol,
    Future<DeviceInstance?> Function(String id)? deviceById,
    Duration lingerFor = linger,
  })  : _linger = lingerFor,
        _now = now ?? DateTime.now,
        _certificate = certificate ?? ClientCertificates.current,
        _contextOf = contextOf ?? _realContext,
        _gatewayLogin = gatewayLogin ?? loadMgwBrokerCredentials,
        _clientId = clientId ?? liveClientId,
        _cloudEndpoint = cloudEndpoint ?? (() => parseLiveMqttUrl(cloudBrokerUrl())),
        _protocol = protocol ?? ProtocolsService.getProtocol,
        _deviceById = deviceById ?? _loadDevice;

  /// The live broker of the selected platform. Read on every route decision,
  /// so a platform chosen later applies.
  static String? platformBrokerUrl() =>
      Settings.isInitialized ? Settings.getPlatform()?.liveMqttUrl : null;

  /// Where an instance made without `cloudEndpoint` finds the cloud broker.
  @visibleForTesting
  static String? Function() cloudBrokerUrl = platformBrokerUrl;

  /// From the loaded devices, else fetched once by id.
  static Future<DeviceInstance?> _loadDevice(String id) async {
    for (final device in AppState().devices) {
      if (device.id == id) return device;
    }
    final result = await DevicesService.getDevices(1, 0, DeviceSearchFilter('', deviceIds: [id]), null);
    for (final device in result.devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  static SecurityContext _realContext(String certPem, String keyPem) => SecurityContext(withTrustedRoots: true)
    ..useCertificateChainBytes(utf8.encode(certPem))
    ..usePrivateKeyBytes(utf8.encode(keyPem));

  final _converter = LocalConverter();
  final Map<String, _Watch> _watches = {};
  final Map<String, _Conn> _conns = {};
  final Map<String, Protocol> _protocols = {};
  final Map<String, Future<Protocol?>> _protocolLoads = {};
  final Map<String, DateTime> _protocolFailures = {};
  bool _observing = false;
  bool _paused = false;
  String? _account;

  /// How long a wanted connection may be down before it counts as an outage.
  /// Covers a first connect and a reconnect after a short drop.
  static const outageAfter = Duration(seconds: 10);

  final _outages = ValueNotifier<List<LiveOutage>>(const []);

  /// The sources whose connection a view wants and has been down for
  /// [outageAfter], the platform first. Empty while the app is paused.
  ValueListenable<List<LiveOutage>> get outages => _outages;

  /// Sets [outages] directly, for tests of the banner.
  @visibleForTesting
  set outagesForTest(List<LiveOutage> value) => _outages.value = value;

  /// Sets the linger of this instance; widget tests use [Duration.zero], which
  /// closes a connection at its last release.
  @visibleForTesting
  set lingerForTest(Duration value) => _linger = value;

  /// Whether a connection of [routeKey] exists; for tests and diagnostics.
  @visibleForTesting
  bool hasConnection(String routeKey) => _conns.containsKey(routeKey);

  /// Route key of the cloud connection.
  static const cloudRoute = 'cloud';

  /// Route key of the connection to the gateway [pairingId].
  static String gatewayRoute(String pairingId) => 'gateway:$pairingId';

  /// Counts one more view of [device]; the first one subscribes, as soon as
  /// the device can be reached (a paired gateway, or the cloud of a platform
  /// with a live broker).
  LiveHandle watch(DeviceInstance device) {
    _checkAccount();
    final watch = _acquire(device);
    watch.objects[device] = (watch.objects[device] ?? 0) + 1;
    return LiveHandle._(() {
      final left = (watch.objects[device] ?? 1) - 1;
      if (left > 0) {
        watch.objects[device] = left;
        return;
      }
      watch.objects.remove(device);
      _unwatch(watch);
    });
  }

  /// Calls [onValue] with every reading of the value that [source] names, as
  /// the platform's `raw-value` endpoint would return it (converted to the
  /// source's target characteristic), and the time of the message.
  ///
  /// The device is looked up and its type ensured first, which takes a moment;
  /// releasing the handle before that is done subscribes nothing. The device
  /// shares the subscription of [watch].
  LiveHandle watchRaw(RawValueSource source, void Function(dynamic value, DateTime time) onValue) {
    _checkAccount();
    var released = false;
    _Watch? watch;
    _RawListener? listener;
    unawaited(() async {
      try {
        final device = await _deviceById(source.deviceId);
        if (released || device == null) return;
        await AppState().ensureDeviceTypes([device.device_type_id]);
        if (released) return;
        _checkAccount();
        final acquired = _acquire(device);
        watch = acquired;
        listener = _RawListener(source, onValue);
        acquired.raws.add(listener!);
      } catch (e) {
        _logger.d('Live: raw value source not watched (${e.runtimeType})');
      }
    }());
    return LiveHandle._(() {
      released = true;
      final w = watch, l = listener;
      if (w == null || l == null) return;
      w.raws.remove(l);
      _unwatch(w);
    });
  }

  /// The watch of [device], created and routed when it is the first. A device
  /// without a route (no paired gateway yet, cloud off) is watched anyway and
  /// subscribed once [_rerouteAll] finds one.
  _Watch _acquire(DeviceInstance device) {
    final existing = _watches[device.id];
    if (existing != null) return existing;
    _ensureObserver();
    final watch = _Watch(device);
    _watches[device.id] = watch;
    _route(watch);
    return watch;
  }

  /// Ends [watch] when nothing uses it any more.
  void _unwatch(_Watch watch) {
    // A watch that is gone (account change) has nothing to give back.
    if (_watches[watch.deviceId] != watch) return;
    if (watch.objects.isNotEmpty || watch.raws.isNotEmpty) return;
    _watches.remove(watch.deviceId);
    _leaveRoute(watch);
  }

  /// Subscribes [watch] where its device can be reached now, leaving the
  /// route it had: the paired gateways are only known a while after start, and
  /// a gateway can become reachable or unreachable while a view is open.
  void _route(_Watch watch) {
    final route = _routeOf(watch.device);
    if (route?.key == watch.routeKey && route?.topic == watch.topic) return;
    _leaveRoute(watch);
    if (route == null) return;
    watch.routeKey = route.key;
    watch.topic = route.topic;
    final conn = _conns[route.key] ?? _open(route);
    if (conn.idle != null) {
      conn.idle!.cancel();
      conn.idle = null;
      // An outage that started before it went idle counts from now on again.
      if (conn.connection.state != LiveConnectionState.connected) _down(conn);
    }
    conn.connection.subscribe(route.topic);
  }

  void _leaveRoute(_Watch watch) {
    final key = watch.routeKey, topic = watch.topic;
    watch.routeKey = null;
    watch.topic = null;
    if (key == null || topic == null) return;
    final conn = _conns[key];
    if (conn == null) return;
    conn.connection.unsubscribe(topic);
    if (!_watches.values.any((w) => w.routeKey == key)) _idle(conn);
  }

  /// [conn] has no device left: closed after [_linger] unless one comes back.
  /// Not an outage meanwhile, since no view wants it.
  void _idle(_Conn conn) {
    if (_linger == Duration.zero) {
      _close(conn);
      return;
    }
    if (conn.idle != null) return;
    _clearOutage(conn);
    _publishOutages();
    conn.idle = Timer(_linger, () {
      conn.idle = null;
      _close(conn);
    });
  }

  void _rerouteAll() {
    for (final watch in _watches.values.toList()) {
      _route(watch);
    }
  }

  /// The broker login of the gateway [pairingId] was stored: its connection, if
  /// one is wanted and not up, reconnects with it now instead of after the
  /// retry delay. One that is up keeps running.
  void gatewayLoginChanged(String pairingId) {
    final conn = _conns[gatewayRoute(pairingId)];
    if (conn == null || conn.closed || _paused) return;
    if (conn.connection.state == LiveConnectionState.connected) return;
    _connect(conn);
  }

  /// Drops every connection and subscription; call when the signed-in account
  /// changes. The next [watch] uses the new account's certificate.
  void accountChanged() {
    for (final conn in _conns.values.toList()) {
      _close(conn);
    }
    _watches.clear();
    _account = null;
  }

  void _checkAccount() {
    final account = Settings.getAccount();
    if (_account != null && account != _account) accountChanged();
  }

  void _ensureObserver() {
    if (_observing) return;
    WidgetsBinding.instance.addObserver(this);
    // AppState notifies when networks and their paired gateways change.
    AppState().addListener(_rerouteAll);
    _observing = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
        _paused = true;
        for (final conn in _conns.values) {
          conn.retry?.cancel();
          conn.retry = null;
          conn.connection.disconnect();
          _clearOutage(conn);
        }
        _publishOutages();
      case AppLifecycleState.resumed:
        _paused = false;
        _checkAccount();
        _rerouteAll();
        for (final conn in _conns.values.toList()) {
          _down(conn);
          _connect(conn);
        }
      default:
        break;
    }
  }

  _Route? _routeOf(DeviceInstance device) {
    final gateway = device.network?.localGateways?.firstOrNull;
    if (gateway != null && gateway.ip.isNotEmpty) {
      return _Route(gatewayRoute(gateway.pairingId), 'event/${device.local_id}/+', gateway);
    }
    if (_cloudEndpoint() == null) return null;
    return _Route(cloudRoute, 'event/${device.owner_id}/${device.local_id}/+', null);
  }

  _Conn _open(_Route route) {
    _account ??= Settings.getAccount();
    final conn = _Conn(route, LiveConnection.factory());
    conn.messageSub = conn.connection.messages.listen((m) => _onMessage(conn, m.$1, m.$2));
    conn.stateSub = conn.connection.states.listen((s) {
      _logger.d('Live ${route.key}: ${s.name}');
      s == LiveConnectionState.connected ? _up(conn) : _down(conn);
    });
    _conns[route.key] = conn;
    _down(conn);
    if (!_paused) _connect(conn);
    return conn;
  }

  void _close(_Conn conn) {
    conn.closed = true;
    conn.idle?.cancel();
    conn.idle = null;
    conn.retry?.cancel();
    conn.messageSub?.cancel();
    conn.stateSub?.cancel();
    conn.connection.disconnect();
    if (identical(_conns[conn.route.key], conn)) _conns.remove(conn.route.key);
    _clearOutage(conn);
    _publishOutages();
  }

  // ---- outages -----------------------------------------------------------

  /// [conn] has no connection: an outage once it stays so for [outageAfter].
  /// Not while paused, when no connection is wanted.
  void _down(_Conn conn) {
    if (conn.closed || _paused || conn.idle != null || conn.outage || conn.downTimer != null) return;
    conn.downTimer = Timer(outageAfter, () {
      conn.downTimer = null;
      if (conn.closed || _paused || conn.idle != null) return;
      conn.outage = true;
      _logger.d('Live ${conn.route.key}: no connection for ${outageAfter.inSeconds} s');
      _publishOutages();
    });
  }

  void _up(_Conn conn) {
    _clearOutage(conn);
    _publishOutages();
  }

  static void _clearOutage(_Conn conn) {
    conn.downTimer?.cancel();
    conn.downTimer = null;
    conn.outage = false;
  }

  void _publishOutages() {
    final outages = <LiveOutage>[
      for (final conn in _conns.values)
        if (conn.outage) (routeKey: conn.route.key, gatewayName: _nameOf(conn.route.gateway)),
    ]..sort((a, b) => (a.gatewayName ?? '').compareTo(b.gatewayName ?? ''));
    if (listEquals(outages, _outages.value)) return;
    _outages.value = List.unmodifiable(outages);
  }

  /// As the gateway list shows it.
  static String? _nameOf(MGW? gateway) {
    if (gateway == null) return null;
    for (final name in [gateway.mDNSServiceName, gateway.hostname, gateway.ip]) {
      if (name.isNotEmpty) return name;
    }
    return 'gateway';
  }

  /// Parameters for the next attempt of [route]; null when the cloud
  /// certificate is not available.
  Future<LiveConnectParams?> _paramsOf(_Route route) async {
    final gateway = route.gateway;
    if (gateway != null) {
      final login = await _gatewayLogin(gateway.pairingId);
      return (context: null, username: login?.username, password: login?.password);
    }
    final cert = await _certificate();
    if (cert == null) return null;
    return (context: _contextOf(cert.certPem, cert.keyPem), username: null, password: null);
  }

  Future<void> _connect(_Conn conn) async {
    conn.retry?.cancel();
    conn.retry = null;
    try {
      // Not on a presumed session: it may turn out to have no credentials,
      // and the reads of the certificate would queue ahead of Auth's read of
      // them in the secure storage, which answers one call at a time.
      await Auth().presumptionSettled;
      if (conn.closed || _paused) return;
      final params = await _paramsOf(conn.route);
      if (conn.closed || _paused) return;
      if (params == null) {
        _logger.d('Live ${conn.route.key}: no client certificate yet');
        conn.retry = Timer(LiveConnection.backoff(conn.failures++), () => _connect(conn));
        return;
      }
      final endpoint = conn.route.gateway != null
          ? (host: gatewaySocketHost(conn.route.gateway!.ip), port: mgwBrokerPort)
          : _cloudEndpoint();
      if (endpoint == null) return;
      final clientId = await _clientId(conn.route.gateway?.pairingId ?? '');
      if (conn.closed || _paused) return;
      conn.failures = 0;
      // Subscribed before connecting: the connection takes them along on every
      // reconnect of its own.
      for (final watch in _watches.values) {
        final topic = watch.topic;
        if (watch.routeKey == conn.route.key && topic != null) conn.connection.subscribe(topic);
      }
      await conn.connection.connect(
        endpoint.host,
        endpoint.port,
        context: params.context,
        username: params.username,
        password: params.password,
        clientId: clientId,
        refresh: () async => (await _paramsOf(conn.route)) ?? (throw StateError('no certificate')),
      );
    } catch (e) {
      _logger.d('Live ${conn.route.key}: could not connect (${e.runtimeType})');
      // A failing context or store is retried like a missing certificate.
      if (!conn.closed && !_paused) {
        conn.retry?.cancel();
        conn.retry = Timer(LiveConnection.backoff(conn.failures++), () => _connect(conn));
      }
    }
  }

  // ---- messages ----------------------------------------------------------

  Future<void> _onMessage(_Conn conn, String topic, Uint8List payload) async {
    try {
      await _handle(conn, topic, payload);
    } catch (e) {
      _logger.d('Live ${conn.route.key}: message dropped (${e.runtimeType})');
    }
  }

  Future<void> _handle(_Conn conn, String topic, Uint8List payload) async {
    final parts = topic.split('/');
    final cloud = conn.route.gateway == null;
    if (parts.isEmpty || parts.first != 'event' || parts.length != (cloud ? 4 : 3)) return;
    final localId = cloud ? parts[2] : parts[1];
    final serviceLocalId = parts.last;

    _Watch? watch;
    for (final w in _watches.values) {
      if (w.routeKey != conn.route.key || w.localId != localId) continue;
      if (cloud && w.ownerId != parts[1]) continue;
      watch = w;
      break;
    }
    if (watch == null) return;
    final type = AppState().deviceTypes[watch.typeId];
    if (type == null) return;
    Service? service;
    for (final s in type.services) {
      if (s.local_id == serviceLocalId) {
        service = s;
        break;
      }
    }
    if (service == null) return;

    final protocol = _protocols[service.protocol_id] ?? await _loadProtocol(service.protocol_id);
    if (protocol == null) return;
    // The view may have gone while the protocol loaded.
    if (_watches[watch.deviceId] != watch) return;

    final decoded = _decode(cloud, protocol, payload);
    if (decoded == null) return;
    final time = decoded.time ?? _now();
    for (final object in watch.objects.keys.toList()) {
      _apply(object, service, protocol, decoded.segments, time);
    }
    for (final raw in watch.raws.toList()) {
      if (raw.source.serviceId != service.id) continue;
      _applyRaw(raw, service, protocol, decoded.segments, time);
    }
  }

  Future<Protocol?> _loadProtocol(String id) {
    final failed = _protocolFailures[id];
    if (failed != null && _now().difference(failed) < const Duration(seconds: 30)) {
      return Future.value(null);
    }
    return _protocolLoads.putIfAbsent(id, () async {
      try {
        final protocol = await _protocol(id);
        if (protocol == null) {
          _protocolFailures[id] = _now();
        } else {
          _protocols[id] = protocol;
        }
        return protocol;
      } catch (e) {
        _protocolFailures[id] = _now();
        return null;
      } finally {
        _protocolLoads.remove(id);
      }
    });
  }

  ({Map<String, String> segments, DateTime? time})? _decode(bool cloud, Protocol protocol, Uint8List payload) {
    if (!cloud) {
      // A gateway event is what the platform receives as the segment "data":
      // the cloud connector forwards it as {"data": <payload>}
      // (mgw-device-cloud-connector, handler/message_hdl/device_event.go).
      return (
        segments: {mgwPayloadSegment: utf8.decode(payload, allowMalformed: true)},
        time: null,
      );
    }
    final json = jsonDecode(utf8.decode(payload));
    if (json is! Map) return null;
    DateTime? time;
    final segments = <String, String>{};
    json.forEach((key, value) {
      if (key == timestampKey) {
        time = value is String ? _parseTime(value) : null;
      } else if (key is String) {
        segments[key] = value is String ? value : jsonEncode(value);
      }
    });
    return (segments: segments, time: time);
  }

  /// RFC 3339 with up to nanoseconds; Dart reads microseconds.
  static DateTime? _parseTime(String value) =>
      DateTime.tryParse(value.replaceFirstMapped(RegExp(r'(\.\d{6})\d+'), (m) => m.group(1)!));

  void _apply(DeviceInstance device, Service service, Protocol protocol, Map<String, String> segments, DateTime time) {
    var changed = false;
    for (final state in device.states) {
      if (state.serviceId != service.id) continue;
      if (state.isControlling || state.transitioning || SwitchCommands.isRunning(state)) continue;
      final path = state.path;
      if (path == null) continue;
      final extracted = extractValue(service, protocol, segments, path);
      if (extracted == null) {
        _logger.d('Live: no value at $path');
        continue;
      }
      final value = _toPreferred(state, extracted.value, extracted.characteristicId);
      if (value == null) continue;
      // The setter first: it bumps valueWrites, which keeps a time that arrives
      // late from a load (device_mixin.loadMissingStateTimes) off this value,
      // and it clears the time that belonged to the old value.
      state.value = value.value;
      state.lastMessageTime = time;
      NativePipe.handleDeviceStateUpdate(state);
      changed = true;
    }
    if (changed) device.notifyStateChanged();
  }

  void _applyRaw(_RawListener raw, Service service, Protocol protocol, Map<String, String> segments, DateTime time) {
    final source = raw.source;
    final extracted = extractValue(service, protocol, segments, source.column);
    if (extracted == null) return;
    var value = extracted.value;
    if (!_finite(value)) return;
    final target = source.targetCharacteristicId;
    if (target != null && target.isNotEmpty && target != extracted.characteristicId) {
      final from = extracted.characteristicId;
      if (from == null) return;
      final conceptId = source.conceptId ?? AppState().platformFunctions[extracted.functionId]?.concept_id;
      final converted = _convert(value, from, target, conceptId);
      if (converted == null) return;
      value = converted.value;
      if (!_finite(value)) return;
    }
    try {
      raw.onValue(value, time);
    } catch (e) {
      _logger.d('Live: raw value listener failed (${e.runtimeType})');
    }
  }

  static bool _finite(dynamic value) => value is! num || value.isFinite;

  /// The value in the characteristic the user chose for the function of
  /// [state], else in the concept's base characteristic, the one a command
  /// answer without a characteristic is in; null (not wrapped) when [value] is
  /// not finite, or a conversion to the chosen characteristic fails or is not
  /// finite. A failed conversion to the base keeps [value].
  ({dynamic value})? _toPreferred(DeviceState state, dynamic value, String? from) {
    if (!_finite(value)) return null;
    final preferred = Settings.getFunctionPreferredCharacteristicId(state.functionId);
    final target = preferred ?? baseCharacteristicIdOf(state.functionId);
    // An unknown concept, or a variable without a characteristic and no
    // preference, leaves nothing to convert between.
    if (target == null || target == from || (from == null && preferred == null)) return (value: value);
    if (from == null) {
      _logger.d('Live: ${state.functionId} has no characteristic to convert from');
      return null;
    }
    final conceptId = AppState().platformFunctions[state.functionId]?.concept_id;
    final converted = _convert(value, from, target, conceptId);
    if (converted == null || !_finite(converted.value)) {
      // Without a preference the base conversion is only a courtesy: keep the raw value.
      return preferred == null ? (value: value) : null;
    }
    return converted;
  }

  ({dynamic value})? _convert(dynamic value, String from, String to, String? conceptId) {
    final conversions = conceptId == null ? null : AppState().concepts[conceptId]?.conversions;
    try {
      return (
        value: _converter.convert(
          value,
          from,
          to,
          extensions: [
            for (final c in conversions ?? const [])
              ConversionEdge(
                  from: c.from, to: c.to, distance: c.distance, formula: c.formula, placeholderName: c.placeholder_name),
          ],
        ),
      );
    } on ConversionException catch (e) {
      _logger.d('Live: not converted to $to ($e)');
      return null;
    }
  }
}

class _Route {
  final String key;
  final String topic;

  /// Null for the cloud.
  final MGW? gateway;

  _Route(this.key, this.topic, this.gateway);
}

class _RawListener {
  final RawValueSource source;
  final void Function(dynamic value, DateTime time) onValue;

  _RawListener(this.source, this.onValue);
}

/// The views of one device. Views can hold different [DeviceInstance] objects
/// of it, since a reload replaces them, so each object is counted on its own
/// and every one of them gets the live values. Raw listeners
/// ([LiveValues.watchRaw]) share the subscription.
class _Watch {
  /// The object the watch was made for; it answers the route questions.
  final DeviceInstance device;
  final String deviceId;
  final String localId;
  final String ownerId;
  final String typeId;

  /// The current route; null while the device cannot be reached live.
  String? routeKey;
  String? topic;
  final Map<DeviceInstance, int> objects = Map.identity();
  final List<_RawListener> raws = [];

  _Watch(this.device)
      : deviceId = device.id,
        localId = device.local_id,
        ownerId = device.owner_id,
        typeId = device.device_type_id;
}

class _Conn {
  final _Route route;
  final LiveConnection connection;
  StreamSubscription<(String, Uint8List)>? messageSub;
  StreamSubscription<LiveConnectionState>? stateSub;
  Timer? retry;
  int failures = 0;
  bool closed = false;

  /// Runs while no device uses the connection, until it is closed.
  Timer? idle;

  /// Runs while the connection is wanted but down, until it counts as an
  /// [outage].
  Timer? downTimer;
  bool outage = false;

  _Conn(this.route, this.connection);
}
