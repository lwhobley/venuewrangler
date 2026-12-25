import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/paged_rows.dart';
import '../../../core/network/retry_created_row.dart';
import '../../../core/errors/app_error.dart';
import '../../../core/errors/unapplied_update.dart';
import '../domain/crm_beo.dart';
import '../domain/crm_beo_charge.dart';
import '../domain/crm_contract.dart';
import '../domain/crm_lead.dart';
import 'crm_search_filter.dart';

abstract class CrmRepository {
  Future<List<CrmLead>> getLeads({
    required String venueId,
    String? search,
  });
  Future<CrmLead> createLead({
    String? requestId,
    required String venueId,
    required String fullName,
    String? email,
    String? phone,
    String? company,
    String? source,
    int? estimatedValueCents,
  });
  Future<void> updateLeadStatus({
    required String leadId,
    required String status,
  });

  Future<List<CrmNote>> getNotes({required String leadId});
  Future<void> addNote({
    String? requestId,
    required String venueId,
    required String leadId,
    required String text,
  });

  Future<List<CrmActivityLogEntry>> getActivity({
    required String leadId,
    int limit = 50,
  });

  Future<List<CrmBeo>> getBeos({required String venueId});
  Future<CrmBeo> createBeo({
    String? requestId,
    required String venueId,
    String? leadId,
    required String eventName,
    DateTime? eventDate,
    int? guestCount,
    String? venueSpace,
  });

  /// Saves the details that differ between [original] and [edited]. Only those columns are
  /// sent, so a change someone else made to another detail meanwhile is kept.
  Future<void> updateBeo({required CrmBeo original, required CrmBeo edited});
  Future<void> updateBeoStatus({required String beoId, required String status});
  Future<List<CrmBeoCharge>> getBeoCharges({required String beoId});
  Future<void> addBeoCharge({
    String? requestId,
    required String beoId,
    required String venueId,
    required String description,
    required String category,
    required int amountCents,
  });
  Future<void> deleteBeoCharge({required String chargeId});
  Future<({String contractId, bool alreadyExisted})> convertBeoToContract({
    required String beoId,
  });

  Future<List<CrmContract>> getContracts({required String venueId});
  Future<void> updateContractStatus({
    required String contractId,
    required String status,
  });

  /// Records that the client signed (offline or in person). The database snapshots a hash of the
  /// contract terms plus who recorded it and when, and freezes the terms. This is the only way a
  /// contract can become partially/fully signed.
  Future<void> recordContractSignature({
    required String contractId,
    required String signerName,
    bool fullySigned = true,
    String? note,
  });

  Future<List<CrmForecastRow>> getForecast({required String venueId});
  Future<List<CrmStaleLead>> getStaleLeads({
    required String venueId,
    int days = 5,
  });

  /// Renders [templateId] against [leadId]/[beoId] context and sends it to [to] via the
  /// `crm-send-email` Edge Function (the only place an email template is ever actually
  /// delivered — see that function's header comment).
  Future<void> sendTemplateEmail({
    required String templateId,
    String? leadId,
    String? beoId,
    required String to,
  });
}

