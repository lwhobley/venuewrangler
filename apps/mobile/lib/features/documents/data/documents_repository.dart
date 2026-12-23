import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/errors/unapplied_update.dart';
import '../../../core/network/paged_rows.dart';
import '../domain/venue_document.dart';

/// Reads go straight through RLS (public.documents' category-aware select policy, see
/// supabase/migrations/20261003003000) — this repository does not duplicate that check. Writes
/// (upload) can only go through the documents-upload Edge Function: the table has no insert
/// policy for `authenticated` at all, since RLS cannot verify a ClamAV scan happened.
abstract interface class DocumentsRepository {
  Future<List<VenueDocument>> getDocuments({required String venueId});

  /// A retry with the same [requestId] returns the document already saved under it instead of
  /// storing the file again.
  Future<String> uploadDocument({
    String? requestId,
    required String venueId,
    required String title,
    required String category,
    required String fileName,
    String? localFilePath,
    Uint8List? bytes,
  });

  Future<void> deleteDocument({required String documentId});

  /// Short-lived (120s) signed URL for viewing/downloading a document, via the staff-documents
  /// bucket's own category-aware select policy — direct policy-based access, same pattern as
  /// incident-evidence/checklist-evidence, not an Edge Function. Unlike legacy's presigned S3
  /// URL, this does not set a Content-Disposition override (see this feature's README for why)
  /// — the browser/OS picks inline-vs-download based on mime type on its own.
  Future<String> getSignedUrl({required String storagePath});
}

class SupabaseDocumentsRepository implements DocumentsRepository {
  const SupabaseDocumentsRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<VenueDocument>> getDocuments({required String venueId}) async {
    try {
      final rows = await fetchAllRows(
        (from, to) => _client
            .from('documents')
            .select()
            .eq('venue_id', venueId)
            .order('created_at', ascending: false)
            .order('id')
            .range(from, to),
      );
      return rows.map(VenueDocument.fromJson).toList(growable: false);
    } on PostgrestException {
      throw const NetworkError();
    }
  }

  @override
  Future<String> uploadDocument({
    String? requestId,
    required String venueId,
    required String title,
    required String category,
    required String fileName,
    String? localFilePath,
    Uint8List? bytes,
  }) async {
    // 10MB cap matches documents-upload's own check; failing fast client-side avoids a
    // pointless base64-encoded multi-MB round trip (or OOM) when the file is already too large.
    const maxBytes = 10 * 1024 * 1024;
    // Web hands over the bytes (no file path exists there); other platforms a path on disk.
    final Uint8List fileBytes;
    if (bytes != null) {
      if (bytes.length > maxBytes) {
        throw const UnknownError('That file is too large (max 10MB).');
      }
      fileBytes = bytes;
    } else if (localFilePath != null) {
      final file = File(localFilePath);
      if (!await file.exists()) {
        throw const UnknownError('The selected file could not be found.');
      }
      if (await file.length() > maxBytes) {
        throw const UnknownError('That file is too large (max 10MB).');
      }
      fileBytes = await file.readAsBytes();
      if (fileBytes.length > maxBytes) {
        throw const UnknownError('That file is too large (max 10MB).');
      }
    } else {
      throw const UnknownError('The selected file could not be found.');
    }

    try {
      final response = await _client.functions.invoke(
        'documents-upload',
        body: {
          if (requestId != null) 'request_id': requestId,
          'venue_id': venueId,
          'title': title,
          'file_name': fileName,
          // documents-upload trusts the magic-byte-detected MIME over this claim (see
          // _shared/document-bytes.ts); a generic value here is always accepted as a "claim",
          // never relied on for the actual stored mime_type.
          'mime_type': 'application/octet-stream',
          'category': category,
          'data_base64': base64Encode(fileBytes),
        },
      );
      final data = response.data;
      final id = (data is Map ? data['id'] : null) as String?;
      if (id == null) {
        throw const UnknownError(
          'The document could not be uploaded. Please try again.',
        );
      }
      return id;
    } on FunctionException catch (error) {
      throw _mapFunctionException(error);
    } on AppError {
      rethrow;
    } catch (_) {
      throw const NetworkError();
    }
  }

  @override
  Future<void> deleteDocument({required String documentId}) async {
    try {
      // Prefer RETURNING on the delete itself: a follow-up SELECT can miss
      // manager-only categories (`form`/`other`) for staff, which made a blocked
      // delete look like success.
      final deleted = await _client
          .from('documents')
          .delete()
          .eq('id', documentId)
          .select('id')
          .maybeSingle();
      if (deleted != null) return;
      final stillVisible = await rowExistsById(
        _client,
        'documents',
        documentId,
      );
      if (stillVisible) {
        throw const PermissionDeniedError(
          'Only venue managers can delete documents.',
        );
      }
      // Invisible after a zero-row delete: already gone, or a manager-only row the
      // caller cannot SELECT (RLS "404 not 403"). Either way the delete did not apply.
      throw const NotFoundError('That document is no longer available.');
    } on AppError {
      rethrow;
    } on PostgrestException {
      throw const NetworkError();
    }
  }

  @override
  Future<String> getSignedUrl({required String storagePath}) async {
    try {
      return await _client.storage
          .from('staff-documents')
          .createSignedUrl(storagePath, 120);
    } on StorageException catch (error) {
      if (error.statusCode == '404') {
        throw const NotFoundError('That document is no longer available.');
      }
      throw const NetworkError();
    }
  }

  AppError _mapFunctionException(FunctionException error) {
    final details = error.details;
    final rawMessage = details is Map ? details['error'] as String? : null;

    if (error.status == 403) {
      return const PermissionDeniedError(
        'Only venue managers can upload documents.',
      );
    }
    if (error.status == 503) {
      // documents-upload returns 503 on either a Storage upload failure or the ClamAV scan
      // being unreachable/unconfigured (fail-closed) — both are "try again shortly", not a
      // validation error, from the user's perspective.
      return const UnknownError(
        'Document storage is temporarily unavailable. Please try again shortly.',
      );
    }
    if (error.status == 400 && rawMessage != null) {
      // documents-upload's 400 bodies are already user-facing validation messages (e.g.
      // "Unsupported file type...", "Invalid PDF file.") — show them verbatim rather than
      // re-wording.
      return UnknownError(rawMessage);
    }
    if (rawMessage == 'invalid_or_expired_session') {
      return const AuthError('Your session has expired. Please sign in again.');
    }
    return const UnknownError(
      'The document could not be uploaded. Please try again.',
    );
  }
}
