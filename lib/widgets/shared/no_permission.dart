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

/// What a value the platform refused to read (403) shows in place of it.
const noPermissionText = "No permission";

const _tooltip = "This account may not read this value";

/// The refused value where only an icon fits, such as a list row's toggle.
class NoPermissionIcon extends StatelessWidget {
  const NoPermissionIcon({super.key});

  @override
  Widget build(BuildContext context) => Tooltip(
        message: _tooltip,
        triggerMode: TooltipTriggerMode.tap,
        child: Icon(Icons.lock_outline,
            semanticLabel: noPermissionText,
            color: Theme.of(context).colorScheme.onSurfaceVariant),
      );
}

/// The refused value as icon and text, where the value itself would be.
class NoPermissionValue extends StatelessWidget {
  const NoPermissionValue({super.key});

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Tooltip(
      message: _tooltip,
      triggerMode: TooltipTriggerMode.tap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.lock_outline, size: 18, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(noPermissionText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: color)),
          ),
        ],
      ),
    );
  }
}
