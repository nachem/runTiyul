# Release Notes Index

Last reviewed: 2027-01-01

This page is the durable index and policy for RunTiyul release notes. Detailed,
authored notes live under [`releases/`](releases/) and are also used verbatim as
the corresponding GitHub Release body.

## Release-note contract

Every public release must, in the same commit that is tagged:

1. Update `pubspec.yaml` to the release semantic version and a monotonically
   increasing build number.
2. Add a non-empty `docs/wiki/releases/vMAJOR.MINOR.PATCH.md` whose filename
   exactly matches the Git tag.
3. Add the release to this index and update
   [Release & Distribution](07-release-and-distribution.md).
4. Update [the wiki index](INDEX.md) when release status, validation evidence,
   priorities, or the last-reviewed date changes.
5. Include user-visible highlights, fixes, validation actually performed,
   downloads/install notes, licensing changes, and unresolved limitations.
6. Run the documented validation and verify local Markdown links before tagging.

The release workflow enforces items 1 and 2 before starting Android or iOS
builds. A mismatched tag/version or missing/empty note file fails the release.
Do not create a tag first and write notes afterward.

## Releases

| Version | Date | Status | Summary |
| --- | --- | --- | --- |
| [v1.4.11](releases/v1.4.11.md) | 2027-01-02 | Release candidate | Voice instructions recover during a run, confusing forks are announced, and the run map follows the runner with a direction arrow. |
| [v1.4.10](releases/v1.4.10.md) | 2027-01-02 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.10) | Plan route: search places and online routes inside the route editor, add them whole or in part, and edit on a full map. |
| [v1.4.9](releases/v1.4.9.md) | 2027-01-02 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.9) | Online routes on the map with details, height profiles, run statistics and laps, and quieter turn alerts. |
| [v1.4.8](releases/v1.4.8.md) | 2027-01-01 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.8) | Full-size main map view of the active run with route, track, guidance, and position tracking while recording continues, and online search for OpenStreetMap routes, places, and nature areas. |
| [v1.4.7](releases/v1.4.7.md) | 2026-09-28 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.7) | Return-to-start planning, overlap-aware out-and-back progress, and explicit mid-run guidance to start or a selected route point. |
| [v1.4.6](releases/v1.4.6.md) | 2026-09-24 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.6) | Curved path/track snap candidates, near-exact endpoint preservation, and connected hairpin editing. |
| [v1.4.5](releases/v1.4.5.md) | 2026-09-23 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.5) | Live checkpoint route preview, wider candidate routing, bounded short-gap connections, and exact-preview saving. |
| [v1.4.4](releases/v1.4.4.md) | 2026-09-23 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.4) | Mapped bends and T-junctions, nearby waypoint snapping with explicit direct connections, and the authorized Esri DEV workflow. |
| [v1.4.3](releases/v1.4.3.md) | 2026-09-22 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.3) | Center view preserves manual zoom and orientation; a distinct Fit route and content action intentionally adjusts zoom. |
| [v1.4.2](releases/v1.4.2.md) | 2026-09-22 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.2) | Prevents a delayed startup GPS fix from resetting toolbar zoom or current-location recenter; preserves zoom changes while GPS is pending. |
| [v1.4.1](releases/v1.4.1.md) | 2026-09-22 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.1) | Delayed-GPS resilience, zoom-preserving recenter, recording Follow/rotation fixes, raster pacing/cooldowns, and route/map hardening. |
| [v1.4.0](releases/v1.4.0.md) | 2026-08-20 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.4.0) | Adds forward mapped-trail recovery, precise two-phase maneuver guidance, route cleanup/snapping, correct Back history, and recording map tracking. |
| [v1.3.1](releases/v1.3.1.md) | 2026-08-15 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.3.1) | Releases transient navigation audio focus so interrupted music can resume after a prompt. |
| [v1.3.0](releases/v1.3.0.md) | 2026-07-27 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.3.0) | Directional off-route recovery cues, informative voice guidance, and configurable distance/time progress updates. |
| [v1.2.2](releases/v1.2.2.md) | 2026-07-22 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.2.2) | Permanent Android release signing baseline, CRLF-safe update gates, and installed-version awareness. |
| [v1.2.1](releases/v1.2.1.md) | 2026-07-22 | Unpublished | Tag workflow stopped at metadata validation because CRLF was not normalized; no artifacts or GitHub Release were published. Superseded by `v1.2.2`. |
| [v1.2.0](releases/v1.2.0.md) | 2026-07-18 | [Published](https://github.com/nachem/runTiyul/releases/tag/v1.2.0) | Offline tone/voice navigation alerts, alert previews, route-map visibility, and bottom-panel fixes. |

Earlier published releases predate the enforced authored-note contract and are
available in [GitHub Releases](https://github.com/nachem/runTiyul/releases).
