/*
 * Copyright (c) 2026 InfAI (CC SES)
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
import 'package:mobile_app/config/characteristics/location.dart';

void main() {
  test("reads a location stored as a map or as the JSON text the automation-engine returns", () {
    final fromMap = storedLatLng({"Latitude": 51.3, "Longitude": 12.4});
    final fromText = storedLatLng('{"Latitude":51.3460816,"Longitude":12}');
    expect([fromMap?.latitude, fromMap?.longitude], [51.3, 12.4]);
    expect([fromText?.latitude, fromText?.longitude], [51.3460816, 12.0]);
  });

  test("has no coordinates for an unset, empty or malformed value", () {
    for (final value in [null, "", "  ", "null", "{", "{}", {"Latitude": "x", "Longitude": 1}, 5]) {
      expect(storedLatLng(value), isNull, reason: "$value");
    }
  });
}
