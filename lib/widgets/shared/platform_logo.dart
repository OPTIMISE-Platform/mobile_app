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

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:mobile_app/config/platforms.dart';

/// The wordmark of [platform], in the variant that reads on the current
/// theme's surface. Announced by the platform's name.
class PlatformLogo extends StatelessWidget {
  const PlatformLogo(this.platform, {super.key, required this.height});

  final PlatformConfig platform;
  final double height;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SvgPicture.asset(
      dark ? platform.logoAssetDark : platform.logoAsset,
      height: height,
      fit: BoxFit.contain,
      semanticsLabel: platform.name,
    );
  }
}