class SupabaseCrmRepository implements CrmRepository {
  SupabaseCrmRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<CrmLead>> getLeads({
    required String venueId,
    String? search,
  }) async {
    final rows = await fetchAllRows((from, to) {
      var query = _client
          .from('crm_leads')
          .select()
          .eq('venue_id', venueId)
          .isFilter('deleted_at', null);
      if (search != null && search.trim().isNotEmpty) {
        query = query.or(crmLeadSearchFilter(search.trim()));
      }
      return query
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to);
    });
    return rows.map(CrmLead.fromJson).toList();
  }

  @override
  Future<CrmLead> createLead({
    String? requestId,
    required String venueId,
    required String fullName,
    String? email,
    String? phone,
    String? company,
    String? source,
    int? estimatedValueCents,
  }) async {
    final response = await createVenueRow(
      _client,
      'crm_leads',
      {
        'venue_id': venueId,
        'full_name': fullName,
        if (email != null) 'email': email,
        if (phone != null) 'phone': phone,
        if (company != null) 'company': company,
        if (source != null) 'source': source,
        if (estimatedValueCents != null)
          'estimated_value_cents': estimatedValueCents,
      },
      requestId: requestId,
    );
    return CrmLead.fromJson(response);
  }

  @override
  Future<void> updateLeadStatus({
    required String leadId,
    required String status,
  }) async {
    final row = await _client
        .from('crm_leads')
        .update({'status': status})
        .eq('id', leadId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'crm_leads', leadId),
        denialMessage: 'Lead status update was not applied',
      );
    }
  }

  @override
  Future<List<CrmNote>> getNotes({required String leadId}) async {
    final response = await _client
        .from('crm_notes')
        .select()
        .eq('lead_id', leadId)
        .order('created_at', ascending: false)
        .limit(50);
    return (response as List<dynamic>)
        .map((row) => CrmNote.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<void> addNote({
    String? requestId,
    required String venueId,
    required String leadId,
    required String text,
  }) async {
    await createVenueRow(
      _client,
      'crm_notes',
      {'venue_id': venueId, 'lead_id': leadId, 'text': text},
      requestId: requestId,
    );
  }

  @override
  Future<List<CrmActivityLogEntry>> getActivity({
    required String leadId,
    int limit = 50,
  }) async {
    final response = await _client
        .from('crm_activity_log')
        .select()
        .eq('lead_id', leadId)
        .order('created_at', ascending: false)
        .limit(limit);
    return (response as List<dynamic>)
        .map((row) => CrmActivityLogEntry.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<List<CrmBeo>> getBeos({required String venueId}) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('crm_beos')
          .select()
          .eq('venue_id', venueId)
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to),
    );
    return rows.map(CrmBeo.fromJson).toList();
  }

  @override
  Future<CrmBeo> createBeo({
    String? requestId,
    required String venueId,
    String? leadId,
    required String eventName,
    DateTime? eventDate,
    int? guestCount,
    String? venueSpace,
  }) async {
    final response = await createVenueRow(
      _client,
      'crm_beos',
      {
        'venue_id': venueId,
        if (leadId != null) 'lead_id': leadId,
        'event_name': eventName,
        if (eventDate != null)
          'event_date': eventDate.toUtc().toIso8601String(),
        if (guestCount != null) 'guest_count': guestCount,
        if (venueSpace != null) 'venue_space': venueSpace,
      },
      requestId: requestId,
    );
    return CrmBeo.fromJson(response);
  }

  @override
  Future<void> updateBeo({
    required CrmBeo original,
    required CrmBeo edited,
  }) async {
    final before = original.toEditableColumns();
    final changes = {
      for (final entry in edited.toEditableColumns().entries)
        if (entry.value != before[entry.key]) entry.key: entry.value,
    };
    if (changes.isEmpty) return;
    final row = await _client
        .from('crm_beos')
        .update(changes)
        .eq('id', original.id)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'crm_beos', original.id),
        denialMessage: 'BEO update was not applied',
      );
    }
  }

  @override
  Future<void> updateBeoStatus({
    required String beoId,
    required String status,
  }) async {
    final row = await _client
        .from('crm_beos')
        .update({'status': status})
        .eq('id', beoId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'crm_beos', beoId),
        denialMessage: 'BEO status update was not applied',
      );
    }
  }

  @override
  Future<List<CrmBeoCharge>> getBeoCharges({required String beoId}) async {
    final response = await fetchAllRows(
      (from, to) => _client
          .from('crm_beo_charges')
          .select()
          .eq('beo_id', beoId)
          .order('created_at')
          .order('id')
          .range(from, to),
    );
    return (response as List<dynamic>)
        .map((row) => CrmBeoCharge.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<void> addBeoCharge({
    String? requestId,
    required String beoId,
    required String venueId,
    required String description,
    required String category,
    required int amountCents,
  }) async {
    await createVenueRow(
      _client,
      'crm_beo_charges',
      {
        'beo_id': beoId,
        'venue_id': venueId,
        'description': description,
        'category': category,
        'amount_cents': amountCents,
      },
      requestId: requestId,
    );
  }

  @override
  Future<void> deleteBeoCharge({required String chargeId}) async {
    final row = await _client
        .from('crm_beo_charges')
        .delete()
        .eq('id', chargeId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'crm_beo_charges', chargeId),
        denialMessage: 'Charge deletion was not applied',
      );
    }
  }

  @override
  Future<({String contractId, bool alreadyExisted})> convertBeoToContract({
    required String beoId,
  }) async {
    final response = await _client.rpc(
      'convert_beo_to_contract',
      params: {'p_beo_id': beoId},
    );
    if (response is! List || response.isEmpty) {
      throw const UnknownError(
        'Could not convert this BEO to a contract. Please try again.',
      );
    }
    final first = response.first;
    if (first is! Map) {
      throw const UnknownError(
        'Could not convert this BEO to a contract. Please try again.',
      );
    }
    final row = Map<String, dynamic>.from(first);
    return (
      contractId: row['contract_id'] as String,
      alreadyExisted: row['already_existed'] as bool,
    );
  }

  @override
  Future<List<CrmContract>> getContracts({required String venueId}) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('crm_contracts')
          .select()
          .eq('venue_id', venueId)
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to),
    );
    return rows.map(CrmContract.fromJson).toList();
  }

  @override
  Future<void> updateContractStatus({
    required String contractId,
    required String status,
  }) async {
    final row = await _client
        .from('crm_contracts')
        .update({'status': status})
        .eq('id', contractId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'crm_contracts', contractId),
        denialMessage: 'Contract status update was not applied',
      );
    }
  }

  @override
  Future<void> recordContractSignature({
    required String contractId,
    required String signerName,
    bool fullySigned = true,
    String? note,
  }) async {
    await _client.rpc(
      'record_contract_signature',
      params: {
        'p_contract_id': contractId,
        'p_signer_name': signerName,
        'p_fully_signed': fullySigned,
        'p_note': note,
      },
    );
  }

  @override
  Future<List<CrmForecastRow>> getForecast({required String venueId}) async {
    final response = await _client.rpc(
      'crm_pipeline_forecast',
      params: {'p_venue_id': venueId},
    );
    return (response as List<dynamic>)
        .map((row) => CrmForecastRow.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<List<CrmStaleLead>> getStaleLeads({
    required String venueId,
    int days = 5,
  }) async {
    final response = await _client.rpc(
      'crm_stale_leads',
      params: {'p_venue_id': venueId, 'p_days': days},
    );
    return (response as List<dynamic>)
        .map((row) => CrmStaleLead.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<void> sendTemplateEmail({
    required String templateId,
    String? leadId,
    String? beoId,
    required String to,
  }) async {
    try {
      await _client.functions.invoke(
        'crm-send-email',
        body: {
          'template_id': templateId,
          if (leadId != null) 'lead_id': leadId,
          if (beoId != null) 'beo_id': beoId,
          'to': to,
        },
      );
    } on FunctionException catch (error) {
      throw _mapSendEmailError(error);
    }
  }

  AppError _mapSendEmailError(FunctionException error) {
    final details = error.details;
    final code = details is Map ? details['error'] as String? : null;

    return switch (code) {
      'forbidden' => const PermissionDeniedError(
          'Only a venue manager can send this template.',
        ),
      'template_not_found' => const NotFoundError(
          'That email template could not be found.',
        ),
      'missing_or_invalid_to_address' => const UnknownError(
          'Enter a valid recipient email address.',
        ),
      'email_not_configured' => const UnknownError(
          'Email sending is not configured yet. Please try again later.',
        ),
      'email_send_failed' => const UnknownError(
          'The email could not be sent. Please try again.',
        ),
      'invalid_or_expired_session' => const AuthError(
          'Your session has expired. Please sign in again.',
        ),
      _ => error.status >= 500
          ? const UnknownError('Email is temporarily unavailable.')
          : const UnknownError('Something went wrong. Please try again.'),
    };
  }
}
