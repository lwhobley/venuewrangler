import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../venues/application/venues_providers.dart';
import '../../workforce/application/workforce_providers.dart';
import '../../workforce/domain/workforce_models.dart';
import '../domain/review_mentions.dart';

class ReviewMentionsScreen extends ConsumerWidget {
  const ReviewMentionsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Review mentions')),
      body: venue == null
          ? const Center(child: Text('Select a venue first.'))
          : _VenueReview(key: ValueKey(venue.id), venueId: venue.id),
    );
  }
}

class _VenueReview extends ConsumerStatefulWidget {
  const _VenueReview({super.key, required this.venueId});

  final String venueId;

  @override
  ConsumerState<_VenueReview> createState() => _VenueReviewState();
}

class _VenueReviewState extends ConsumerState<_VenueReview> {
  final _review = TextEditingController();
  final _confirmed = <String, String>{};
  String? _scannedText;
  int _scanGeneration = 0;

  @override
  void dispose() {
    _review.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rosterProvider = rosterForVenueProvider(widget.venueId);
    return ref.watch(rosterProvider).when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Could not load the venue roster.'),
                TextButton(
                  onPressed: () => ref.invalidate(rosterProvider),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
          data: _buildForm,
        );
  }

  Widget _buildForm(List<RosterMember> roster) {
    final scanned = _scannedText;
    final matches =
        scanned == null ? null : matchReviewMentions(scanned, roster);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Open your venue on Google Maps, sort reviews by Newest, and paste '
          'one review below. The pasted text stays on this screen.',
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _review,
          decoration: const InputDecoration(
            labelText: 'Google review text',
            border: OutlineInputBorder(),
          ),
          minLines: 4,
          maxLines: 8,
          maxLength: 12000,
          onChanged: (_) => setState(() {
            _scannedText = null;
            _confirmed.clear();
          }),
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: _review.text.trim().isEmpty
              ? null
              : () => setState(() {
                    _scannedText = _review.text;
                    _confirmed.clear();
                    _scanGeneration++;
                  }),
          child: const Text('Find staff mentions'),
        ),
        if (matches != null) ...[
          const SizedBox(height: 16),
          Text(
            matches.isEmpty
                ? 'No staff names found'
                : 'Possible staff mentions',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          for (final match in matches) ...[
            if (match.candidates.length == 1)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(match.candidates.single.displayName!),
                subtitle: Text('Matched “${match.mention}”'),
              )
            else
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: DropdownButtonFormField<String>(
                  key: ValueKey(
                    (
                      _scanGeneration,
                      match.mention,
                      Object.hashAll(
                        match.candidates.map((member) => member.userId),
                      ),
                    ),
                  ),
                  initialValue: match.candidates.any(
                    (member) => member.userId == _confirmed[match.mention],
                  )
                      ? _confirmed[match.mention]
                      : null,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: 'Who was mentioned as “${match.mention}”?',
                  ),
                  items: [
                    for (final (index, member) in match.candidates.indexed)
                      DropdownMenuItem(
                        value: member.userId,
                        child: Text(
                          '${member.displayName} · ${member.role.replaceAll('_', ' ')}'
                          ' (${index + 1})',
                        ),
                      ),
                  ],
                  onChanged: (id) {
                    if (id != null) {
                      setState(() => _confirmed[match.mention] = id);
                    }
                  },
                ),
              ),
          ],
        ],
      ],
    );
  }
}
