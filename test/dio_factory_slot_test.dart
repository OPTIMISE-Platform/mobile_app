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

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/cache_helper.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:path_provider/path_provider.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';

const _a = 'aaaaaaaaaaa1';
const _b = 'bbbbbbbbbbb2';

void main() {
  late FakeBackend backend;

  setUpAll(setUpGoldenEnvironment);

  setUp(() {
    backend = FakeBackend();
    serveGoldenBackend(backend);
  });

  tearDown(resetGoldenBackend);

  test("a cached client is one per slot, an uncached one is shared", () async {
    final a = await DioFactory.create(DioConfig.cached7, slot: _a);

    expect(await DioFactory.create(DioConfig.cached7, slot: _a), same(a));
    expect(await DioFactory.create(DioConfig.cached7, slot: _b), isNot(same(a)));
    expect(await DioFactory.create(DioConfig.standard, slot: _b),
        same(await DioFactory.create(DioConfig.standard, slot: _a)));
  });

  test("without a slot the client of the account in use is given", () async {
    final box = Hive.box<String>('settings.box');
    final account = Settings.getAccount()!;
    await box.put(
        AccountRegistry.storageKey,
        AccountRegistry.encode(
            {account: const AccountEntry(slot: _b, platformId: 'optimise')}));
    addTearDown(() => box.put(
        AccountRegistry.storageKey,
        AccountRegistry.encode({
          account: const AccountEntry(
              slot: AccountSlots.legacy, platformId: 'optimise')
        })));

    expect(await DioFactory.create(DioConfig.cached365),
        same(await DioFactory.create(DioConfig.cached365, slot: _b)));
  });

  test("a response one slot cached is not served to another", () async {
    const path = '/slot-cache-test';
    backend.serveJson('GET', path, 200, {'v': 1});
    final a = await DioFactory.create(DioConfig.cached365, slot: _a);
    final b = await DioFactory.create(DioConfig.cached365, slot: _b);
    await a.get<dynamic>('https://localhost$path');
    backend.stopServing('GET', path);

    expect((await a.get<dynamic>('https://localhost$path')).data, {'v': 1},
        reason: "served from A's cache");
    await expectLater(b.get<dynamic>('https://localhost$path'),
        throwsA(isA<DioException>()),
        reason: "B asks the backend, which no longer answers");
  });

  test("clearing the update check's cache leaves the legacy slot's cache",
      () async {
    const path = '/update-check-cache-test';
    backend.serveJson('GET', path, 200, {'v': 1});
    final dio =
        await DioFactory.create(DioConfig.cached365, slot: AccountSlots.legacy);
    await dio.get<dynamic>('https://localhost$path');
    backend.stopServing('GET', path);

    await (await CacheHelper.updateCheckStore()).clean();

    expect((await dio.get<dynamic>('https://localhost$path')).data, {'v': 1});
  });

  test("the legacy slot keeps the cache an installation from before slots has",
      () async {
    const path = '/legacy-cache-test';
    backend.serveJson('GET', path, 200, {'v': 1});
    for (final slot in [AccountSlots.legacy, _a]) {
      final dio = await DioFactory.create(DioConfig.cached7, slot: slot);
      await dio.get<dynamic>('https://localhost$path');
    }

    final docs = (await getApplicationDocumentsDirectory()).path;
    expect(await CacheHelper.getCacheFile(), '$docs/cache.box');
    expect(File('$docs/cache.box/dio_cache.hive').existsSync(), isTrue);
    expect(File('$docs/cache@$_a.box/dio_cache_$_a.hive').existsSync(), isTrue);
  });
}
