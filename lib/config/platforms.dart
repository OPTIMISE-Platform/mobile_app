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

/// A backend the app can sign in to, chosen on the login screen.
class PlatformConfig {
  const PlatformConfig({
    required this.id,
    required this.name,
    required this.apiUrl,
    required this.keycloakUrl,
    required this.realm,
    required this.clientId,
    required this.liveMqttUrl,
    required this.logoAsset,
    String? logoAssetDark,
    this.formerApiUrls = const [],
    this.formerKeycloakUrls = const [],
  }) : logoAssetDark = logoAssetDark ?? logoAsset;

  /// Stored in the settings and part of the account key; never change it.
  final String id;
  final String name;
  final String apiUrl;
  final String keycloakUrl;
  final String realm;
  final String clientId;

  /// The broker of the platform's live values (`ssl://host:port`); null when
  /// the platform offers none.
  final String? liveMqttUrl;

  /// The wordmark shown on the platform choice, and the variant for dark
  /// surfaces (the same file when the mark reads on both).
  final String logoAsset;
  final String logoAssetDark;

  /// Addresses the platform had before. Sessions issued there are refreshed
  /// and revoked there, and URLs the platform made then still point there.
  final List<String> formerApiUrls;
  final List<String> formerKeycloakUrls;

  /// [apiUrl] and [formerApiUrls].
  List<String> get knownApiUrls => [apiUrl, ...formerApiUrls];

  /// [keycloakUrl] and [formerKeycloakUrls].
  List<String> get knownKeycloakUrls => [keycloakUrl, ...formerKeycloakUrls];

  /// The APIs a token of this platform may go to with [configured] in use:
  /// all known ones while it is one of them, else only the override.
  List<String> apiServers(String? configured) =>
      _servers(configured, knownApiUrls);

  /// The auth servers as [apiServers] the APIs.
  List<String> authServers(String? configured) =>
      _servers(configured, knownKeycloakUrls);

  static List<String> _servers(String? configured, List<String> known) {
    if (configured == null) return const [];
    return known.any((url) => sameServer(url, configured))
        ? [configured, ...known]
        : [configured];
  }

  /// Whether [a] and [b] name the same server: scheme, host, port and path
  /// alike, trailing slashes aside.
  static bool sameServer(String? a, String? b) {
    final server = _serverOf(a);
    return server != null && server == _serverOf(b);
  }

  static ({String scheme, String host, int port, String path})? _serverOf(
      String? url) {
    final uri = url == null ? null : Uri.tryParse(url.trim());
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return null;
    var path = uri.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return (
      scheme: uri.scheme.toLowerCase(),
      host: uri.host.toLowerCase(),
      port: uri.port,
      path: path,
    );
  }

  /// [apiUrl] without scheme and without the `api.` prefix, for display.
  String get host {
    final host = Uri.parse(apiUrl).host;
    return host.startsWith('api.') ? host.substring(4) : host;
  }

  static const optimise = PlatformConfig(
    id: 'optimise',
    name: 'OPTIMISE',
    apiUrl: 'https://api.senergy-platform.de',
    keycloakUrl: 'https://auth.senergy-platform.de',
    realm: 'master',
    clientId: 'optimise_app',
    liveMqttUrl: 'ssl://certconnector.senergy-platform.de:28888',
    logoAsset: 'assets/platforms/optimise.svg',
    logoAssetDark: 'assets/platforms/optimise_dark.svg',
    formerApiUrls: ['https://api.senergy.infai.org'],
    formerKeycloakUrls: ['https://auth.senergy.infai.org'],
  );

  static const smartador = PlatformConfig(
    id: 'smartador',
    name: 'smartador',
    apiUrl: 'https://api.smartador.com',
    keycloakUrl: 'https://auth.smartador.com',
    realm: 'master',
    clientId: 'optimise_app',
    liveMqttUrl: 'ssl://certconnector.smartador.com:28888',
    logoAsset: 'assets/platforms/smartador.svg',
  );

  static const all = [optimise, smartador];

  static PlatformConfig? byId(String? id) {
    for (final platform in all) {
      if (platform.id == id) return platform;
    }
    return null;
  }

  /// The per-account key of the user [sub] on this platform. Plain on
  /// [optimise], so installations from before the platform choice keep their
  /// favorites; prefixed elsewhere, so the same sub on two platforms counts as
  /// two accounts.
  String accountKey(String sub) => id == optimise.id ? sub : '$id:$sub';

  /// The platform an [accountKey] was made for. A key without the prefix of
  /// another known platform is a plain sub, on [optimise].
  static PlatformConfig ofAccountKey(String key) {
    final colon = key.indexOf(':');
    if (colon > 0) {
      final platform = byId(key.substring(0, colon));
      if (platform != null && platform.id != optimise.id) return platform;
    }
    return optimise;
  }
}
