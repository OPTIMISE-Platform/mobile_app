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

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:open_location_picker/open_location_picker.dart';

import 'package:mobile_app/models/characteristic.dart';
import 'package:mobile_app/shared/location.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/delay_circular_progress_indicator.dart';

/// Application id sent to OpenStreetMap as user agent; its tile servers block the default `flutter_map (unknown)`.
const osmUserAgentPackageName = 'org.infai.optimise.mobile_app';

/// The picker's default layer on the plain OSM tile host, identified by [osmUserAgentPackageName].
TileLayer osmTileLayer(TileLayer defaultLayer) => TileLayer(
      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      userAgentPackageName: osmUserAgentPackageName,
      tileBuilder: defaultLayer.tileBuilder,
    );

/// The coordinates of a stored location value, null when there are none. The automation-engine returns an
/// instance's value as JSON text, an unset parameter as "".
LatLng? storedLatLng(dynamic value) {
  if (value is String) {
    try {
      value = value.trim().isEmpty ? null : jsonDecode(value);
    } on FormatException {
      return null;
    }
  }
  if (value is! Map) return null;
  final lat = value["Latitude"], lon = value["Longitude"];
  return lat is num && lon is num ? LatLng(lat.toDouble(), lon.toDouble()) : null;
}

class Location extends StatefulWidget {
  final Characteristic characteristic;
  final StateSetter externalSetState;

  const Location({
    super.key,
    required this.characteristic,
    required this.externalSetState,
  });

  @override
  State<Location> createState() => _LocationState();
}

class _LocationState extends State<Location> {
  FormattedLocation? initial;
  bool loading = true;
  // Set from didChangeDependencies, not initState: InheritedWidgets (Theme
  // among them) are not reliably available yet at that point. _initLocation
  // only reads it after an await, by which time this has already run.
  Color? _appColor;

  @override
  void initState() {
    super.initState();
    _initLocation();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _appColor ??= context.appColors.app;
  }

  Future<void> _initLocation() async {
    final stored = storedLatLng(widget.characteristic.value);
    if (stored != null) {
      initial = FormattedLocation.fromLatLng(
        lat: stored.latitude,
        lon: stored.longitude,
        displayName: widget.characteristic.value_label ?? "",
      );
    } else {
      Position? pos;
      try {
        pos = await determinePosition().timeout(const Duration(seconds: 10));
      } catch (e) {
        // Without a position fix or permission the picker starts at the default place instead of spinning.
        debugPrint("Location: no position: $e");
      }
      if (!mounted) return;

      if (pos != null) {
        initial = FormattedLocation.fromLatLng(
          lat: pos.latitude,
          lon: pos.longitude,
          geojson: GeoGeometry.point(
            LatLng(pos.latitude, pos.longitude),
            _appColor!,
          ),
        );
      } else {
        const lat = 51.338527718877394;
        const lon = 12.38074998525586;
        initial = FormattedLocation.fromLatLng(
          lat: lat,
          lon: lon,
          displayName: "Augustusplatz, Leipzig",
          geojson: GeoGeometry.point(const LatLng(lat, lon), _appColor!),
        );
      }

      widget.characteristic.value = {
        "Latitude": initial!.lat,
        "Longitude": initial!.lon,
      };
      widget.characteristic.value_label = initial!.displayName;
    }

    if (mounted) setState(() => loading = false);
  }

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const Center(child: DelayedCircularProgressIndicator());
    }

    return OpenMapSettings(
      onError: (context, error) => debugPrint(error.toString()),
      tileLayer: osmTileLayer,
      getCurrentLocation: _getCurrentLocation,
      getLocationStream: _getLocationStream,
      child: OpenMapPicker(
        initialValue: initial,
        options: OpenMapOptions(
          center: LatLng(initial!.lat, initial!.lon),
        ),
        decoration: const InputDecoration(hintText: "Pick location"),
        onChanged: (newValue) {
          widget.characteristic.value = {
            "Latitude": newValue?.lat,
            "Longitude": newValue?.lon,
          };
          widget.characteristic.value_label = newValue?.displayName;
        },
      )
    );
  }

  // ---------------------------------------------------------------------------
  // Location helpers — kept here to avoid cluttering build()
  // ---------------------------------------------------------------------------

  static Future<LatLng?> _getCurrentLocation() async {
    final pos = await determinePosition();
    if (pos == null) return null;
    return LatLng(pos.latitude, pos.longitude);
  }

  static Stream<LatLng> _getLocationStream() =>
      Geolocator.getPositionStream(locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.medium,
        distanceFilter: 50, // meters
      )).map((pos) => LatLng(pos.latitude, pos.longitude));
}