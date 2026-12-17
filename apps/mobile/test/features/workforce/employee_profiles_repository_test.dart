import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/workforce/data/employee_profiles_repository.dart';

void main() {
  test(
      "a venue's photos load in one query and one signing call, however many "
      'people have one', () async {
    const people = 50;
    const unsignable = 'org-1/venue-1/user-7.photo';
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://profiles.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        final Object body;
        if (r.url.path == '/rest/v1/staff_photos') {
          body = [
            for (var i = 0; i < people; i++)
              {
                'user_id': 'user-$i',
                'storage_path': 'org-1/venue-1/user-$i.photo',
                'updated_at': '2026-01-01T00:00:00+00:00',
              },
          ];
        } else {
          final paths = (jsonDecode(r.body) as Map)['paths'] as List;
          body = [
            for (final path in paths)
              path == unsignable
                  ? {'path': path, 'error': 'Object not found'}
                  : {
                      'path': path,
                      'signedURL': '/object/sign/profile-photos/$path?token=t',
                    },
          ];
        }
        return http.Response(
          jsonEncode(body),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);

    final photos = await SupabaseEmployeeProfilesRepository(client)
        .fetchVenuePhotos('venue-1');

    expect(requests, hasLength(2));
    expect(requests[0].method, 'GET');
    expect(requests[0].url.path, '/rest/v1/staff_photos');
    expect(requests[0].url.queryParameters['venue_id'], 'eq.venue-1');
    expect(requests[1].method, 'POST');
    expect(requests[1].url.path, '/storage/v1/object/sign/profile-photos');
    expect((jsonDecode(requests[1].body) as Map)['paths'], hasLength(people));

    // Same URL shape as the single-photo path: signed, then versioned by the row's revision.
    expect(
      photos['user-0']!.url,
      'https://profiles.test/storage/v1/object/sign/profile-photos/'
      'org-1/venue-1/user-0.photo?token=t&v=2026-01-01T00%3A00%3A00%2B00%3A00',
    );
    expect(photos['user-0']!.revision, '2026-01-01T00:00:00+00:00');
    // A photo that could not be signed is left out, so that avatar falls back to initials.
    expect(photos, hasLength(people - 1));
    expect(photos.containsKey('user-7'), isFalse);
  });
}
