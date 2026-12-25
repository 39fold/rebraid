#+test
package layout

import "core:math"
import "core:testing"

@(test)
invalid_configuration_and_moves_preserve_state :: proc(t: ^testing.T) {
	state: State
	testing.expect(t, reset(&state, 3))
	before := state.positions
	testing.expect(t, !reset(&state, -1))
	testing.expect(t, !reset(&state, MAX_NODES + 1))
	testing.expect(t, state.node_count == 3 && state.positions == before)
	testing.expect(t, !add_edge(&state, -1, 0))
	testing.expect(t, !add_edge(&state, 0, 3))
	testing.expect(t, !add_edge(&state, 0, 1, -0.1))
	testing.expect(t, !add_edge(&state, 0, 1, 1.1))
	testing.expect(t, !add_edge(&state, 0, 1, math.nan_f64()))
	testing.expect(t, !move(&state, -1, 0, 0, true))
	testing.expect(t, !move(&state, 3, 0, 0, true))
	testing.expect(t, !move(&state, 0, math.nan_f64(), 0, true))
	testing.expect(t, !move(&state, 0, math.inf_f64(1), 0, true))
	testing.expect(t, !move(&state, 0, 0, math.inf_f64(-1), true))
	testing.expect(t, !move(&state, 0, WORLD_LIMIT + 1, 0, true))
	testing.expect(t, state.positions == before)
}

@(test)
reset_and_force_trajectory_are_deterministic :: proc(t: ^testing.T) {
	a, b: State
	testing.expect(t, reset(&a, 24) && reset(&b, 24))
	for i in 1 ..< 24 {
		testing.expect(t, add_edge(&a, i - 1, i) && add_edge(&b, i - 1, i))
	}
	testing.expect(t, a.positions == b.positions)
	initial := a.positions
	for _ in 0 ..< 100 {
		testing.expect(t, step(&a) == step(&b))
		testing.expect(t, a.positions == b.positions)
	}
	testing.expect(t, a.positions != initial)
}

@(test)
force_run_settles_and_stays_still_until_reheated :: proc(t: ^testing.T) {
	state: State
	testing.expect(t, reset(&state, 32))
	for i in 1 ..< 32 {testing.expect(t, add_edge(&state, 0, i))}
	for _ in 0 ..< MAX_TICKS {
		energy := step(&state)
		testing.expect(t, energy >= 0 && !math.is_inf(energy) && !math.is_nan(energy))
	}
	testing.expect(t, !state.active && state.ticks <= MAX_TICKS)
	settled := state.positions
	for _ in 0 ..< 20 {testing.expect(t, step(&state) == 0)}
	testing.expect(t, state.positions == settled)
	reheat(&state)
	testing.expect(t, state.active && state.ticks == 0)
}

@(test)
pinned_drag_is_immovable_and_unpin_resumes_forces :: proc(t: ^testing.T) {
	state: State
	testing.expect(t, reset(&state, 8))
	for i in 1 ..< 8 {testing.expect(t, add_edge(&state, 0, i))}
	testing.expect(t, move(&state, 0, 1000, -700, true))
	for _ in 0 ..< MAX_TICKS {step(&state)}
	testing.expect(t, state.positions[0] == Vec2{1000, -700})
	testing.expect(t, state.velocities[0] == Vec2{})
	testing.expect(t, move(&state, 0, 1000, -700, false))
	for _ in 0 ..< 10 {step(&state)}
	testing.expect(t, state.positions[0] != Vec2{1000, -700})
}

@(test)
coincident_nodes_separate_without_nonfinite_values :: proc(t: ^testing.T) {
	state: State
	testing.expect(t, reset(&state, 12))
	for i in 0 ..< 12 {testing.expect(t, move(&state, i, 0, 0, false))}
	for _ in 0 ..< 100 {step(&state)}
	separated := false
	for i in 0 ..< 12 {
		testing.expect(t, coordinate(state.positions[i].x) && coordinate(state.positions[i].y))
		if state.positions[i] != state.positions[0] {separated = true}
	}
	testing.expect(t, separated)
}

@(test)
edge_capacity_is_explicit_and_semantic_duplicates_are_idempotent :: proc(t: ^testing.T) {
	state: State
	testing.expect(t, reset(&state, MAX_NODES))
	// Leave the final lexicographic pair unused, so a new edge can prove refusal
	// after filling the configured capacity, independent of the chosen limits.
	testing.expect(t, MAX_EDGES < MAX_NODES * (MAX_NODES - 1) / 2)
	for a := 0; a < MAX_NODES && state.edge_count < MAX_EDGES; a += 1 {
		for b := a + 1; b < MAX_NODES && state.edge_count < MAX_EDGES; b += 1 {
			testing.expect(t, add_edge(&state, a, b))
		}
	}
	testing.expect(t, state.edge_count == MAX_EDGES)
	testing.expect(t, !add_edge(&state, MAX_NODES - 2, MAX_NODES - 1))
	testing.expect(t, add_edge(&state, 1, 0))
	testing.expect(t, add_edge(&state, MAX_NODES - 1, MAX_NODES - 1))
	testing.expect(t, state.edge_count == MAX_EDGES)
	for _ in 0 ..< MAX_TICKS {step(&state)}
	for i in 0 ..< MAX_NODES {
		testing.expect(t, coordinate(state.positions[i].x) && coordinate(state.positions[i].y))
	}
	testing.expect(t, !state.active)
}

@(test)
empty_and_single_node_graphs_are_valid :: proc(t: ^testing.T) {
	state: State
	testing.expect(t, reset(&state, 0))
	testing.expect(t, step(&state) == 0 && !state.active)
	testing.expect(t, reset(&state, 1))
	testing.expect(t, state.positions[0] == Vec2{})
	testing.expect(t, step(&state) == 0 && !state.active)
}

@(test)
greater_passage_overlap_pulls_the_same_pair_closer :: proc(t: ^testing.T) {
	state: State
	previous := WORLD_LIMIT * WORLD_LIMIT
	for overlap in ([]f64{0, 0.25, 0.5, 1}) {
		testing.expect(t, reset(&state, 2) && add_edge(&state, 0, 1, overlap))
		testing.expect(t, add_edge(&state, 1, 0, 1))
		testing.expect(t, state.edge_count == 1)
		for _ in 0 ..< MAX_TICKS {step(&state)}
		x := state.positions[0].x - state.positions[1].x
		y := state.positions[0].y - state.positions[1].y
		testing.expect(t, x*x + y*y < previous)
		previous = x*x + y*y
	}
}

@(test)
reviewed_topology_changes_the_physical_layout :: proc(t: ^testing.T) {
	connected, unconnected: State
	testing.expect(t, reset(&connected, 2) && reset(&unconnected, 2))
	testing.expect(t, add_edge(&connected, 0, 1))
	for _ in 0 ..< MAX_TICKS {step(&connected); step(&unconnected)}
	linked_delta := Vec2 {
		connected.positions[0].x - connected.positions[1].x,
		connected.positions[0].y - connected.positions[1].y,
	}
	free_delta := Vec2 {
		unconnected.positions[0].x - unconnected.positions[1].x,
		unconnected.positions[0].y - unconnected.positions[1].y,
	}
	testing.expect(
		t,
		linked_delta.x * linked_delta.x + linked_delta.y * linked_delta.y <
		free_delta.x * free_delta.x + free_delta.y * free_delta.y,
	)
}
