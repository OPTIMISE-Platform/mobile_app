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

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/cache_helper.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';

import 'golden_helper.dart';

const _a = 'aaaaaaaaaaa1';
const _b = 'bbbbbbbbbbb2';

void main() {
  setUpAll(setUpGoldenEnvironment);

  tearDown(() => CacheHelper.beforeAccountWipeForTest = null);

  test("a wipe that runs across an account change clears the slot it started "
      "for", () async {
    final box = Hive.box<String>('settings.box');
    await box.put(
        AccountRegistry.storageKey,
        AccountRegistry.encode({
          'user-a': const AccountEntry(slot: _a, platformId: 'optimise'),
          'user-b': const AccountEntry(slot: _b, platformId: 'optimise'),
        }));
    await box.put('account', 'user-a');
    await Settings.setCacheUpdated('devices', slot: _a);
    await Settings.setCacheUpdated('devices', slot: _b);
    await Settings.setAccountWipePending(true, slot: _a);
    CacheHelper.beforeAccountWipeForTest = () {
      AccountEpoch.advance();
      box.put('account', 'user-b');
    };

    await CacheHelper.retryPendingAccountWipe();

    expect(Settings.getCacheUpdated('devices', slot: _a), isNull);
    expect(Settings.getCacheUpdated('devices', slot: _b), isNotNull,
        reason: "the account switched to keeps its refresh times");
    expect(Settings.getAccountWipePending(slot: _a), isFalse);
  });
}
