import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/widgets/state_views.dart';

import '../../venues/application/venues_providers.dart';
import '../application/notification_routing.dart';
import '../application/notifications_providers.dart';
import '../domain/notification_event.dart';

class NotificationsScreen extends ConsumerWidget {
  const NotificationsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notificationsAsync = ref.watch(notificationsFeedProvider);
    final currentVenue = ref.watch(activeVenueProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Notifications'),
        actions: [
          if (currentVenue != null)
            IconButton(
              icon: const Icon(Icons.done_all),
              tooltip: 'Mark all as read',
              onPressed: () async {
                final container =
                    ProviderScope.containerOf(context, listen: false);
                try {
                  await container
                      .read(notificationsRepositoryProvider)
                      .markAllAsRead(venueId: currentVenue.id);
                  container.invalidate(notificationsFeedProvider);
                  container.invalidate(venueUnreadCountProvider);
                } catch (_) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Could not mark notifications as read.'),
                      ),
                    );
                  }
                }
              },
            ),
        ],
      ),
      body: notificationsAsync.when(
        data: (notifications) {
          return RefreshIndicator(
            onRefresh: () {
              ref.invalidate(venueUnreadCountProvider);
              return ref.refresh(notificationsFeedProvider.future);
            },
            child: notifications.isEmpty
                ? const CustomScrollView(
                    physics: AlwaysScrollableScrollPhysics(),
                    slivers: [
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: EmptyState(
                          icon: Icons.notifications_none,
                          message: 'No notifications yet',
                        ),
                      ),
                    ],
                  )
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    itemCount: notifications.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final item = notifications[index];
                      return _NotificationListTile(item: item);
                    },
                  ),
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, __) => ErrorState(
          message: 'Could not load notifications.',
          onRetry: () {
            ref.invalidate(venueUnreadCountProvider);
            ref.invalidate(notificationsFeedProvider);
          },
        ),
      ),
    );
  }
}

class _NotificationListTile extends ConsumerWidget {
  const _NotificationListTile({required this.item});

  final NotificationEvent item;

  IconData _iconForKind(String kind) {
    switch (kind) {
      case 'shift_assigned':
      case 'shift_swap':
        return Icons.calendar_today;
      case 'late_clock_in':
        return Icons.timer_off;
      case 'staff_request':
        return Icons.assignment;
      case 'announcement':
        return Icons.campaign;
      default:
        return Icons.notifications;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      leading: CircleAvatar(
        backgroundColor: item.isRead
            ? Theme.of(context).colorScheme.surfaceContainerHighest
            : Theme.of(context).colorScheme.primaryContainer,
        child: Icon(
          _iconForKind(item.kind),
          color: item.isRead
              ? Theme.of(context).colorScheme.onSurfaceVariant
              : Theme.of(context).colorScheme.primary,
        ),
      ),
      title: Text(
        item.title,
        style: item.isRead
            ? Theme.of(context).textTheme.bodyLarge
            : Theme.of(context).textTheme.titleMedium,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          Text(item.body),
          const SizedBox(height: 4),
          Text(
            _formatDate(item.createdAt),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
        ],
      ),
      trailing: item.isRead
          ? null
          : Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary,
                shape: BoxShape.circle,
              ),
            ),
      onTap: () async {
        final container = ProviderScope.containerOf(context, listen: false);
        if (!item.isRead) {
          try {
            await container
                .read(notificationsRepositoryProvider)
                .markAsRead(notificationId: item.id);
            container.invalidate(notificationsFeedProvider);
            container.invalidate(venueUnreadCountProvider);
          } catch (_) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Could not mark this notification as read.'),
                ),
              );
            }
            return;
          }
        }
        final route = routeForNotificationKind(item.kind);
        // maybeOf, not of: a plain MaterialApp test host (no GoRouter ancestor) should still
        // mark the notification read without crashing on navigation it can't perform.
        if (route != null && context.mounted) {
          GoRouter.maybeOf(context)?.go(route);
        }
      },
    );
  }

  String _formatDate(DateTime dt) {
    final local = dt.toLocal();
    final now = DateTime.now();
    final diff = now.difference(local);
    if (diff.inMinutes < 60) {
      return '${diff.inMinutes}m ago';
    } else if (diff.inHours < 24) {
      return '${diff.inHours}h ago';
    } else {
      return '${local.month}/${local.day}/${local.year}';
    }
  }
}
