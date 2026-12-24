package layout

import "core:math"

MAX_NODES :: 1000
MAX_EDGES :: 8000
MAX_TICKS :: 1200
WORLD_LIMIT :: 10000.0
MAX_SPEED :: 10.0

Vec2 :: struct {
	x, y: f64,
}
Edge :: struct {
	a, b: int,
	overlap: f64,
}
State :: struct {
	positions:                                  [MAX_NODES]Vec2,
	velocities:                                 [MAX_NODES]Vec2,
	pinned:                                     [MAX_NODES]bool,
	edges:                                      [MAX_EDGES]Edge,
	node_count, edge_count, ticks, quiet_ticks: int,
	alpha:                                      f64,
	active:                                     bool,
}

// Stable input order defines node indices. No random seed, allocator or clock is used.
@(require_results)
reset :: proc "contextless" (state: ^State, count: int) -> bool {
	if count < 0 || count > MAX_NODES {return false}
	state^ = State{}
	state.node_count = count
	state.alpha = 1
	state.active = count > 1
	for i in 0 ..< count {
		// A golden-angle spiral avoids suggesting rows or columns of related pages.
		angle := f64(i) * 2.399963229728653
		radius := 48 * math.sqrt(f64(i))
		state.positions[i] = {radius * math.cos(angle), radius * math.sin(angle)}
	}
	return true
}

reheat :: proc "contextless" (state: ^State) {
	state.ticks = 0
	state.quiet_ticks = 0
	state.alpha = 1
	state.active = state.node_count > 0
}

// Physics treats direction/type as rendering semantics, never as factual strength.
// Parallel semantic relationships share one spring; self-links need no spring.
@(require_results)
add_edge :: proc "contextless" (state: ^State, a, b: int, overlap: f64 = 0) -> bool {
	if a < 0 || b < 0 || a >= state.node_count || b >= state.node_count {return false}
	if !(overlap >= 0 && overlap <= 1) {return false}
	if a == b {return true}
	first, last := min(a, b), max(a, b)
	for i in 0 ..< state.edge_count {
		if state.edges[i].a == first && state.edges[i].b == last {return true}
	}
	if state.edge_count >= MAX_EDGES {return false}
	state.edges[state.edge_count] = {first, last, overlap}
	state.edge_count += 1
	reheat(state)
	return true
}

coordinate :: proc "contextless" (value: f64) -> bool {
	return value == value && value >= -WORLD_LIMIT && value <= WORLD_LIMIT
}

@(require_results)
move :: proc "contextless" (state: ^State, index: int, x, y: f64, pinned: bool) -> bool {
	if index < 0 || index >= state.node_count || !coordinate(x) || !coordinate(y) {return false}
	state.positions[index] = {x, y}
	state.velocities[index] = {}
	state.pinned[index] = pinned
	reheat(state)
	return true
}

// Fixed timestep: browser frame rate changes playback speed, never the trajectory.
// Pair repulsion/collision separation, Hooke springs, weak centring and damping.
// Every loop, displacement, coordinate and settling run has a fixed upper bound.
step :: proc "contextless" (state: ^State) -> f64 {
	if !state.active || state.node_count == 0 {return 0}
	forces: [MAX_NODES]Vec2
	for i in 0 ..< state.node_count {
		forces[i] = {
			-state.positions[i].x * 0.002 * state.alpha,
			-state.positions[i].y * 0.002 * state.alpha,
		}
	}
	for i in 0 ..< state.node_count {
		for j in i + 1 ..< state.node_count {
			dx := state.positions[j].x - state.positions[i].x
			dy := state.positions[j].y - state.positions[i].y
			distance2 := dx * dx + dy * dy
			if distance2 < 0.000001 {
				// A deterministic direction keeps coincident dragged nodes finite and separable.
				dx = 1 if (i + j) % 2 == 0 else -1
				dy = 0.5 if (i * 3 + j) % 3 == 0 else -0.5
				distance2 = dx * dx + dy * dy
			}
			distance := math.sqrt(distance2)
			strength := min(8000.0 / max(distance2, 64.0), 20.0)
			if distance < 52 {strength += (52 - distance) * 0.25}
			amount := strength * state.alpha / distance
			fx, fy := dx * amount, dy * amount
			forces[i].x -= fx
			forces[i].y -= fy
			forces[j].x += fx
			forces[j].y += fy
		}
	}
	for i in 0 ..< state.edge_count {
		edge := state.edges[i]
		dx := state.positions[edge.b].x - state.positions[edge.a].x
		dy := state.positions[edge.b].y - state.positions[edge.a].y
		distance := math.sqrt(dx * dx + dy * dy)
		if distance < 0.000001 {continue}
		length := 118 - 80 * edge.overlap
		stiffness := 0.055 + 0.08 * edge.overlap
		amount := clamp((distance - length) * stiffness, -25.0, 25.0) * state.alpha / distance
		fx, fy := dx * amount, dy * amount
		forces[edge.a].x += fx
		forces[edge.a].y += fy
		forces[edge.b].x -= fx
		forces[edge.b].y -= fy
	}
	energy: f64
	free_count: int
	for i in 0 ..< state.node_count {
		if state.pinned[i] {
			state.velocities[i] = {}
			continue
		}
		free_count += 1
		velocity := Vec2 {
			(state.velocities[i].x + forces[i].x) * 0.78,
			(state.velocities[i].y + forces[i].y) * 0.78,
		}
		speed2 := velocity.x * velocity.x + velocity.y * velocity.y
		if speed2 > MAX_SPEED * MAX_SPEED {
			scale := MAX_SPEED / math.sqrt(speed2)
			velocity.x *= scale
			velocity.y *= scale
		}
		x, y := state.positions[i].x + velocity.x, state.positions[i].y + velocity.y
		state.positions[i] = {
			clamp(x, -WORLD_LIMIT, WORLD_LIMIT),
			clamp(y, -WORLD_LIMIT, WORLD_LIMIT),
		}
		if x != state.positions[i].x {velocity.x = 0}
		if y != state.positions[i].y {velocity.y = 0}
		state.velocities[i] = velocity
		energy += velocity.x * velocity.x + velocity.y * velocity.y
	}
	if free_count > 0 {energy /= f64(free_count)}
	state.ticks += 1
	state.alpha *= 0.992
	if energy < 0.0025 {state.quiet_ticks += 1} else {state.quiet_ticks = 0}
	if state.quiet_ticks >= 20 || state.ticks >= MAX_TICKS {
		state.active = false
		for i in 0 ..< state.node_count {state.velocities[i] = {}}
		return 0
	}
	return energy
}
