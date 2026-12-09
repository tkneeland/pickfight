extends RigidBody2D

## The Soccer ball's body (#402), with the sweep that keeps it out of terrain
## (#1368). Built by `Soccer._build_ball()`; the Online client never builds one
## (it draws the host's ball from the snapshot), so this runs on the host only.
##
## **Why it is here.** A light ball (mass 0.2) struck by a weapon head gets its
## new speed inside the physics solve. Godot's continuous collision detection
## works from the velocity a body had *before* the step, so it never sees that
## motion -- the same gap `WeaponHead.gd` documents for the heads. Measured in
## an 8-bot match (bot seed 0, tick 256 on Pitch): a ball at rest on the floor
## was driven 35 px into the 40 px slab in one step, from no speed at all. A few
## pixels more and its centre passes the slab's middle, and the solver pushes it
## out of the far side: through the floor, out of play.
##
## **What it does.** Each tick it looks at the motion the last step actually
## produced, whatever produced it (integration, a strike, the solver), and asks
## whether that carried it into terrain:
##   * the whole circle cast along the motion, for a ball that began clear;
##   * the centre's own path, for one that began touching (a cast ignores what a
##     shape starts out touching, so a ball pressed on the floor needs this).
## If either crossed terrain, the ball goes back to where it first touched, just
## clear of the surface, and the part of its velocity heading into the surface
## bounces off it at the ball's own `bounce`. That is the outcome the step would
## have had if the solver had seen the contact, so a strike keeps its feel.
##
## Terrain only: bodies (players) and weapon heads are not swept against. They
## give, and the solver separates the ball from them as it always has. A move
## longer than any step can make is a placement (a kick-off, a reset, a scenario
## moving it), not motion, and is never swept.
##
## Preloaded by path, never referenced by `class_name` (CLAUDE.md).

## Mirrors `Player.LAYER_WORLD`: terrain and player bodies share it.
const LAYER_WORLD: int = 1
const PLAYERS_GROUP: StringName = &"players"
## How far clear of a surface a ball is put back.
const SEAT_GAP: float = 0.5
## A move longer than this in one tick is a placement, not motion (the speed cap
## is 40 px a tick; a solver kick has been measured at 38).
const PLACEMENT_PX: float = 150.0
## The whole-circle cast runs only on a step at least this long, as the heads'
## sweep gate (`WeaponHead.SWEEP_GATE_CEILING`): half the thinnest terrain (24 px
## platforms). A shorter step cannot carry a circle that began clear past a
## slab's middle, and the solver handles it; casting every rolling or resting
## tick would bounce the ball off the floor it lies on. The centre trace runs on
## every step: only a centre carried into terrain trips it, which ordinary
## contact never does.
const CAST_GATE_PX: float = 12.0

## The ball's radius; `Soccer` sets it with the shape.
var radius: float = 28.0
## Times the sweep put the ball back (for scenarios).
var corrections: int = 0

var _previous: Vector2 = Vector2.ZERO
var _has_previous: bool = false
var _cast: PhysicsShapeQueryParameters2D

## The next step is not swept from where the ball was: it was just placed.
func forget_previous_position() -> void:
	_has_previous = false

func _integrate_forces(state: PhysicsDirectBodyState2D) -> void:
	var now: Vector2 = state.transform.origin
	if _has_previous and not freeze:
		var motion: Vector2 = now - _previous
		var distance: float = motion.length()
		if distance > 0.01 and distance <= PLACEMENT_PX:
			var hit: Dictionary = _find_terrain(state.get_space_state(), _previous, motion)
			if not hit.is_empty():
				_seat(state, hit)
	_previous = state.transform.origin
	_has_previous = true

## Where the step from `from` along `motion` first met terrain, as
## `{contact, normal}`, or empty.
func _find_terrain(space: PhysicsDirectSpaceState2D, from: Vector2, motion: Vector2) -> Dictionary:
	var exclude: Array[RID] = _bodies_to_skip()
	if _cast == null:
		_cast = PhysicsShapeQueryParameters2D.new()
		var circle := CircleShape2D.new()
		circle.radius = radius
		_cast.shape = circle
		_cast.margin = 0.0
		_cast.collision_mask = LAYER_WORLD
	(_cast.shape as CircleShape2D).radius = radius
	_cast.exclude = exclude
	_cast.transform = Transform2D(0.0, from)
	_cast.motion = motion
	var fractions: PackedFloat32Array = space.cast_motion(_cast) if motion.length() >= CAST_GATE_PX \
		else PackedFloat32Array([1.0, 1.0])
	if fractions.size() >= 2 and fractions[0] > 0.0 and fractions[0] < 1.0:
		var contact: Vector2 = from + motion * fractions[0]
		_cast.transform = Transform2D(0.0, contact)
		_cast.motion = motion.normalized() * (SEAT_GAP + 1.0)
		var rest: Dictionary = space.get_rest_info(_cast)
		var normal: Vector2 = rest.get("normal", -motion.normalized())
		return {"contact": contact, "normal": normal}
	# A ball that began touching: did its centre go into terrain?
	var ray := PhysicsRayQueryParameters2D.create(from, from + motion, LAYER_WORLD, exclude)
	var centre_hit: Dictionary = space.intersect_ray(ray)
	if centre_hit.is_empty():
		return {}
	var surface_normal: Vector2 = centre_hit["normal"]
	if surface_normal == Vector2.ZERO:
		surface_normal = -motion.normalized()
	return {"contact": Vector2(centre_hit["position"]) + surface_normal * radius, "normal": surface_normal}

## Puts the ball just clear of the surface it reached, its speed into the
## surface bounced off it.
func _seat(state: PhysicsDirectBodyState2D, hit: Dictionary) -> void:
	var normal: Vector2 = hit["normal"]
	state.transform = Transform2D(state.transform.get_rotation(), Vector2(hit["contact"]) + normal * SEAT_GAP)
	var into: float = state.linear_velocity.dot(normal)
	if into < 0.0:
		var bounce: float = physics_material_override.bounce if physics_material_override != null else 0.0
		state.linear_velocity -= normal * into * (1.0 + bounce)
	corrections += 1

## Every player body, which shares terrain's layer but is not terrain.
func _bodies_to_skip() -> Array[RID]:
	var skip: Array[RID] = [get_rid()]
	for body: Node in get_tree().get_nodes_in_group(PLAYERS_GROUP):
		if body is CollisionObject2D:
			skip.append((body as CollisionObject2D).get_rid())
	return skip
