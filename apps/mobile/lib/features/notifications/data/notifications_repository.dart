import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../domain/notification_event.dart';

abstract interface class NotificationsRepository {
  Future<String> registerPushToken({
    required String venueId,
    required String token,
    required String platform,
    String? revocationSecret,
  });
  Future<void> unregisterPushToken(String token, {String? revocationSecret});

  Future<List<NotificationEvent>> getNotifications({
    required String venueId,
    int limit = 50,
  });

  Future<int> unreadCount({required String venueId});

  Future<void> markAsRead({required String notificationId});

  Future<void> markAllAsRead({required String venueId});
}

class SupabaseNotificationsRepository implements NotificationsRepository {
  const SupabaseNotificationsRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<void> unregisterPushToken(
    String token, {
    String? revocationSecret,
  }) async {
    if (revocationSecret == null) {
      await _client.rpc('unregister_push_token', params: {'p_token': token});
      return;
    }
    final revoked = await _client.rpc(
      'revoke_device_push_token',
      params: {
        'p_token': token,
        'p_revocation_secret': revocationSecret,
      },
    );
    if (revoked != true) {
      throw const PermissionDeniedError(
        'Device token revocation was not verified.',
      );
    }
  }

  @override
  Future<String> registerPushToken({
    required String venueId,
    required String token,
    required String platform,
    String? revocationSecret,
  }) async {
    try {
      final res = await _client.rpc(
        revocationSecret == null
            ? 'register_push_token'
            : 'register_push_token_for_device',
        params: {
          'p_venue_id': venueId,
          'p_token': token,
          'p_platform': platform,
          if (revocationSecret != null) 'p_revocation_secret': revocationSecret,
        },
      );
      return res as String;
    } on PostgrestException catch (e) {
      if (e.code == '42501') {
        throw const PermissionDeniedError(
          'Unable to register push token: permission denied.',
        );
      }
      throw const UnknownError(
        'Could not turn on notifications for this device. Please try again.',
      );
    } catch (_) {
      throw const UnknownError(
        'Could not turn on notifications for this device. Please try again.',
      );
    }
  }

  @override
  Future<List<NotificationEvent>> getNotifications({
    required String venueId,
    int limit = 50,
  }) async {
    try {
      final rows = await _client.rpc(
        'notification_feed_for_me',
        params: {'p_venue_id': venueId, 'p_limit': limit},
      ) as List<dynamic>;

      return rows
          .map((r) => NotificationEvent.fromMap(r as Map<String, dynamic>))
          .toList();
    } on PostgrestException catch (e) {
      if (e.code == '42501') {
        throw const PermissionDeniedError();
      }
      throw const UnknownError(
        'Could not load notifications. Please try again.',
      );
    } catch (_) {
      throw const UnknownError(
        'Could not load notifications. Please try again.',
      );
    }
  }

  @override
  Future<int> unreadCount({required String venueId}) async {
    return await _client.rpc<int>(
      'unread_notification_count_for_me',
      params: {'p_venue_id': venueId},
    );
  }

  @override
  Future<void> markAsRead({required String notificationId}) async {
    try {
      await _client.rpc(
        'mark_notification_read_for_me',
        params: {'p_event_id': notificationId},
      );
    } on PostgrestException catch (e) {
      if (e.code == '42501') {
        throw const PermissionDeniedError();
      }
      throw const UnknownError(
        'Could not mark the notification as read. Please try again.',
      );
    } catch (_) {
      throw const UnknownError(
        'Could not mark the notification as read. Please try again.',
      );
    }
  }

  @override
  Future<void> markAllAsRead({required String venueId}) async {
    try {
      await _client.rpc(
        'mark_all_notifications_read_for_me',
        params: {'p_venue_id': venueId},
      );
    } on PostgrestException catch (e) {
      if (e.code == '42501') {
        throw const PermissionDeniedError();
      }
      throw const UnknownError(
        'Could not mark notifications as read. Please try again.',
      );
    } catch (_) {
      throw const UnknownError(
        'Could not mark notifications as read. Please try again.',
      );
    }
  }
}
