# Deterministic graph layout

This allocation-free Odin layout starts from a golden-angle spiral. Stable
input order gives repeatable positions. Check the results of `reset`,
`add_edge` and `move`, then call `step` until `State.active` is false.

Each distinct page pair gets one spring. Self-links get none. Published links
take precedence and use the default length. For leads and suggestions, the
core computes Sørensen–Dice overlap on distinct filtered passage words.
Greater overlap makes the spring shorter and stronger. Repulsion and other
links also affect the final distance.

The solver allows 1,000 nodes, 8,000 springs and 1,200 ticks. Library snapshots
allow 500 pages and 4,000 Wiki relationships.

Run `odin run build.odin -file -- test` from the root. Check readability and
performance [in the browser](../../docs/TESTING.md#browser-and-manual-acceptance).
