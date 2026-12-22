import 'package:flutter/material.dart';

/// Sets how full a bottle is, in 5% steps. A null [percent] means nobody has said yet, which is
/// shown as such rather than as an empty bottle.
class BottleLevelControl extends StatelessWidget {
  const BottleLevelControl({
    super.key,
    required this.percent,
    required this.onChanged,
  });

  final int? percent;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final value = percent;
    void step(int by) => onChanged(((value ?? 50) + by).clamp(0, 100));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value == null ? 'Set the level' : '$value% left',
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        Row(
          children: [
            IconButton(
              tooltip: '5% less',
              onPressed: value == 0 ? null : () => step(-5),
              icon: const Icon(Icons.remove_circle_outline),
            ),
            Expanded(
              child: Slider(
                value: (value ?? 50).toDouble(),
                max: 100,
                divisions: 20,
                label: value == null ? null : '$value%',
                semanticFormatterCallback: (v) => '${v.round()}% left',
                onChanged: (v) => onChanged(v.round()),
              ),
            ),
            IconButton(
              tooltip: '5% more',
              onPressed: value == 100 ? null : () => step(5),
              icon: const Icon(Icons.add_circle_outline),
            ),
          ],
        ),
      ],
    );
  }
}
