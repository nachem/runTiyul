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
  RouteLines lines,
) => [
  for (final route in routes)
    for (final piece in lines.pieces[route.id] ?? const <List<LatLng>>[])
      MapRouteLine(points: piece, color: foundRouteColor(route)),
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
  Widget build(BuildContext context) => ListTile(
    leading: Icon(
      route.kind == OnlineRouteKind.cycling
          ? Icons.directions_bike
          : Icons.hiking,
      color: foundRouteColor(route),
    ),
    title: Text(route.name),
    subtitle: Text(
      [
        if (lines.lengths[route.id] case final meters?) formatDistance(meters),
        if (route.detail.isEmpty) route.kind.label else route.detail,
      ].join(' \u2022 '),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ),
    onTap: onTap,
  );
}

/// Returns the one of [routes] drawn under [point], asking which when several
/// share the trail there. [view] is the area shown across [widthPixels].
Future<OnlineRoute?> pickFoundRoute(
  BuildContext context, {
  required LatLng point,
  required GeoBounds view,
  required double widthPixels,
  required Iterable<OnlineRoute> routes,
  required RouteLines lines,
}) async {
  const reachPixels = 20;
  final reach =
      const GeoDistance().metersBetween(
        LatLng(point.latitude, view.west),
        LatLng(point.latitude, view.east),
      ) /
      widthPixels *
      reachPixels;
  final near = [
    for (final route in routes)
      if ((lines.pieces[route.id] ?? const <List<LatLng>>[]).any(
        (piece) =>
            (nearestOnPolyline(point, piece)?.distanceMeters ??
                double.infinity) <=
            reach,
      ))
        route,
  ];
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
