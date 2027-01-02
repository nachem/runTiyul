import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/units/formatters.dart';
import '../../models/trail_route.dart';
import '../../services/online_route_layer.dart';
import '../../services/online_route_service.dart';
import '../elevation/elevation_profile_card.dart';
import 'found_routes.dart';
import 'route_search.dart';

const _attribution = Padding(
  padding: EdgeInsets.all(4),
  child: Text(
    'Search data ${OnlineRouteService.attribution}',
    textAlign: TextAlign.center,
  ),
);

/// The places and routes of the last search.
class SearchResultsPanel extends StatelessWidget {
  const SearchResultsPanel({
    super.key,
    required this.search,
    required this.drawn,
    required this.onClose,
    required this.onOpenRoute,
    required this.onSearchAround,
    required this.onAddPlace,
  });

  final RouteSearch search;
  final RouteSelection drawn;
  final VoidCallback onClose;
  final ValueChanged<OnlineRoute> onOpenRoute;
  final ValueChanged<OnlinePlace> onSearchAround;

  /// Null while the route cannot be changed.
  final ValueChanged<OnlinePlace>? onAddPlace;

  @override
  Widget build(BuildContext context) {
    final hint = search.mapHint(drawn);
    final message = search.message;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
          child: Row(
            children: [
              FilterChip(
                label: const Text('Cycling'),
                selected: search.showCycling,
                onSelected: (value) => search.showCycling = value,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: onClose,
                    child: const Text('Back to my route'),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 8),
            children: [
              if (hint.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(hint),
                ),
              if (message.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Text(message),
                ),
              for (final place in search.places)
                ListTile(
                  leading: const Icon(Icons.place_outlined),
                  title: Text(place.name),
                  subtitle: Text(
                    '${place.category} \u2022 ${place.address}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: OutlinedButton(
                    onPressed: onAddPlace == null
                        ? null
                        : () => onAddPlace!(place),
                    child: const Text('Add point'),
                  ),
                  onTap: search.busy ? null : () => onSearchAround(place),
                ),
              for (final route in search.routes)
                FoundRouteTile(
                  route: route,
                  lines: search.lines,
                  onTap: search.busy ? null : () => onOpenRoute(route),
                ),
            ],
          ),
        ),
        _attribution,
      ],
    );
  }
}

/// RTE-019: a found route, of which the whole or a part can be added.
class FoundRoutePanel extends StatelessWidget {
  const FoundRoutePanel({
    super.key,
    required this.store,
    required this.route,
    required this.sections,
    required this.section,
    required this.preview,
    required this.selectedMeters,
    required this.partOnly,
    required this.highlight,
    required this.closeLabel,
    required this.onSection,
    required this.onPartOnly,
    required this.onSwap,
    required this.onClose,
    required this.onAdd,
    this.onAddPoint,
  });

  final AppStore store;
  final OnlineRoute route;
  final int sections;
  final int section;

  /// The whole shown section, for its height profile.
  final TrailRoute preview;
  final double selectedMeters;
  final bool partOnly;
  final ValueNotifier<LatLng?> highlight;
  final String closeLabel;
  final ValueChanged<int> onSection;
  final ValueChanged<bool> onPartOnly;
  final VoidCallback onSwap;
  final VoidCallback onClose;

  /// Null while the route cannot be changed.
  final VoidCallback? onAdd;

  /// Adds only the place that was tapped to open this route.
  final VoidCallback? onAddPoint;

  @override
  Widget build(BuildContext context) {
    final texts = Theme.of(context).textTheme;
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            children: [
              Text(route.name, style: texts.titleMedium),
              Text(
                [
                  formatDistance(preview.distanceMeters),
                  for (final key in ['Type', 'Reach', 'Shape'])
                    ?route.facts[key],
                ].join(' \u2022 '),
              ),
              if (sections > 1) ...[
                const SizedBox(height: 8),
                Text(
                  'This route has gaps on the map, so it comes in '
                  '$sections pieces. Choose the one to use.',
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    for (var index = 0; index < sections; index++)
                      ChoiceChip(
                        label: Text('Piece ${index + 1}'),
                        selected: index == section,
                        onSelected: (_) => onSection(index),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Whole route')),
                  ButtonSegment(value: true, label: Text('Part A to B')),
                ],
                selected: {partOnly},
                onSelectionChanged: (value) => onPartOnly(value.first),
              ),
              if (partOnly)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Selected: ${formatDistance(selectedMeters)}. Drag A '
                        'or B, or tap the route to move the nearer one.',
                        style: texts.bodySmall,
                      ),
                    ),
                    IconButton(
                      onPressed: onSwap,
                      tooltip: 'Swap A and B',
                      icon: const Icon(Icons.swap_horiz),
                    ),
                  ],
                ),
              if (onAddPoint case final add?)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: add,
                    icon: const Icon(Icons.add_location_alt_outlined),
                    label: const Text('Add only the tapped point'),
                  ),
                ),
              const SizedBox(height: 12),
              Text('About this route', style: texts.titleMedium),
              const SizedBox(height: 4),
              for (final fact in route.facts.entries)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 110,
                        child: Text(fact.key, style: texts.labelLarge),
                      ),
                      Expanded(child: SelectableText(fact.value)),
                    ],
                  ),
                ),
              const SizedBox(height: 16),
              ElevationProfileCard(
                subject: preview,
                load: () => store.routeElevation(preview, saved: false),
                highlight: highlight,
              ),
              _attribution,
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: FoundRouteActions(
            closeLabel: closeLabel,
            onClose: onClose,
            onAdd: onAdd,
          ),
        ),
      ],
    );
  }
}

class FoundRouteActions extends StatelessWidget {
  const FoundRouteActions({
    super.key,
    required this.closeLabel,
    required this.onClose,
    required this.onAdd,
  });

  final String closeLabel;
  final VoidCallback onClose;
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: OutlinedButton(onPressed: onClose, child: Text(closeLabel)),
      ),
      const SizedBox(width: 8),
      Expanded(
        child: FilledButton(
          onPressed: onAdd,
          child: const Text('Add to my route'),
        ),
      ),
    ],
  );
}
