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

import 'package:dio/dio.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/services/settings.dart';

/// Which session handed out each bearer token, so that no request carries a
/// token to a host other than its platform's API or auth server, into the
/// HTTP cache of another account, or after its session ended. Every Dio
/// request is checked in `AppHttpClientAdapter`, and before the cache in the
/// clients of `DioFactory`; Auth checks its own refresh and revocation.
abstract final class TokenGuard {
  static final _issued = <String, _Issued>{};

  /// How long a token is remembered past its expiration. One the guard has
  /// forgotten counts as one Auth never handed out, as a test's token does.
  static const _keepExpired = Duration(hours: 1);

  /// Records that the session of [slot] on [platform] handed out [token].
  /// A token whose session ended stays ended.
  static void issued(String token,
      {required String slot,
      required PlatformConfig platform,
      DateTime? expiration}) {
    if (token.isEmpty) return;
    final now = DateTime.now();
    // Ended ones are kept: forgotten, a token would count as a test's again.
    _issued.removeWhere((_, issued) {
      final expiresAt = issued.expiration;
      return !issued.ended &&
          expiresAt != null &&
          now.difference(expiresAt) > _keepExpired;
    });
    if (_issued[token]?.ended ?? false) return;
    _issued[token] = _Issued(slot, platform.id, expiration);
  }

  /// Ends every token [slot] handed out so far: none of them goes out again.
  static void ended(String slot) {
    for (final issued in _issued.values) {
      if (issued.slot == slot) issued.ended = true;
    }
  }

  /// Forgets every token, as a new start does.
  static void clear() => _issued.clear();

  /// Null when [options] may go out; otherwise the cancellation to fail it
  /// with. [cacheSlot] is the slot whose HTTP cache the client reads and
  /// writes, null for a client without one.
  static DioException? refusal(RequestOptions options, {String? cacheSlot}) {
    final token = _bearerOf(options.headers);
    if (token == null) return null;
    final issued = _issued[token];
    // Not handed out by Auth in this run: a test's fixed token.
    if (issued == null) return null;
    if (issued.ended) {
      return AccountChangedException.cancel(
          options, "The session of this token has ended");
    }
    if (cacheSlot != null && cacheSlot != issued.slot) {
      return AccountChangedException.cancel(
          options, "The token belongs to another account than this cache");
    }
    if (!_allowed(issued.platformId, options.uri)) {
      return AccountChangedException.cancel(
          options, "The token belongs to another platform than this host");
    }
    return null;
  }

  /// Whether a token of [platform] may go to [endpoint], a request to its
  /// auth server.
  static bool allowsAuthCall(PlatformConfig platform, Uri endpoint) =>
      authServerOf(platform, endpoint) != null;

  /// The auth server of [platform] at the origin of [endpoint]: the configured
  /// one, else one of [PlatformConfig.knownKeycloakUrls]. Null for any other
  /// origin.
  static String? authServerOf(PlatformConfig platform, Uri? endpoint) {
    final target = _originOf(endpoint);
    if (target == null) return null;
    for (final url in [
      _configured(() => Settings.getKeycloakUrl(platform)),
      ...platform.knownKeycloakUrls,
    ]) {
      if (url != null && _originOf(Uri.tryParse(url)) == target) return url;
    }
    return null;
  }

  /// The configured API and auth server of the platform, and the addresses it
  /// has or had by default: URLs it made before a move still point there.
  static bool _allowed(String platformId, Uri uri) {
    final platform = PlatformConfig.byId(platformId);
    final target = _originOf(uri);
    if (platform == null || target == null) return false;
    return [
      _configured(() => Settings.getApiUrl(platform)),
      _configured(() => Settings.getKeycloakUrl(platform)),
      ...platform.knownApiUrls,
      ...platform.knownKeycloakUrls,
    ].any((url) => url != null && _originOf(Uri.tryParse(url)) == target);
  }

  /// Null when the settings cannot be read.
  static String? _configured(String? Function() read) {
    try {
      return read();
    } catch (_) {
      return null;
    }
  }

  static ({String scheme, String host, int port})? _originOf(Uri? uri) {
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return null;
    return (
      scheme: uri.scheme.toLowerCase(),
      host: uri.host.toLowerCase(),
      port: uri.port
    );
  }

  static String? _bearerOf(Map<String, dynamic> headers) {
    for (final MapEntry(:key, :value) in headers.entries) {
      if (key.toLowerCase() != 'authorization' || value is! String) continue;
      final parts = value.trim().split(RegExp(r'\s+'));
      if (parts.length == 2 && parts[0].toLowerCase() == 'bearer') {
        return parts[1];
      }
    }
    return null;
  }
}

class _Issued {
  _Issued(this.slot, this.platformId, this.expiration);

  final String slot;
  final String platformId;
  final DateTime? expiration;
  bool ended = false;
}
