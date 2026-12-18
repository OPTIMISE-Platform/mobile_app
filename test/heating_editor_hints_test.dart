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

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/models/smart_service.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_behaviour.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_editor.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_model.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_zone_editor.dart';

const _t = HeatingThermostat("urn:infai:ses:device:aaa", "Thermostat aaa");

HeatingWindow _w(List<int> days, int from, int to) => HeatingWindow(days, from, to, 20);

void main() {
  test("windows overlap on the days they share time, also past midnight", () {
    expect(heatingOverlapDays(_w([0, 1], 360, 480), [_w([1, 2], 450, 600)]), [1]);
    expect(heatingOverlapDays(_w([0], 360, 480), [_w([0], 480, 600)]), isEmpty, reason: "touching is not overlapping");
    // Saturday 22:00 to 01:00 reaches into Sunday.
    expect(heatingOverlapDays(_w([6], 0, 60), [_w([5], 1320, 60)]), [6]);
    expect(heatingOverlapDays(_w([3], 600, 660), [_w([0, 1, 2, 3, 4, 5, 6], 0, 0)]), [3]);
  });

  Future<HeatingSchedule? Function()> pumpEditor(WidgetTester tester, List<HeatingWindow> windows) async {
    tester.view.physicalSize = const Size(600, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    HeatingSchedule? last;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: HeatingScheduleEditor(initial: HeatingSchedule(windows, 17), onChanged: (p) => last = p),
        ),
      ),
    ));
    return () => last;
  }

  test("weekdays read as runs", () {
    expect(heatingDaysText([0, 1, 2, 3, 4]), "Mon to Fri");
    expect(heatingDaysText([6, 5]), "Sat, Sun");
    expect(heatingDaysText([0, 1, 2, 4]), "Mon to Wed, Fri");
    expect(heatingDaysText([0, 1, 2, 3, 4, 5, 6]), "Every day");
    expect(heatingDaysText([]), "No day");
  });

  testWidgets("a stored window is one line until it is tapped, an invalid one stays open", (tester) async {
    await pumpEditor(tester, [_w([0, 1, 2, 3, 4], 360, 480), _w([5, 6], 0, 0)]);
    expect(find.text("Mon to Fri · 06:00–08:00"), findsOneWidget);
    expect(find.text("Sat, Sun · All day"), findsOneWidget);
    expect(find.text("20 °C"), findsNWidgets(2));
    expect(find.byType(FilterChip), findsNothing);

    await tester.tap(find.text("Mon to Fri · 06:00–08:00"));
    await tester.pump();
    expect(find.byType(FilterChip), findsNWidgets(7));

    for (final day in ["Mon", "Tue", "Wed", "Thu", "Fri"]) {
      await tester.tap(find.widgetWithText(FilterChip, day));
    }
    await tester.pump();
    expect(find.text("Pick at least one weekday."), findsOneWidget);
    await tester.tap(find.textContaining("No day"));
    await tester.pump();
    expect(find.byType(FilterChip), findsNWidgets(7), reason: "a window with a problem cannot be closed");
  });

  testWidgets("a copy takes the times and temperature to the weekdays left out", (tester) async {
    final last = await pumpEditor(tester, [_w([0, 1, 2, 3, 4], 360, 480)]);
    await tester.tap(find.byTooltip("Copy time window"));
    await tester.pump();
    expect(last()!.serialise(),
        '{"windows":[{"weekdays":[0,1,2,3,4],"from":"06:00","to":"08:00","temperature":20},{"weekdays":[5,6],"from":"06:00","to":"08:00","temperature":20}]}');
    expect(find.textContaining("Overlaps"), findsNothing);
  });

  testWidgets("overlapping windows and a window past midnight say so", (tester) async {
    await pumpEditor(tester, [_w([0, 1, 2], 360, 480), _w([0, 1, 2, 4], 450, 600), _w([5], 1320, 60)]);
    expect(find.text("Overlaps another time window on Mon to Wed. The warmer one applies."), findsNWidgets(2));
    expect(find.text("Ends the next day."), findsOneWidget);
  });

  testWidgets("back asks before it discards a changed plan, and not for an unchanged one", (tester) async {
    tester.view.physicalSize = const Size(600, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final plan = HeatingPlan.parse('{"windows":[{"weekdays":[0],"from":"06:00","to":"08:00","temperature":20}]}', 17);
    Future<void> open() async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            child: const Text("open"),
            onPressed: () => Navigator.push(
                context, MaterialPageRoute(builder: (_) => HeatingZonesEditPage(initial: plan, thermostats: const [_t]))),
          ),
        ),
      ));
      await tester.tap(find.text("open"));
      await tester.pumpAndSettle();
    }

    await open();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text("Heating plan"), findsNothing, reason: "nothing changed, so it leaves");

    await open();
    await tester.tap(find.byTooltip("Copy time window"));
    await tester.pump();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text("Discard changes?"), findsOneWidget);
    await tester.tap(find.text("Keep editing"));
    await tester.pumpAndSettle();
    expect(find.text("Heating plan"), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text("Discard"));
    await tester.pumpAndSettle();
    expect(find.text("Heating plan"), findsNothing);
  });

  Future<HeatingEdit? Function()> openBehaviour(WidgetTester tester, HeatingBehaviour? behaviour) async {
    tester.view.physicalSize = const Size(600, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    HeatingEdit? popped;
    final plan = HeatingPlan.parse('{"windows":[]}', 17);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          child: const Text("open"),
          onPressed: () async => popped = await Navigator.push<HeatingEdit>(context,
              MaterialPageRoute(builder: (_) => HeatingZonesEditPage(initial: plan, thermostats: const [_t], behaviour: behaviour))),
        ),
      ),
    ));
    await tester.tap(find.text("open"));
    await tester.pumpAndSettle();
    return () => popped;
  }

  Future<void> choose(WidgetTester tester, String current, String option) async {
    await tester.tap(find.text(current));
    await tester.pumpAndSettle();
    await tester.tap(find.text(option).last);
    await tester.pumpAndSettle();
  }

  List<SmartServiceParameter> stored(Map<String, dynamic> values) =>
      [for (final e in values.entries) SmartServiceParameter(e.key, e.value, e.key, null)];

  testWidgets("a choice shows only when the release has its parameter", (tester) async {
    await openBehaviour(tester, HeatingBehaviour.of(["schedule"], stored({})));
    expect(find.text("Behaviour"), findsNothing);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await openBehaviour(tester, HeatingBehaviour.of(["warmup"], stored({"warmup": "plan"})));
    expect(find.text("Behaviour"), findsOneWidget);
    expect(find.text("Heat earlier"), findsOneWidget);
    expect(find.text("Manual change"), findsNothing);
  });

  testWidgets("the location hint shows while the instance has no location", (tester) async {
    await openBehaviour(tester, HeatingBehaviour.of(["manual", "warmup"], stored({"location": " "})));
    expect(find.text(heatingLocationHint), findsOneWidget);
    expect(find.text("Until the next switch"), findsOneWidget, reason: "missing values are the defaults");
    expect(find.text("Show only"), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await openBehaviour(tester, HeatingBehaviour.of(["manual", "warmup"], stored({"location": "Leipzig"})));
    expect(find.text(heatingLocationHint), findsNothing);
  });

  testWidgets("a changed choice asks before it is discarded and goes out with the saved edit", (tester) async {
    final initial = HeatingBehaviour.of(["manual", "warmup"], stored({"manual": "60", "warmup": "show"}));
    await openBehaviour(tester, initial);
    expect(find.text("1 hour"), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text("Heating plan"), findsNothing, reason: "nothing changed, so it leaves");

    final popped = await openBehaviour(tester, initial);
    await choose(tester, "1 hour", "Enforce the plan");
    await choose(tester, "Show only", "Heat earlier");
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text("Discard changes?"), findsOneWidget);
    await tester.tap(find.text("Keep editing"));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, "Save"));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, "Save").last);
    await tester.pumpAndSettle();
    expect(popped()!.behaviour!.manual, "enforce");
    expect(popped()!.behaviour!.warmup, "plan");
  });

  testWidgets("setting a choice back to the stored value is not a change", (tester) async {
    await openBehaviour(tester, HeatingBehaviour.of(["manual"], stored({"manual": "next"})));
    await choose(tester, "Until the next switch", "2 hours");
    await choose(tester, "2 hours", "Until the next switch");
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text("Heating plan"), findsNothing);
  });

  testWidgets("the plan page keeps its last button above the system navigation bar", (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.viewPadding = const FakeViewPadding(bottom: 48);
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.reset);
    final plan = HeatingPlan.parse('{"windows":[]}', 17);
    await tester.pumpWidget(MaterialApp(home: HeatingZonesEditPage(initial: plan, thermostats: const [_t])));
    await tester.pumpAndSettle();
    final list = tester.widget<ListView>(find.byType(ListView).first);
    expect(list.padding!.resolve(TextDirection.ltr).bottom, greaterThanOrEqualTo(48));
  });
}
