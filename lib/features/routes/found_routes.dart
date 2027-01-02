import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../core/geo/distance.dart';
import '../../core/geo/geo_bounds.dart';
import '../../core/geo/polyline_snap.dart';
import '../../core/units/formatters.dart';
import '../../services/online_route_service.dart';
import '../map/trail_map.dart';

/// The color painted on the trail, when it is mapped.
Color foundRouteColor(OnlineRoute route) => switch (route.marking) {
  'red' => Colors.red.shade700,
  'blue' => Colors.blue.shade700,
  'green' => Colors.green.shade700,
  'black' => Colors.black,
  'orange' => Colors.orange.shade800,
  'yellow' => Colors.yellow.shade800,
  'brown' => Colors.brown,
  _ => Colors.purple,
};

List<MapRouteLine> foundRouteLines(
  Iterable<OnlineRoute> routes,
  RouteLines lines, {
  bool faded = false,
}) => [
  for (final route in routes)
    for (final piece in lines.pieces[route.id] ?? const <List<LatLng>>[])
      MapRouteLine(
        points: piece,
        color: foundRouteColor(route).withValues(alpha: faded ? 0.45 : 1),
      ),
];

class FoundRouteTile extends StatelessWidget {
  const FoundRouteTile({
    super.key,
    required this.route,
    required this.lines,
    required this.onTap,
  });

  final OnlineRoute route;
  final RouteLines lines;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final facts = route.facts;
    final length = lines.lengths[route.id];
    final summary = [
      facts['Type'] ?? route.kind.label,
      ?facts['Reach'],
      ?facts['Shape'],
      if (facts['Marking'] case final marking?) '$marking marking',
      if (facts['Number'] case final number?) 'No.\u00a0$number',
      if (facts['Difficulty'] case final difficulty?) 'Difficulty: $difficulty',
    ].join(' \u2022 ');
    return ListTile(
      leading: Icon(_typeIcon(route), color: foundRouteColor(route)),
      title: Text(route.name),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(summary),
          if (route.detail.isNotEmpty)
            Text(route.detail, maxLines: 2, overflow: TextOverflow.ellipsis),
        ],
      ),
      trailing: length == null
          ? null
          : Text(
              formatDistance(length),
              style: Theme.of(context).textTheme.titleSmall,
            ),
      onTap: onTap,
    );
  }
}

IconData _typeIcon(OnlineRoute route) => switch (route.facts['Type']) {
  'Walking route' => Icons.directions_walk,
  'Running route' => Icons.directions_run,
  'Mountain bike route' => Icons.terrain,
  _ when route.kind == OnlineRouteKind.cycling => Icons.directions_bike,
  _ => Icons.hiking,
};

/// The ones of [routes] drawn under [point]. [view] is the area shown across
/// [widthPixels].
List<OnlineRoute> foundRoutesAt(
  LatLng point, {
  required GeoBounds view,
  required double widthPixels,
  required Iterable<OnlineRoute> routes,
  required RouteLines lines,
}) {
  const reachPixels = 20;
  final reach =
      const GeoDistance().metersBetween(
        LatLng(point.latitude, view.west),
        LatLng(point.latitude, view.east),
      ) /
      widthPixels *
      reachPixels;
  return [
    for (final route in routes)
      if ((lines.pieces[route.id] ?? const <List<LatLng>>[]).any(
        (piece) =>
            (nearestOnPolyline(point, piece)?.distanceMeters ??
                double.infinity) <=
            reach,
      ))
        route,
  ];
}

/// Returns the route in [near], asking which one when several share the trail.
Future<OnlineRoute?> chooseFoundRoute(
  BuildContext context,
  List<OnlineRoute> near,
  RouteLines lines,
) async {
  if (near.length < 2) return near.firstOrNull;
  return showModalBottomSheet<OnlineRoute>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          const ListTile(title: Text('Routes on this trail')),
          for (final route in near)
            FoundRouteTile(
              route: route,
              lines: lines,
              onTap: () => Navigator.pop(context, route),
            ),
        ],
      ),
    ),
  );
}
