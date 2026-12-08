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

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/shared/isar.dart';

import 'test_helper.dart';

void main() {
  late Directory docs;
  File signal() => File('${docs.path}/${ActiveSlotSignal.fileName}');

  setUpAll(() {
    docs = setUpTestEnvironment();
    ErrorReporter.present = (_) {};
  });

  setUp(() {
    if (signal().existsSync()) signal().deleteSync();
  });

  test("without a file the legacy slot is in use", () async {
    expect(await ActiveSlotSignal.read(), AccountSlots.legacy);
  });

  test("gives back the slot written, through a rename", () async {
    await ActiveSlotSignal.write('abcdefghij12');

    expect(await ActiveSlotSignal.read(), 'abcdefghij12');
    expect(jsonDecode(signal().readAsStringSync()), {'slot': 'abcdefghij12'});
    expect(docs.listSync().map((e) => e.path).where((p) => p.endsWith('.tmp')),
        isEmpty);
  });

  test("of writes asked for in a row the last one wins", () async {
    final writes = [
      ActiveSlotSignal.write('aaaaaaaaaaa1'),
      ActiveSlotSignal.write(AccountSlots.legacy),
      ActiveSlotSignal.write('bbbbbbbbbbb2'),
    ];
    await Future.wait(writes);

    expect(await ActiveSlotSignal.read(), 'bbbbbbbbbbb2');
  });

  test("refuses to write what is no slot and keeps the last one", () async {
    await ActiveSlotSignal.write('aaaaaaaaaaa1');

    await expectLater(ActiveSlotSignal.write('../x'), throwsArgumentError);
    expect(await ActiveSlotSignal.read(), 'aaaaaaaaaaa1');
  });

  test("a file that holds no slot is not read as one", () async {
    signal().writeAsStringSync('acct_../../x');

    await expectLater(ActiveSlotSignal.read(), throwsFormatException);
  });
}
