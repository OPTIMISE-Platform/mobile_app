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

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mobile_app/services/haptic_feedback_proxy.dart';
import 'package:mobile_app/services/notifications.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/grouped_list_tile.dart';
import 'package:mobile_app/widgets/shared/sectioned_list_view.dart';
import 'package:mobile_app/widgets/shared/toast.dart';
import 'package:provider/provider.dart';

import "package:mobile_app/models/notification.dart" as app;
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/widgets/shared/app_bar.dart';

class NotificationList extends StatefulWidget {
  static const preferredRouteName = "notifications";

  const NotificationList({super.key});

  @override
  State<StatefulWidget> createState() => _NotificationListState();
}

class _NotificationListState extends State<NotificationList> {
  static final _format = DateFormat.yMd().add_jms();

  final Set<app.Notification> _selected = {};
  bool _selectionMode = false;

  @override
  Widget build(BuildContext context) {
    final appBar = MyAppBar(
        _selectionMode ? _selected.length.toString() : "Notifications");

    return Consumer<AppState>(builder: (context, state, child) {
      state.checkMessageDisplay(context);
      final List<Widget> appBarActions = [];

      if (_selectionMode) {
        appBarActions.addAll([
          IconButton(
            onPressed: () => setState(() {
              _selected.clear();
              _selectionMode = false;
            }),
            icon: const Icon(Icons.clear),
          ),
          IconButton(
            onPressed: () =>
                setState(() => _selected.addAll(state.notifications)),
            icon: const Icon(Icons.add_circle_outline),
          ),
          IconButton(
            onPressed: !NotificationsService.isAvailable()
                ? null
                : () async {
                    final List<Future> futures = [];
                    for (var element in _selected) {
                      if (!element.isRead) {
                        element.isRead = true;
                        futures.add(state.updateNotifications(
                            context, state.notifications.indexOf(element)));
                      }
                    }
                    await Future.wait(futures);
                    setState(() {
                      _selected.clear();
                      _selectionMode = false;
                    });
                  },
            icon: const Icon(Icons.mark_email_read),
          ),
          IconButton(
            onPressed: !NotificationsService.isAvailable()
                ? null
                : () async {
                    final List<Future> futures = [];
                    for (var element in _selected) {
                      if (element.isRead) {
                        element.isRead = false;
                        futures.add(state.updateNotifications(
                            context, state.notifications.indexOf(element)));
                      }
                    }
                    await Future.wait(futures);
                    setState(() {
                      _selected.clear();
                      _selectionMode = false;
                    });
                  },
            icon: const Icon(Icons.mark_email_unread),
          ),
          IconButton(
            onPressed: !NotificationsService.isAvailable()
                ? null
                : () async {
                    // Before the dialog: a switch while it is open must not
                    // send these ids under the next account.
                    final epoch = AccountEpoch.current;
                    final ids =
                        _selected.map((e) => e.id).toList(growable: false);
                    final confirmed = await showAdaptiveDialog(
                      context: context,
                      builder: (_) => AlertDialog.adaptive(
                        title: const Text('Confirmation'),
                        content: const Text(
                            "Do you want to permanently delete selected notifications?"),
                        actions: <Widget>[
                          TextButton(
                            child: const Text('Cancel'),
                            onPressed: () => Navigator.pop(context, false),
                          ),
                          TextButton(
                              child: const Text('OK'),
                              onPressed: () => Navigator.pop(context, true)),
                        ],
                      ),
                    );
                    if (confirmed is bool && confirmed) {
                      await state.deleteNotifications(ids, epoch: epoch);
                      setState(() {
                        _selected.clear();
                        _selectionMode = false;
                      });
                    }
                  },
            icon: const Icon(Icons.delete),
          ),
        ]);
      }

      return Scaffold(
          appBar: appBar.getAppBar(context, appBarActions),
          body: RefreshIndicator(
              onRefresh: () async {
                HapticFeedbackProxy.lightImpact();
                state.loadNotifications(context);
              },
              child: Scrollbar(
                  child: state.notifications.isEmpty
                      ? const Center(child: Text("No Notifications"))
                      : SectionedListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          sections: [
                            ListSection<app.Notification>(
                              id: "notifications",
                              items: state.notifications,
                              keyOf: (notification) => notification.id,
                              itemBuilder: (context, notification, position) {
                                // Index as of this build, which the callbacks
                                // below address the notification by.
                                final i = state.notifications.indexOf(notification);
                                return GroupedListTile(
                                    position: position,
                                    hairlineInset: _selectionMode
                                        ? GroupedListTile.insetIconLeading
                                        : GroupedListTile.insetNoLeading,
                                    child: Dismissible(
                                        background: Container(
                                          alignment: Alignment.centerRight,
                                          padding: Spacing.inset,
                                          color: context.appColors.warn,
                                          // Black, not white: white on the warn
                                          // fill is 2.6:1, black is 8:1.
                                          child: const Icon(
                                            Icons.delete,
                                            color: Colors.black,
                                          ),
                                        ),
                                        confirmDismiss: (_) {
                                          final b = NotificationsService.isAvailable();
                                          if (!b) {
                                            Toast.showToastNoContext("Currently unavailable");
                                          }
                                          return Future.value(
                                              b);
                                        },
                                        direction: DismissDirection.endToStart,
                                        onDismissed: (_) {
                                          final id = state.notifications[i].id;
                                          // Drop it from the list synchronously -
                                          // deleteNotifications only sends the
                                          // request, and the list otherwise waits
                                          // for the delete-many push to remove
                                          // it, leaving this now-gone Dismissible
                                          // in the tree with its neighbours still
                                          // sliced for its old position. A push
                                          // that arrives afterwards removing the
                                          // same id is then a no-op (removeWhere
                                          // on an absent id matches nothing). A
                                          // failed delete is reported by
                                          // deleteNotifications itself (a toast
                                          // via ErrorReporter), and the next
                                          // successful loadNotifications brings
                                          // the row back.
                                          state.notifications
                                              .removeWhere((n) => n.id == id);
                                          state.notifyListeners();
                                          state.deleteNotifications([id]);
                                        },
                                        key: ValueKey<String>(
                                            state.notifications[i].id),
                                        child: ListTile(
                                          leading: !_selectionMode
                                              ? null
                                              : Column(
                                                  mainAxisAlignment:
                                                      MainAxisAlignment.center,
                                                  children: [
                                                      Icon(
                                                        _selected.contains(state
                                                                .notifications[i])
                                                            ? Icons.check_circle
                                                            : Icons.circle_outlined,
                                                        color: context.appColors.appInk,
                                                      )
                                                    ]),
                                          title: Row(
                                            children: [
                                              Text(state.notifications[i].title),
                                              Badge(
                                                // backgroundColor below is
                                                // transparent, so this icon sits
                                                // directly on the page surface.
                                                label: Icon(
                                                  Icons.circle_notifications,
                                                  size: 12,
                                                  color: context.appColors.warnInk,
                                                ),
                                                isLabelVisible:
                                                    !state.notifications[i].isRead,
                                                alignment:
                                                    AlignmentDirectional.topCenter,
                                                largeSize: 16,
                                                backgroundColor: Colors.transparent,
                                                child: state.notifications[i].isRead
                                                    ? null
                                                    : const Text(""),
                                              )
                                            ],
                                          ),
                                          subtitle: Text(_format.format(
                                              state.notifications[i].createdAt())),
                                          onTap: () {
                                            if (_selectionMode) {
                                              setState(() {
                                                _selected.contains(
                                                        state.notifications[i])
                                                    ? _selected.remove(
                                                        state.notifications[i])
                                                    : _selected.add(
                                                        state.notifications[i]);
                                              });
                                            } else {
                                              if (!state.notifications[i].isRead) {
                                                state.notifications[i].isRead =
                                                    true;
                                                state.updateNotifications(
                                                    context, i);
                                              }
                                              state.notifications[i].show(context);
                                            }
                                          },
                                          onLongPress: _selectionMode
                                              ? null
                                              : () {
                                                  setState(() {
                                                    _selectionMode = true;
                                                    _selected.add(
                                                        state.notifications[i]);
                                                  });
                                                },
                                        )));
                              },
                            ),
                          ],
                        ))));
    });
  }
}
