# Deterministic graph layout

Allocation-free Odin force layout: stable page order produces deterministic 2D
positions for navigation, not factual similarity. `State` holds positions, edges,
ticks and activity. Check `reset`, `add_edge` and `move` results; step until inactive.

Bounds: 1,000 nodes, 8,000 springs, 1,200 ticks. Self-links add no spring; parallel
relationships share one. Type/direction evidence stays separate; selection and
viewport belong to the browser. Library snapshots remain limited to 500 pages and
4,000 semantic edges; larger browser graphs and performance are unqualified.

Run `odin run build.odin -file -- test` from the root. Tests cover repeatability,
topology, stability, pinning, coincident nodes, invalid/empty input and capacity;
rendered clarity and performance need [browser checks](../../docs/TESTING.md#browser-and-manual-acceptance).
