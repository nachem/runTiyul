String formatDistance(double meters) {
  if (meters < 1000) return '${meters.round()} m';
  return '${(meters / 1000).toStringAsFixed(2)} km';
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatDuration(Duration duration) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final seconds = duration.inSeconds.remainder(60);
  return [
    if (hours > 0) hours.toString().padLeft(2, '0'),
    minutes.toString().padLeft(2, '0'),
    seconds.toString().padLeft(2, '0'),
  ].join(':');
}

String formatPace(double meters, Duration movingTime) {
  if (meters < 1 || movingTime.inSeconds < 1) return '--:-- /km';
  return '${formatPaceValue(meters * 1000 / movingTime.inMilliseconds)} /km';
}

/// Minutes and seconds per kilometre, without the unit.
String formatPaceValue(double? metersPerSecond) {
  if (metersPerSecond == null || metersPerSecond <= 0) return '--:--';
  final secondsPerKm = (1000 / metersPerSecond).round();
  final seconds = secondsPerKm.remainder(60).toString().padLeft(2, '0');
  return '${secondsPerKm ~/ 60}:$seconds';
}

/// Kilometres per hour, without the unit.
String formatSpeedValue(double? metersPerSecond) =>
    metersPerSecond == null ? '--' : (metersPerSecond * 3.6).toStringAsFixed(1);
