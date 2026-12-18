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
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_model.dart';

// 2025-01-06 is a Monday, Berlin is UTC+1 in January.
DateTime _berlin(int hour, int minute) => DateTime.utc(2025, 1, 6, hour - 1, minute);

HeatingReport _r(int hour, int minute, double value) => (time: _berlin(hour, minute), value: value);

// Mondays to Fridays 06:00 to 20:00 at 21, else 17.
const _office = HeatingSchedule([HeatingWindow([0, 1, 2, 3, 4], 360, 1200, 21)], 17);

HeatingOverride _override(DateTime now) => HeatingOverride(24, _office.nextSwitch(now)?.at);

void main() {
  group("stage", () {
    test("missing, empty and unknown values are the old behaviour", () {
      for (final data in [null, "x", <String, dynamic>{}, {"manual": ""}, {"manual": "next"}, {"manual": "soon"}, {"manual": "0"}, {"manual": "-5"}, {"manual": 7.5}]) {
        final stage = HeatingManualStage.from(data);
        expect((stage.minutes, stage.enforce), (null, false), reason: "$data");
      }
    });

    test("minutes are any positive integer text, next to the warm-up keys", () {
      expect(HeatingManualStage.from({"manual": "60"}).minutes, 60);
      expect(HeatingManualStage.from({"manual": "240"}).minutes, 240);
      expect(HeatingManualStage.from({"manual": " 90 "}).minutes, 90);
      expect(HeatingManualStage.from({"warmup_export_id": "e", "warmup_mode": "plan", "manual": "120"}).minutes, 120);
    });

    test("enforce is named as such", () {
      final stage = HeatingManualStage.from({"manual": "enforce"});
      expect((stage.minutes, stage.enforce), (null, true));
    });
  });

  group("start of the change", () {
    test("is the earliest start of the trailing run over both thermostats", () {
      final a = [_r(10, 0, 24), _r(10, 30, 21), _r(11, 20, 24), _r(11, 40, 24)];
      final b = [_r(11, 30, 24), _r(11, 50, 24)];
      expect(heatingManualChangeStart(_office, [a, b]), _berlin(11, 20));
      expect(heatingManualChangeStart(_office, [b, a]), _berlin(11, 20));
    });

    test("ignores a thermostat whose newest report follows the plan", () {
      final a = [_r(11, 0, 24), _r(11, 40, 21)];
      final b = [_r(11, 30, 24)];
      expect(heatingManualChangeStart(_office, [a, b]), _berlin(11, 30));
    });

    test("compares each report with the plan of its own time", () {
      // 21 degrees at 05:30 deviates from the night's 17, at 06:10 it is the plan.
      expect(heatingManualChangeStart(_office, [[_r(5, 30, 21), _r(6, 10, 21)]]), isNull);
      expect(heatingManualChangeStart(_office, [[_r(5, 30, 17), _r(6, 10, 17), _r(6, 20, 17.4)]]), _berlin(6, 10));
    });

    test("a deviation of exactly 0.5 K counts, 0.4 K does not", () {
      expect(heatingManualChangeStart(_office, [[_r(11, 0, 21.5)]]), _berlin(11, 0));
      expect(heatingManualChangeStart(_office, [[_r(11, 0, 21.4)]]), isNull);
    });

    test("is null without reports", () {
      expect(heatingManualChangeStart(_office, const []), isNull);
      expect(heatingManualChangeStart(_office, [const []]), isNull);
    });
  });

  group("hold", () {
    final now = _berlin(12, 0);

    test("ends the chosen minutes after the start", () {
      final o = heatingManualHold(_override(now), 60, _berlin(11, 20));
      expect(o.until, _berlin(12, 20));
      expect(o.counted, isTrue);
      expect(o.temperature, 24);
    });

    test("ends at the next switch when that comes first", () {
      final o = heatingManualHold(_override(_berlin(18, 30)), 240, _berlin(18, 0));
      expect(o.until, _berlin(20, 0));
    });

    test("without a start the next switch stays and is not counted", () {
      final o = heatingManualHold(_override(now), 60, null);
      expect(o.until, _berlin(20, 0));
      expect(o.counted, isFalse);
    });

    test("without a next switch the counted end stands", () {
      final o = heatingManualHold(const HeatingOverride(24, null), 60, _berlin(11, 20));
      expect(o.until, _berlin(12, 20));
    });
  });

  group("text", () {
    final now = _berlin(12, 0);
    const minutes = HeatingManualStage.minutes(60);

    test("a counted end is named", () {
      final o = heatingManualHold(_override(now), 60, _berlin(11, 20));
      expect(heatingManualText(now, o, minutes), "Set by hand, back to plan at 12:20");
    });

    test("without a report the next switch is the latest end", () {
      expect(heatingManualText(now, _override(now), minutes), "Set by hand, back to plan by 20:00 at the latest");
    });

    test("an end that has passed says the plan is being sent", () {
      final o = heatingManualHold(_override(now), 30, _berlin(11, 0));
      expect(heatingManualText(now, o, minutes), "Set by hand, being set back to plan");
    });

    test("enforce names the minute", () {
      const stage = HeatingManualStage.enforce();
      expect(heatingManualText(now, _override(now), stage), "Set by hand, the plan sets it back within a minute");
      expect(heatingManualText(now, const HeatingOverride(null, null), stage), "Thermostats set by hand, the plan sets them back within a minute");
    });

    test("next is as before", () {
      expect(heatingManualText(now, _override(now)), "Set by hand, back to plan at 20:00");
      expect(heatingManualText(now, const HeatingOverride(null, null)), "Thermostats set by hand");
    });
  });
}
