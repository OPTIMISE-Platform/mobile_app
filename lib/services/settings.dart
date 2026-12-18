/*
 * Copyright 2022 InfAI (CC SES)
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

import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:hive/hive.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/settings_exception.dart';
import 'package:mobile_app/models/sensor_pin.dart';
import 'package:mobile_app/models/sensor_tab.dart';
import 'package:mobile_app/models/smart_service.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/shared/value_change_style.dart';
import 'package:path_provider/path_provider.dart';

class Settings {
  static bool isInitialized = false;

  static const _boxName = "settings.box";
  static Box<String>? _box;

  /// The marks that describe the content of the Android secure storage's
  /// file. In a box of their own, which the manifest's backup rules leave out
  /// like that file: restored without it, they would describe a file that is
  /// not there.
  static const _secureStorageMarksBoxName = "secure_storage_marks.box";
  static Box<String>? _marks;

  static const _themeKey = "theme";
  static const _defaultTheme = "";
  static String _currentThemeValue = "";

  static const _themeColorKey = "theme_color";
  static const _defaultThemeColor = "";
  static String _currentThemeColorValue = "";

  static const _displayedFractionDigitsKey = "displayed_fraction_digits";
  static const _defaultDisplayedFractionDigits = 2;
  static int _currentDisplayedFractionDigits = 0;

  // Per account under the prefix; the unkeyed keys are what an earlier
  // version stored for everyone, moved to the first account that reads them.
  static const _smartServiceDashboardsKeyPrefix = "smart_service_dashboards_";
  static const _legacySmartServiceDashboardsKey = "smart_service_dashboards";

  // Superseded by the sensor tabs; moved like the unkeyed tabs.
  static const _pinnedSensorsKey = "pinned_sensors";

  static const _sensorTabsKeyPrefix = "sensor_tabs_";
  static const _legacySensorTabsKey = "sensor_tabs";

  static const _initialTabKey = "initial_tab";

  static const _valueChangeStyleKey = "value_change_style";

  static const _hapticFeedBackEnabledKey = "haptic_feedback_enabled";

  static const _functionPreferredCharacteristicKeyPrefix = "functionPreferredCharacteristic_";

  static const _cacheUpdatedAtPrefix = "cacheUpdated_";

  static const _keycloakUrlKey = "keycloak_url";
  static const _keycloakRedirectKey = "keycloak_redirect";
  static const _apiUrlKey = "api_url";

  /// The platform shown on the login screen. An earlier version kept the
  /// choice under the legacy key.
  static const _loginPlatformKey = "login_platform";
  static const _legacyPlatformKey = "platform";

  static const _localModeKey = "local_mode";

  static const _filterModeKey = "filter_mode";

  static const _preReleaseModeKey = "preRelease_mode";

  static const _accountKey = "account";

  static const _favoriteDevicesKeyPrefix = "favorite_devices_";
  static const _favoriteGroupsKeyPrefix = "favorite_groups_";

  static const _favoritesMovedKey = "favorites_moved_off_cache";

  static const _deviceGroupsCachedWithAspectListsKey = "device_groups_cached_with_aspect_lists";

  static const _accountWipePendingKey = "account_wipe_pending";
  static const _fcmTokenDeletionPendingKey = "fcm_token_deletion_pending";

  static const _credentialsStoredKey = "auth_credentials_stored";

  static const _secureStorageCheckStoredKey = "secure_storage_check_stored";
  static const _secureStorageCheckFailuresKey = "secure_storage_check_failures";
  static const _secureStorageResetPendingKey = "secure_storage_reset_pending";

  static const _secureStorageMarkKeys = [
    _credentialsStoredKey,
    _secureStorageCheckStoredKey,
    _secureStorageCheckFailuresKey,
    _secureStorageResetPendingKey,
  ];

  static checkInit() {
    if (!isInitialized) {
      throw SettingsNotInitializedException();
    }
  }

  static init() async {
    if (!isInitialized) {
      Hive.init((await getApplicationDocumentsDirectory()).path);
      _box = await Hive.openBox<String>(_boxName);
      _marks = await Hive.openBox<String>(_secureStorageMarksBoxName);

      _setDefaults();
      await _migrate();

      isInitialized = true;
    }
  }

  /// Records the slots of an installation from before them and renames the
  /// login platform's key. Never throws: a failed write is retried at the
  /// next start, and the reads fall back to what the account key tells.
  static Future<void> _migrate() async {
    try {
      await AccountRegistry.init(_box!, activeAccount: _box!.get(_accountKey));
    } catch (e, s) {
      ErrorReporter.log('Could not record the account slots', e, s);
    }
    try {
      final legacy = _box!.get(_legacyPlatformKey);
      if (legacy == null) return;
      if (!_box!.containsKey(_loginPlatformKey)) {
        await _box!.put(_loginPlatformKey, legacy);
      }
      await _box!.delete(_legacyPlatformKey);
      await _box!.flush();
    } catch (e, s) {
      ErrorReporter.log('Could not move the login platform', e, s);
    }
  }

  static _setDefaults() {
    _currentThemeValue = _hiveGetWithDefault(_themeKey, _defaultTheme);
    _currentThemeColorValue = _hiveGetWithDefault(_themeColorKey, _defaultThemeColor);
    _currentDisplayedFractionDigits = _hiveGetIntWithDefault(_displayedFractionDigitsKey, _defaultDisplayedFractionDigits);
  }

  static clear() async {
    checkInit();
    await _box?.clear();
    await _marks?.clear();
    _setDefaults();
  }

  static close() async {
    if (isInitialized) {
      await _box?.close();
      _box = null;
      await _marks?.close();
      _marks = null;
      AccountRegistry.close();
      _followed = null;
      _currentThemeValue = "";
      _currentThemeColorValue = "";
      _currentDisplayedFractionDigits = 0;
      isInitialized = false;
    }
  }

  static String _hiveGetWithDefault(String key, String defaultValue) {
    String? result = _box?.get(key, defaultValue: defaultValue);
    if (result == null) {
      return defaultValue;
    }
    return result;
  }

  static int _hiveGetIntWithDefault(String key, int defaultValue) {
    String? resultStr = _box?.get(key);
    if (resultStr == null) {
      return defaultValue;
    }
    int? result = int.tryParse(resultStr);
    if (result == null) {
      return defaultValue;
    }
    return result;
  }

  static String getDefaultTheme() {
    return _defaultTheme;
  }

  static String getTheme() {
    checkInit();
    return _currentThemeValue;
  }

  static setTheme(String theme) async {
    checkInit();
    _currentThemeValue = theme;
    await _box?.put(_themeKey, theme).then((value) => _box?.flush());
  }

  static resetTheme() async {
    checkInit();
    _currentThemeValue = _defaultTheme;
    await _box?.delete(_themeKey).then((value) => _box?.flush());
  }

  static String getDefaultThemeColor() {
    return _defaultThemeColor;
  }

  static String getThemeColor() {
    checkInit();
    return _currentThemeColorValue;
  }

  static setThemeColor(String color) async {
    checkInit();
    _currentThemeColorValue = color;
    await _box?.put(_themeColorKey, color).then((value) => _box?.flush());
  }

  static resetThemeColor() async {
    checkInit();
    _currentThemeColorValue = _defaultThemeColor;
    await _box?.delete(_themeColorKey).then((value) => _box?.flush());
  }

  static int getDefaultDisplayedFractionDigits() {
    return _defaultDisplayedFractionDigits;
  }

  static int getDisplayedFractionDigits() {
    checkInit();
    return _currentDisplayedFractionDigits;
  }

  static setDisplayedFractionDigits(int value) async {
    checkInit();
    _currentDisplayedFractionDigits = value;
    await _box?.put(_displayedFractionDigitsKey, value.toString()).then((v) => _box?.flush());
  }

  /// The dashboards of the signed-in account; empty without one.
  static List<SmartServiceDashboard> getSmartServiceDashboards() {
    checkInit();
    final str = _accountValue(
        _smartServiceDashboardsKeyPrefix, _legacyDashboards);
    if (str == null) return [];
    final List<dynamic> l = json.decode(str);
    return List<SmartServiceDashboard>.generate(l.length, (index) => SmartServiceDashboard.fromJson(l[index]));
  }

  /// A no-op without an account, like the favorites.
  static setSmartServiceDashboards(List<SmartServiceDashboard> dashboards) async {
    checkInit();
    await _setAccountValue(_smartServiceDashboardsKeyPrefix, _legacyDashboards,
        json.encode(dashboards));
  }

  /// The user-defined tabs of the sensors page of the signed-in account, each
  /// with its own pinned values, in display order; empty without an account.
  ///
  /// Migrates the earlier flat `pinned_sensors` list into a single default tab.
  static List<SensorTab> getSensorTabs() {
    checkInit();
    final str = _accountValue(_sensorTabsKeyPrefix, _legacySensorTabs);
    if (str == null) return [];
    try {
      final List<dynamic> l = json.decode(str);
      return List<SensorTab>.generate(
          l.length, (i) => SensorTab.fromJson(l[i] as Map<String, dynamic>));
    } catch (_) {
      return []; // ignore an unreadable/outdated entry rather than breaking the page
    }
  }

  /// A no-op without an account, like the favorites.
  static Future<void> setSensorTabs(List<SensorTab> tabs) async {
    checkInit();
    await _setAccountValue(
        _sensorTabsKeyPrefix, _legacySensorTabs, json.encode(tabs));
  }

  /// The unkeyed sensor tabs first; without them the pre-tabs pins.
  static final Map<String, String? Function(String)> _legacySensorTabs = {
    _legacySensorTabsKey: (v) => v,
    _pinnedSensorsKey: _migratePinnedSensors,
  };

  static final Map<String, String? Function(String)> _legacyDashboards = {
    _legacySmartServiceDashboardsKey: (v) => v,
  };

  /// Reads the pre-tabs `pinned_sensors` list as one "Sensors" tab, encoded
  /// like the tabs; null when it holds none.
  static String? _migratePinnedSensors(String str) {
    try {
      final List<dynamic> l = json.decode(str);
      if (l.isEmpty) return null;
      final pins = List<SensorPin>.generate(
          l.length, (i) => SensorPin.fromJson(l[i] as Map<String, dynamic>));
      return json.encode([
        SensorTab(id: 'migrated', name: 'Sensors', pins: pins),
      ]);
    } catch (_) {
      return null;
    }
  }

  /// Moves the unkeyed sensor tabs and dashboards to the signed-in account.
  /// Called by an account switch before the new key is written: the values
  /// belong to the account that was signed in when they were stored.
  static Future<void> moveLegacyAccountSettings() async {
    checkInit();
    await _resolveAccountValue(_sensorTabsKeyPrefix, _legacySensorTabs).move;
    await _resolveAccountValue(
            _smartServiceDashboardsKeyPrefix, _legacyDashboards)
        .move;
  }

  /// The value under [prefix] for the signed-in account, null without one.
  static String? _accountValue(
      String prefix, Map<String, String? Function(String)> legacy) {
    final resolved = _resolveAccountValue(prefix, legacy);
    resolved.move?.catchError((Object e, StackTrace s) =>
        ErrorReporter.log('Could not move a setting to the account', e, s));
    return resolved.value;
  }

  /// Without a value of its own, the account takes over what the first present
  /// key of [legacy] holds, converted; [move] then stores it under the account
  /// and deletes every legacy key, so no later account inherits it. Hive shows
  /// the new value at once, before [move] completes.
  static ({String? value, Future<void>? move}) _resolveAccountValue(
      String prefix, Map<String, String? Function(String)> legacy) {
    final account = getAccount();
    if (account == null) return (value: null, move: null);
    final key = prefix + account;
    final own = _box!.get(key);
    final present = legacy.keys.where(_box!.containsKey).toList();
    if (present.isEmpty) return (value: own, move: null);
    if (own != null) return (value: own, move: _moveLegacy(null, null, present));
    final taken = legacy[present.first]!(_box!.get(present.first)!);
    return (value: taken, move: _moveLegacy(key, taken, present));
  }

  /// The delete waits for the write, so a failed write loses nothing.
  static Future<void> _moveLegacy(
      String? key, String? value, List<String> legacyKeys) async {
    if (key != null && value != null) await _box!.put(key, value);
    await _box!.deleteAll(legacyKeys);
    await _box!.flush();
  }

  static Future<void> _setAccountValue(String prefix,
      Map<String, String? Function(String)> legacy, String value) async {
    final account = getAccount();
    if (account == null) return;
    // Takes over the legacy value first, or a later account would inherit it.
    await _resolveAccountValue(prefix, legacy).move;
    await _box?.put(prefix + account, value).then((v) => _box?.flush());
  }

  /// The tab (or, for a Locations/Groups/Networks/Classes value, the Devices
  /// segment) opened when the app starts. Defaults to Favorites (tab 0).
  static int getInitialTab() {
    checkInit();
    return int.tryParse(_box!.get(_initialTabKey) ?? '') ?? 0;
  }

  static Future<void> setInitialTab(int index) async {
    checkInit();
    await _box?.put(_initialTabKey, index.toString()).then((v) => _box?.flush());
  }

  /// How a reading marks a new value; [ValueChangeStyle.flash] until chosen.
  static ValueChangeStyle getValueChangeStyle() {
    checkInit();
    return ValueChangeStyle.parse(_box!.get(_valueChangeStyleKey));
  }

  static Future<void> setValueChangeStyle(ValueChangeStyle style) async {
    checkInit();
    await _box?.put(_valueChangeStyleKey, style.name).then((v) => _box?.flush());
  }

  static bool getHapticFeedBackEnabled() {
    checkInit();
    return _box!.get(_hapticFeedBackEnabledKey, defaultValue: "true") == "true";
  }

  static Future<void> setHapticFeedBackEnabled(bool value) {
    checkInit();
    return _box!.put(_hapticFeedBackEnabledKey, value.toString());
  }

  static String? getFunctionPreferredCharacteristicId(String functionId) {
    checkInit();
    return _box!.get(_functionPreferredCharacteristicKeyPrefix + functionId);
  }

  static Future<void> setFunctionPreferredCharacteristicId(String functionId, String? characteristicId) async {
    checkInit();
    if (characteristicId != null) {
      return await _box!.put(_functionPreferredCharacteristicKeyPrefix + functionId, characteristicId).then((value) => _box?.flush());
    } else {
      return await _box!.delete(_functionPreferredCharacteristicKeyPrefix + functionId).then((value) => _box?.flush());
    }
  }

  static Future<void> deleteAllFunctionPreferredCharacteristicIds() async {
    checkInit();
    final futures = _box!.keys.where((e) => (e as String).startsWith(_functionPreferredCharacteristicKeyPrefix)).map((e) => _box!.delete(e));
    return await Future.wait(futures).then((value) => _box?.flush());
  }

  /// The slot of the account in use, whose database the keys below describe
  /// unless a caller names another. The legacy slot while no registry was
  /// ever written, or it cannot be read; null for an account without an
  /// entry otherwise, as after its logout: the legacy database may belong to
  /// another account then, or be deleted.
  static String? activeSlot() {
    checkInit();
    final followed = _followed;
    if (followed != null) return followed.slot;
    final entry = AccountRegistry.entryOf(getAccount());
    if (entry != null) return entry.slot;
    if (!AccountRegistry.exists || !AccountRegistry.readable) {
      return AccountSlots.legacy;
    }
    return null;
  }

  /// Null without a slot: reads give the default, writes do nothing.
  static String? _slotKey(String base, String? slot) {
    final of = slot ?? activeSlot();
    return of == null ? null : AccountSlots.keyOf(base, of);
  }

  static Future<void> setCacheUpdated(String cache, {String? slot}) async {
    checkInit();
    final key = _slotKey(_cacheUpdatedAtPrefix + cache, slot);
    if (key == null) return;
    await _box!.put(key, DateTime.now().millisecondsSinceEpoch.toString());
  }

  static DateTime? getCacheUpdated(String cache, {String? slot}) {
    // return DateTime.fromMillisecondsSinceEpoch(0); // TODO debug ONLY
    checkInit();
    final key = _slotKey(_cacheUpdatedAtPrefix + cache, slot);
    final ms = key == null ? null : _box!.get(key);
    if (ms == null) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(int.parse(ms));
  }

  /// Forgets when each cache of the slot was last refreshed, so the next
  /// [CacheHelper.scheduleCacheUpdates] refills immediately instead of treating
  /// an emptied cache as up to a day fresh. Other slots keep theirs.
  static Future<void> clearCacheUpdated({String? slot}) async {
    checkInit();
    final of = slot ?? activeSlot();
    if (of == null) return;
    final keys = _box!.keys
        .cast<String>()
        .where((e) =>
            e.startsWith(_cacheUpdatedAtPrefix) &&
            AccountSlots.slotOfKey(e) == of)
        .toList();
    await Future.wait(keys.map((e) => _box!.delete(e)));
    await _box?.flush();
  }

  /// The platform of the account in use, from its registry entry, else from
  /// its key; null without an account.
  static PlatformConfig? getPlatform() {
    checkInit();
    final followed = _followed;
    if (followed != null) return followed.platform;
    final account = getAccount();
    if (account == null) return null;
    return AccountRegistry.entryOf(account)?.platform ??
        PlatformConfig.ofAccountKey(account);
  }

  /// The platform shown on the login screen: the one chosen there, else that
  /// of the account in use; null before both.
  static PlatformConfig? getLoginPlatform() {
    checkInit();
    return PlatformConfig.byId(_box!.get(_loginPlatformKey)) ?? getPlatform();
  }

  /// Reads back at once, before the write completed.
  static Future<void> setLoginPlatform(PlatformConfig platform) async {
    checkInit();
    await _box!.put(_loginPlatformKey, platform.id);
    await _box!.flush();
  }

  /// The platform the server settings address when the caller names none.
  static PlatformConfig? _addressedPlatform() =>
      getPlatform() ?? getLoginPlatform();

  /// An override of [platform]'s server under `<base>@<platform id>`. On
  /// optimise the unsuffixed value of an earlier version still counts.
  static String? _serverOverride(String base, PlatformConfig platform) =>
      _box!.get('$base@${platform.id}') ??
      (platform.id == PlatformConfig.optimise.id ? _box!.get(base) : null);

  /// [_serverOverride], unless it names one of the [formerDefaults] of
  /// [platform]: saving the server settings stores the defaults of then.
  static String? _currentOverride(
      String base, PlatformConfig platform, List<String> formerDefaults) {
    final value = _serverOverride(base, platform);
    if (value == null ||
        formerDefaults.any((url) => PlatformConfig.sameServer(url, value))) {
      return null;
    }
    return value;
  }

  /// Without a platform named or in use, the override is optimise's. Every
  /// write starts before the first await, so the value reads back at once.
  static Future<void> _setServerOverride(
      String base, String? value, PlatformConfig? platform) async {
    final target =
        platform ?? _addressedPlatform() ?? PlatformConfig.optimise;
    final key = '$base@${target.id}';
    await Future.wait([
      value == null ? _box!.delete(key) : _box!.put(key, value),
      // Would otherwise come back once the suffixed value is reset.
      if (target.id == PlatformConfig.optimise.id) _box!.delete(base),
    ]);
  }

  /// The auth server of [platform], by default of the platform in use.
  static String? getKeycloakUrl([PlatformConfig? platform]) {
    checkInit();
    final followed = _followedOn(platform);
    if (followed?.keycloakUrl != null) return followed!.keycloakUrl;
    final target = platform ?? _addressedPlatform();
    if (target == null) return null;
    return _currentOverride(_keycloakUrlKey, target, target.formerKeycloakUrls) ??
        target.keycloakUrl;
  }

  static Future<void> setKeycloakUrl(String? value, [PlatformConfig? platform]) {
    checkInit();
    return _setServerOverride(_keycloakUrlKey, value, platform);
  }

  static String? getKeycloakRedirect([PlatformConfig? platform]) {
    checkInit();
    final target = platform ?? _addressedPlatform();
    return (target == null ? null : _serverOverride(_keycloakRedirectKey, target)) ??
        dotenv.env["KEYCLOAK_REDIRECT"];
  }

  static Future<void> setKeycloakRedirect(String? value,
      [PlatformConfig? platform]) {
    checkInit();
    return _setServerOverride(_keycloakRedirectKey, value, platform);
  }

  /// The API of [platform], by default of the platform in use.
  static String? getApiUrl([PlatformConfig? platform]) {
    checkInit();
    final followed = _followedOn(platform);
    if (followed?.apiUrl != null) return followed!.apiUrl;
    final target = platform ?? _addressedPlatform();
    if (target == null) return null;
    return _currentOverride(_apiUrlKey, target, target.formerApiUrls) ??
        target.apiUrl;
  }

  static Future<void> setApiUrl(String? value, [PlatformConfig? platform]) {
    checkInit();
    return _setServerOverride(_apiUrlKey, value, platform);
  }

  static bool getLocalMode() {
    checkInit();
    return _box!.get(_localModeKey, defaultValue: "false") == "true";
  }

  static Future<void> setLocalMode(bool? value) {
    checkInit();
    return _box!.put(_localModeKey, value.toString());
  }

  static bool getFilterMode() {
    checkInit();
    return _box!.get(_filterModeKey, defaultValue: "false") == "true";
  }

  static Future<void> setFilterMode(bool? value) {
    checkInit();
    return _box!.put(_filterModeKey, value.toString());
  }

  static bool getPreReleaseMode() {
    checkInit();
    return _box!.get(_preReleaseModeKey, defaultValue: "false") == "true";
  }

  static Future<void> setPreReleaseMode(bool? value) {
    checkInit();
    return _box!.put(_preReleaseModeKey, value.toString());
  }

  /// The key of the account currently signed in (its `sub` as
  /// [PlatformConfig.accountKey] of its platform makes it),
  /// remembered by [Auth] so it is available synchronously and without a
  /// client (offline start). Never cleared on logout: the favorites below are
  /// keyed by it and must survive until the same account returns.
  static String? getAccount() {
    checkInit();
    final followed = _followed;
    if (followed != null) return followed.account;
    return _box!.get(_accountKey);
  }

  /// Set in the engine of the Android device controls, whose settings are a
  /// stale copy: the account, slot, platform and servers the app signalled
  /// stand in for what that copy names.
  static SlotSignal? _followed;

  /// Makes [signal] the account in use of this engine's settings, or ends
  /// that for null. From then on the account records and the marks of the
  /// secure storage are not written here; the app's engine owns them.
  static void followSignal(SlotSignal? signal) => _followed = signal;

  static SlotSignal? get followed => _followed;

  /// The followed signal when it is about [platform], or about the platform
  /// in use for null.
  static SlotSignal? _followedOn(PlatformConfig? platform) {
    final followed = _followed;
    if (followed == null) return null;
    return platform == null || platform.id == followed.platformId
        ? followed
        : null;
  }

  /// What the signal for [slot] tells the device controls: the account whose
  /// entry holds it, with its platform and that platform's servers as they
  /// are now.
  static SlotSignal signalOf(String slot) {
    if (!isInitialized) return SlotSignal(slot);
    final account = AccountRegistry.keyOfSlot(slot);
    final platform = account == null
        ? null
        : AccountRegistry.entryOf(account)?.platform ??
            PlatformConfig.ofAccountKey(account);
    return SlotSignal(slot,
        account: account,
        platformId: platform?.id,
        apiUrl: platform == null ? null : getApiUrl(platform),
        keycloakUrl: platform == null ? null : getKeycloakUrl(platform));
  }

  /// Account records and secure-storage marks are written by the app's
  /// engine only: another engine's copy of a box writes at stale offsets.
  static void _checkOwnsAccounts() {
    if (_followed != null) {
      throw StateError('The device controls do not write account records');
    }
  }

  /// Writes the key together with the account's registry entry, in one Hive
  /// write that reads back at once. [username] null keeps the known one.
  /// [slot] puts the account on that slot, dropping whoever held it; without
  /// it the account keeps its own or gets a new one (see
  /// [AccountRegistry.slotFor]).
  static Future<void> setAccount(String value,
      {String? username, String? slot}) async {
    checkInit();
    _checkOwnsAccounts();
    await _box!.putAll({
      _accountKey: value,
      AccountRegistry.storageKey: AccountRegistry.activation(value,
          username: username, slot: slot, reserved: getSlotsToDelete().keys),
    });
    await _box?.flush();
  }

  /// Records [account] with its own slot, or a new one, without making it the
  /// one in use, and returns the slot. Reads back at once.
  static Future<String> registerAccount(String account,
      {String? username}) async {
    checkInit();
    _checkOwnsAccounts();
    final entries = AccountRegistry.registered(
        AccountRegistry.entries, account,
        username: username,
        legacyFree: !AccountRegistry.exists,
        reserved: getSlotsToDelete().keys);
    await _box!.put(AccountRegistry.storageKey, AccountRegistry.encode(entries));
    await _box!.flush();
    return entries[account]!.slot;
  }

  static const _slotsDeletingKey = "account_slots_deleting";

  /// Removes [account] from the registry and records its slot as to be
  /// deleted, in one write that reads back at once; [account] itself stays the
  /// key in use when it was.
  static Future<void> forgetAccount(String account) async {
    checkInit();
    _checkOwnsAccounts();
    final entry = AccountRegistry.entries[account];
    if (entry == null) return;
    await _box!.putAll({
      AccountRegistry.storageKey: AccountRegistry.encode(
          {...AccountRegistry.entries}..remove(account)),
      _slotsDeletingKey:
          jsonEncode({...getSlotsToDelete(), entry.slot: account}),
    });
    await _box!.flush();
  }

  /// Records that [account] on [slot] logged out: signed out, gone from the
  /// registry and its slot to be deleted, in one write that reads back at
  /// once. [account] itself stays the key in use when it was.
  static Future<void> recordLogout(String? account, String slot) async {
    checkInit();
    _checkOwnsAccounts();
    final entries = {...AccountRegistry.entries};
    if (account != null && entries[account]?.slot == slot) {
      entries.remove(account);
    }
    await _box!.putAll({
      AccountRegistry.storageKey: AccountRegistry.encode(entries),
      AccountSlots.signedOutMark(slot): "true",
      _slotsDeletingKey:
          jsonEncode({...getSlotsToDelete(), slot: account ?? ''}),
    });
    await _box!.flush();
  }

  /// The slots of accounts that logged out and whose data is not yet
  /// deleted, each with the account key it held, empty when unknown.
  static Map<String, String> getSlotsToDelete() {
    checkInit();
    final raw = _box!.get(_slotsDeletingKey);
    if (raw == null) return {};
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in json.entries)
          if (key is String && AccountSlots.isValid(key) && value is String)
            key: value,
      };
    } on FormatException {
      return {};
    }
  }

  /// Ends the record of [slot]'s deletion and drops every key that describes
  /// its database and session, the marks included.
  static Future<void> slotDeleted(String slot) async {
    checkInit();
    _checkOwnsAccounts();
    final remaining = getSlotsToDelete()..remove(slot);
    bool ofSlot(dynamic k) {
      if (k is! String) return false;
      if (slot != AccountSlots.legacy) return k.endsWith('@$slot');
      // The legacy names carry no suffix; only these bases describe a slot.
      return !k.contains('@') &&
          (k.startsWith(_cacheUpdatedAtPrefix) ||
              const [
                _favoritesMovedKey,
                _deviceGroupsCachedWithAspectListsKey,
                _accountWipePendingKey,
                'auth_signed_out',
                _credentialsStoredKey,
              ].contains(k));
    }

    await _box!.deleteAll(_box!.keys.where(ofSlot).toList());
    await _marks!.deleteAll(_marks!.keys.where(ofSlot).toList());
    await _marks!.flush();
    if (remaining.isEmpty) {
      await _box!.delete(_slotsDeletingKey);
    } else {
      await _box!.put(_slotsDeletingKey, jsonEncode(remaining));
    }
    await _box!.flush();
  }

  /// Favorites are per installation and per account, and deliberately not part
  /// of the device/group cache: that cache has to stay disposable so it can be
  /// dropped when the account changes. Keyed by account so a second account on
  /// the same phone does not inherit the first one's favorites.
  static Set<String> getFavoriteDeviceIds() => _getFavoriteIds(_favoriteDevicesKeyPrefix);

  static Future<void> setFavoriteDeviceIds(Set<String> ids) =>
      _setFavoriteIds(_favoriteDevicesKeyPrefix, ids);

  static Set<String> getFavoriteGroupIds() => _getFavoriteIds(_favoriteGroupsKeyPrefix);

  static Future<void> setFavoriteGroupIds(Set<String> ids) =>
      _setFavoriteIds(_favoriteGroupsKeyPrefix, ids);

  static Set<String> _getFavoriteIds(String prefix) {
    checkInit();
    final account = getAccount();
    if (account == null) return {};
    final str = _box!.get(prefix + account);
    if (str == null) return {};
    try {
      return (json.decode(str) as List<dynamic>).map((e) => e.toString()).toSet();
    } catch (_) {
      return {}; // ignore an unreadable entry rather than breaking every list
    }
  }

  static Future<void> _setFavoriteIds(String prefix, Set<String> ids) async {
    checkInit();
    final account = getAccount();
    if (account == null) return;
    await _box?.put(prefix + account, json.encode(ids.toList())).then((v) => _box?.flush());
  }

  /// Whether the favorites stored on the cached device/group rows have been
  /// copied into the per-account lists above (see FavoritesMigration).
  static bool getFavoritesMoved({String? slot}) {
    checkInit();
    return _getSlotFlag(_favoritesMovedKey, slot);
  }

  static Future<void> setFavoritesMoved(bool value, {String? slot}) {
    checkInit();
    return _setSlotFlag(_favoritesMovedKey, value, slot);
  }

  /// Whether the cached device groups were fetched by a version that keeps the
  /// criteria's aspect lists; rows from an older one lack them.
  static bool getDeviceGroupsCachedWithAspectLists({String? slot}) {
    checkInit();
    return _getSlotFlag(_deviceGroupsCachedWithAspectListsKey, slot);
  }

  static Future<void> setDeviceGroupsCachedWithAspectLists(bool value, {String? slot}) {
    checkInit();
    return _setSlotFlag(_deviceGroupsCachedWithAspectListsKey, value, slot);
  }

  /// Set by an account switch until the previous account's cached rows are
  /// wiped; a sign-in and the app start retry the wipe while it is set.
  static bool getAccountWipePending({String? slot}) {
    checkInit();
    return _getSlotFlag(_accountWipePendingKey, slot);
  }

  static Future<void> setAccountWipePending(bool value, {String? slot}) {
    checkInit();
    return _setSlotFlag(_accountWipePendingKey, value, slot);
  }

  static bool _getSlotFlag(String base, String? slot) {
    final key = _slotKey(base, slot);
    return key != null && _box!.get(key, defaultValue: "false") == "true";
  }

  static Future<void> _setSlotFlag(String base, bool value, String? slot) async {
    final key = _slotKey(base, slot);
    if (key == null) return;
    await _box!.put(key, value.toString());
    await _box!.flush();
  }

  /// Set while the FCM token of a signed-out account may still exist; cleared
  /// only by a successful deletion.
  static bool getFcmTokenDeletionPending() {
    checkInit();
    return _box!.get(_fcmTokenDeletionPendingKey, defaultValue: "false") == "true";
  }

  static Future<void> setFcmTokenDeletionPending(bool value) {
    checkInit();
    return _box!.put(_fcmTokenDeletionPendingKey, value.toString()).then((v) => _box?.flush());
  }

  /// Whether [Auth] has stored credentials it has not deleted since. Kept
  /// outside the secure storage, whose iOS read answers nothing instead of
  /// an error before the first unlock.
  static bool getCredentialsStored({String? slot}) {
    checkInit();
    final of = slot ?? activeSlot();
    return of != null &&
        _marks!.get(AccountSlots.credentialsStoredMark(of),
                defaultValue: "false") ==
            "true";
  }

  static Future<void> setCredentialsStored(bool value, {String? slot}) async {
    checkInit();
    _checkOwnsAccounts();
    final of = slot ?? activeSlot();
    if (of == null) return;
    await _marks!.put(AccountSlots.credentialsStoredMark(of), value.toString());
    await _marks!.flush();
  }

  /// Drops the credentials marks of every slot, as for a secure storage that
  /// was emptied.
  static Future<void> clearCredentialsStored() async {
    checkInit();
    _checkOwnsAccounts();
    await _marks!.deleteAll(_marks!.keys.cast<String>().where((k) =>
        k == _credentialsStoredKey || k.startsWith('$_credentialsStoredKey@')));
    await _marks!.flush();
  }

  /// Set by every logout before it deletes the credentials, cleared once a
  /// login has stored its own. Kept outside the secure storage, whose
  /// deletion can fail or report success without deleting.
  static bool getSignedOut({String? slot}) {
    checkInit();
    final of = slot ?? activeSlot();
    return of != null &&
        _box!.get(AccountSlots.signedOutMark(of), defaultValue: "false") ==
            "true";
  }

  static Future<void> setSignedOut(bool value, {String? slot}) async {
    checkInit();
    _checkOwnsAccounts();
    final of = slot ?? activeSlot();
    if (of == null) return;
    await _box!.put(AccountSlots.signedOutMark(of), value.toString());
    await _box!.flush();
  }

  /// Whether the entry the secure-storage check of `AppInitializer` reads was
  /// written. Kept outside the secure storage, so that the entry reading as
  /// absent can tell a store that lost it.
  static bool getSecureStorageCheckStored() {
    checkInit();
    return _marks!.get(_secureStorageCheckStoredKey, defaultValue: "false") == "true";
  }

  static Future<void> setSecureStorageCheckStored(bool value) {
    checkInit();
    return _marks!.put(_secureStorageCheckStoredKey, value.toString()).then((v) => _marks?.flush());
  }

  /// Starts in a row whose secure-storage check failed.
  static int getSecureStorageCheckFailures() {
    checkInit();
    return int.tryParse(_marks!.get(_secureStorageCheckFailuresKey) ?? "") ?? 0;
  }

  static Future<void> setSecureStorageCheckFailures(int value) {
    checkInit();
    return _marks!.put(_secureStorageCheckFailuresKey, value.toString()).then((v) => _marks?.flush());
  }

  /// Whether the secure storage's file is to be deleted at the next start,
  /// before anything loads it.
  static bool getSecureStorageResetPending() {
    checkInit();
    return _marks!.get(_secureStorageResetPendingKey, defaultValue: "false") == "true";
  }

  static Future<void> setSecureStorageResetPending(bool value) {
    checkInit();
    return _marks!.put(_secureStorageResetPendingKey, value.toString()).then((v) => _marks?.flush());
  }

  /// Moves the marks of the secure storage that an earlier version kept in
  /// the settings box into their own box. A value found there wins: it was
  /// put there after this box was filled, by an earlier version that ran
  /// since or by a restore of its backup. Flushed before the delete.
  static Future<void> moveSecureStorageMarks() async {
    checkInit();
    final present = _secureStorageMarkKeys.where(_box!.containsKey).toList();
    if (present.isEmpty) return;
    await _marks!.putAll({for (final key in present) key: _box!.get(key)!});
    await _marks!.flush();
    await _box!.deleteAll(present);
    await _box!.flush();
  }

  /// Drops every mark of the secure storage, as for a file that is not there,
  /// the credentials marks of every slot included.
  static Future<void> clearSecureStorageMarks() async {
    checkInit();
    final slotMarks = _marks!.keys.cast<String>().where(
        (k) => k.startsWith('$_credentialsStoredKey@'));
    await _marks!.deleteAll([..._secureStorageMarkKeys, ...slotMarks]);
    await _marks!.flush();
  }
}
