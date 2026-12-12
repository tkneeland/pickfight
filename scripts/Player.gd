extends RigidBody2D

## A player: a rotation-locked body, and the weapon it drives.
##
## The weapon is one real object used for movement, damage and blocking
## (ADR-0005), built as a rigid body joined to the body and driven by clamped
## forces (ADR-0006). The rig is:
##
##   body --PinJoint2D--> haft --GrooveJoint2D--> head
##
## The haft is invisible to physics and carries the assembly's rotational
## inertia; the head is the only part with a collision shape, so only the head
## strikes, blocks and plants. The head also checks its own work each tick and
## undoes any tunnelling through thin geometry, which is its own script's job
## to explain. Both joints are passive constraints with no
## motor: on Godot 4.6.2 `PinJoint2D`'s motor has no force or torque cap and
## `GrooveJoint2D` has no actuation at all, so the drive is hand-written here
## and clamped at `WeaponStats.max_drive_force` -- the cap is what lets a
## weaker weapon lose a contest instead of deadlocking.
##
## Combat is split in two, and the split is the point (ADR-0005). A head
## striking a player deals damage, scaled by how fast the head is moving:
## that is the swing, and it is the only thing that hurts anyone. Colliding
## body-to-body knocks players around and deals nothing: that is movement.
## Rewarding players for flailing their mass into opponents would undercut
## the one thing the game is about, which is that better swinging wins.
##
## Damage accumulates within a round and eliminates at DEATH_DAMAGE
## (ADR-0004). `eliminate()` is the one path both a ring-out and accumulated
## damage take; it freezes and hides the player where they were, carrying
## whatever damage they had, until `start_round()` brings them back with it
## reset. There is no mid-round respawn.
##
## Per ADR-0003, the weapon is driven by a relative unit-disc input vector
## (Vector2.ZERO means "not touching") rather than an absolute cursor
## position. A bound controller supplies that vector over the network; the
## debug sources below (mouse, keyboard) exist only for host-side testing and
## are ignored entirely while a controller is bound. The mouse source only
## reports a vector while a mouse button is held, so like a phone it asserts
## nothing when nobody is touching it.

## Preloaded rather than referenced by their `class_name`. A `class_name` is
## resolved through Godot's global script class cache, which lives in the
## gitignored `.godot/` directory and is only built by an editor run -- so on a
## fresh clone every one of these types is undeclared and this script fails to
## parse. `godot --headless --quit` still exits 0 in that state, so the failure
## is silent. A preload is resolved from the path and needs no cache.
const WeaponStatsType := preload("res://scripts/WeaponStats.gd")
const WeaponHeadType := preload("res://scripts/WeaponHead.gd")
## The weapon a player holds unless it won the previous round (ADR-0005): the
## one place game code names the pickaxe's path (the scenario runner spells it
## out independently, on purpose, to check against). `start_round()` resets to
## this whenever `keeps_weapon` is false; `_ready()` falls back to it too.
const DEFAULT_WEAPON_STATS := preload("res://resources/pickaxe.tres")
## What a firing weapon shoots (issue #55, ADR-0014). See `_tick_fire()`.
const ProjectileScene: PackedScene = preload("res://scenes/Projectile.tscn")
const DeathBurstScript := preload("res://scripts/DeathBurst.gd")
const EffectStreamScript := preload("res://scripts/EffectStream.gd")
const GameClockScript := preload("res://scripts/GameClock.gd")
const HatScript := preload("res://scripts/Hat.gd")
const PlayerFaceScript := preload("res://scripts/PlayerFace.gd")
## The three special weapons (issue #150). See "Special weapons" at the end.
const FlailChainScript := preload("res://scripts/FlailChain.gd")
const GrappleHookScript := preload("res://scripts/GrappleHook.gd")
const ShotSweepScript := preload("res://scripts/ShotSweep.gd")
const BoomerangScript := preload("res://scripts/Boomerang.gd")
const MagnetScript := preload("res://scripts/Magnet.gd")
## Slack on the fire countdown: the interval is summed from fixed physics
## deltas, and 300 sixtieths of a second may sum to a hair under 5 s.
const FIRE_CLOCK_EPSILON: float = 0.000001
## Out of the world (#1299): the floor kill zone is 8000 px wide, so a player
## flung past its edge falls beside it forever, alive, and a Stock round never
## ends. Past this far down, or this far to a side, the player is eliminated.
const WORLD_FALL_LIMIT_Y: float = 10000.0
const WORLD_SIDE_LIMIT_X: float = 20000.0

enum DebugSource { NONE, MOUSE, KEYBOARD }

const KEYBOARD_MIN_T: float = 0.001

## Physics layers. Terrain and player bodies share layer 1 as they always
## have, so the arena and the kill zone are untouched by this rework. Weapon
## heads get layer 2 so a head can be masked independently: it collides with
## terrain, with player bodies and with other heads, and is excluded from its
## own player's body by an explicit collision exception. The haft has no
## collision shape at all, which is the strongest available form of
## "collides with nothing".
const LAYER_WORLD: int = 1
const LAYER_HEAD: int = 2

## The haft's share of the weapon's mass. It exists to give the assembly
## honest rotational inertia and somewhere to apply torque; the head is where
## the weight that matters lives.
const HAFT_MASS_FRACTION: float = 0.2
const MIN_HAFT_MASS: float = 0.05

## How far inside the groove's `min_reach` the anchor may be before the body
## is stopped from closing on it (issue #83): room for the solver's ordinary
## give, so a weapon resting at `min_reach` is left alone. See
## `_hold_min_reach()`.
const MIN_REACH_SLACK: float = 2.0

## Damage a player dies at. A scale, not a health bar -- there is no health
## bar, and how hurt a player is shows on their body -- but the number has to
## be something, and 100 is the one every per-hit figure below is read
## against.
const DEATH_DAMAGE: float = 100.0

## What counts as a strike, in head speed.
##
## Below MIN_STRIKE_SPEED a contact is not a swing and takes nothing off
## anyone. The floor is set by what the rig does when nobody is attacking:
## landing a plant on another player bounces the head at 240-660 px/s while
## it settles, and a body walking an extended head into someone moves it at
## whatever the body is doing. None of that is a strike, and if it were, a
## player could kill by leaning on someone.
##
## At FULL_STRIKE_SPEED a strike deals exactly `WeaponStats.damage`, and it
## scales linearly from the floor to there and on past it. 2200 px/s is a
## committed full-reach sweep; the fastest the moveset produces in clear air
## is about 2700, and a head carried by a flying body can beat that, so the
## scale is capped -- at MAX_STRIKE_SCALE the pickaxe deals 68.
##
## The scale cap alone does not keep a single strike from killing from full
## health once weapons differ: the axe's 55 would reach 110. MAX_STRIKE_DAMAGE
## is the rule itself, applied to every weapon -- however fast a strike
## arrives, it leaves a full-health victim standing.
const MIN_STRIKE_SPEED: float = 700.0
const FULL_STRIKE_SPEED: float = 2200.0
const MAX_STRIKE_SCALE: float = 2.0
const MAX_STRIKE_DAMAGE: float = 90.0

## How square-on a strike has to be to count as a stab (`_is_stab`): the
## cosine of the angle between the head's velocity relative to the body and
## the haft's outward direction. 0.8 is about 37 degrees off dead straight --
## square enough to reject a swing carried mostly across the target, loose
## enough that a stab thrown slightly off-line still qualifies.
const STAB_MIN_ALIGNMENT: float = 0.8

## Colour the body fill lerps toward as `damage` climbs to `DEATH_DAMAGE`.
## Identity does not live here any more (ADR-0005) -- see `identity_color` --
## so the fill is free to just tell the damage story, including converging
## with every other player's fill at high damage. That convergence is fine
## precisely because identity has already moved off this node.
const DAMAGE_FILL_COLOR: Color = Color(0.85, 0.1, 0.08, 1.0)

## Marks a weapon head drawn without art of its own -- a stats resource whose
## `art_outline` is not a polygon. Deliberately not a plausible weapon colour:
## a fallback that quietly looked like a normal head would hide the exact bug
## this closes -- the drawn head and the real hitbox parting ways again -- so
## it is wrong in a way a player would notice instead of a way they would
## trust.
const FALLBACK_HEAD_COLOR: Color = Color(1.0, 0.0, 1.0, 1.0)

## The haft's line width near the body and near the head. Tapered rather than
## constant so it reads as a haft -- a handle with a working end -- instead of
## a bar of uniform thickness. Purely presentational: the haft has no
## collision shape of its own to derive a width from (CONTEXT.md: it collides
## with nothing).
const HAFT_BASE_WIDTH: float = 10.0
const HAFT_TIP_WIDTH: float = 4.0
const HAFT_COLOR: Color = Color(0.42, 0.3, 0.2, 1.0)

## Which weapon this player is holding. Swappable at runtime through
## `set_weapon_stats()`; the pickaxe is the only instance today.
@export var weapon_stats: WeaponStatsType
@export var rotate_speed: float = 3.0
@export var reach_speed: float = 220.0
@export var knockback_threshold: float = 300.0
@export var knockback_scale: float = 0.5
## Impulse scales with closing speed with no natural ceiling; a hard fall or a
## full-power swing can produce a relative velocity far past anything the
## knockback feel was tuned around, launching the other player at an
## explosive, uncontrollable speed. Clamped here so the shove stays punchy
## without ever becoming a teleport.
@export var max_knockback_speed: float = 1600.0
@export var debug_source: DebugSource = DebugSource.NONE
@export var mouse_drag_radius: float = 140.0
## Whether this player starts active on its own, the way every scenario in
## `tools/scenario_runner.gd` expects. A round loop that owns this player
## sets this false in the scene and drives entry through `start_round()`
## instead -- see `_ready()`.
@export var start_in_round: bool = true

## The colour that identifies this player: a persistent outline traced around
## the body, and the fill of the weapon's head. Both stay constant at any
## damage level (ADR-0005) -- unlike the body fill, which reddens with
## `damage` and so cannot carry identity once someone is hurt. Paired with
## `SLOT_COLORS` in controller/index.html the same way the body fill used to
## be; see scenes/Main.tscn for the pairing and its comment.
@export var identity_color: Color = Color(0.9, 0.9, 0.95, 1.0)

var input_vector: Vector2 = Vector2.ZERO
var has_controller: bool = false
## Issue #1197: held still through the round countdown, until GO. Every input
## source reads as "not touching" and an action press throws nothing, so the
## fighter can neither move nor attack. Set and cleared by RoundManager.
var round_locked: bool = false

## Damage taken so far this round, and how many times this player has been
## eliminated. Both are observable state a scenario or a display can read;
## nothing else about being hurt is stored.
var damage: float = 0.0
var deaths: int = 0

## A strike this player's head landed on `victim` (issue #33), for whatever
## shows it -- `HitFeedback` draws the hitmarker and damage number. `amount`
## is what `victim` took, and 0 for a real swing (head faster than
## `knockback_threshold`) too slow to count; slower contacts report nothing.
## `point` is the head's leading edge; `lethal` is whether it eliminated.
signal strike_landed(victim: Node, amount: float, point: Vector2, lethal: bool)

## This player was just eliminated, by either route (issue #34) -- for
## whatever tells the player so; `RoundManager` buzzes their phone. Not
## emitted by `leave_round()`: finishing a round alive is not an elimination.
signal eliminated

## This player took a weapon off a stage pickup (issue #325); `RoundManager`
## counts it for the match stats. Carries the weapon's name, e.g. "Hammer".
signal weapon_picked_up(weapon_name: String)

## This player took a health pack (#1267) and is back to 0 damage; SfxHooks
## plays the grab sound off it.
signal healed

## Whether this player is in play. False from elimination (damage or a
## ring-out) until `start_round()` brings them back for the next round --
## there is no mid-round respawn (ADR-0004): a round is over the same body
## every player entered it with.
var alive: bool = true
## Spawn protection (#114): set and cleared by RoundManager (or Respawn.gd)
## for `spawn_protection_sec`, 3 s by default, after a round or a respawn
## places this player. While true, `take_damage()` does nothing and strikes on
## this player report 0. Issue #1196: it is also a ghost to the other fighters
## -- see `_sync_spawn_ghosting()`.
var spawn_protected: bool = false
## Issue #236: the team this player fights for in a Teams match (0 red,
## 1 blue), or -1 in free-for-all. Set by RoundManager. A teammate's hit
## deals no damage and is not reported; knockback still applies.
var team: int = -1

## The weapon setpoints the input vector asks for: a world angle in radians
## and a reach in pixels. These are what the host commands, not what the
## physics delivered -- for where the weapon actually is, read
## `weapon_head_position()`, which is what a player sees.
var weapon_angle: float = 0.0
var weapon_length: float = 20.0
var weapon_min_length: float = 20.0

var _keyboard_angle: float = 0.0
var _keyboard_t: float = 0.5
# NAN means "no button held"; set on press, the drag is measured from here.
var _mouse_anchor: Vector2 = Vector2(NAN, NAN)

var _stats: WeaponStatsType
## See `set_weapon_stats_modifier()`. Empty unless a round modifier is on.
var _weapon_stats_modifier: Callable = Callable()
var _rig: Node2D
var _haft: RigidBody2D
var _head: WeaponHeadType
## One CollisionShape2D per circle in `WeaponStats.head_circle_offsets`, all
## on the single head body (ADR-0010), and the offsets they were built from.
##
## The offsets are copied rather than read back off `_stats` each tick,
## because the two are not in step: `set_weapon_stats()` swaps the stats and
## defers the rebuild, so there are ticks that run the old rig under the new
## weapon's numbers. Copying also keeps the per-tick facing turn applied to
## the authored offset rather than to the last turn's output, which is what
## stops it accumulating drift.
var _head_shapes: Array[CollisionShape2D] = []
var _head_circle_offsets: PackedVector2Array = PackedVector2Array()
## The head's real collision when the weapon carries `head_polygon` (#465).
var _head_polygon_node: CollisionShape2D = null
var _pin: PinJoint2D
var _groove: GrooveJoint2D
var _haft_inertia: float = 1.0
## The head's velocity going into this tick's physics step, kept because the
## strike is scored on the speed the head arrived with. By the time a contact
## is reported the step has already been solved and the head has given most
## of that up to the body it hit, so reading the velocity there would score
## every strike as a tap.
var _head_velocity: Vector2 = Vector2.ZERO

## The weapon head's drawn art, and whether it is the bounding-box fallback
## rather than the weapon's own `art_outline`. Rebuilt whenever the rig is
## (`_build_head_visual`), which is also the only place either is written.
var _head_visual: Polygon2D
var _head_visual_is_fallback: bool = false

## The persistent ring drawn around the body in `identity_color`. Built once
## in `_ready()`; only `set_identity_color()` repaints it.
var _identity_outline: Line2D
## What this player wears on its head (issue #151): a `Hat.gd` child sitting
## on the body's top edge. Built once in `_ready()`, bare until `set_hat()`.
var _hat: HatScript
var _face: Node2D

## Firing (issue #55, ADR-0014): seconds since the held weapon last fired, or
## since it was put in this player's hands, and the bullets this player has
## in flight -- freed with the player's rig when it leaves play.
var _fire_clock: float = 0.0
var _projectiles: Array[Node] = []

## The haft line's far end where the renderer's interpolation starts from, in
## the body's frame: the head's offset as the last tick left it. See
## `_process`. NaN until a tick has recorded it for the rig now built.
var _haft_tip_before: Vector2 = Vector2(NAN, NAN)
## The head's offset as this tick leaves it, recorded at the end of
## `_physics_process`; the next tick moves it into `_haft_tip_before`.
var _haft_tip_at_tick_end: Vector2 = Vector2(NAN, NAN)

@onready var weapon_line: Line2D = $Haft
@onready var body_visual: Polygon2D = $Body

func _ready() -> void:
	linear_damp = 1.5
	contact_monitor = true
	max_contacts_reported = 8
	collision_layer = LAYER_WORLD
	collision_mask = LAYER_WORLD
	add_to_group("players")
	body_entered.connect(_on_body_entered)
	_style_haft()
	_build_identity_outline()
	_build_hat()
	_build_face()
	if not start_in_round:
		# A round loop owns this player: stay out of play, inert and
		# unbuilt, until it calls start_round(). _build_rig() below checks
		# `alive` before it builds anything, so the deferred call
		# set_weapon_stats() schedules is a safe no-op until then.
		alive = false
		freeze = true
		visible = false
		collision_layer = 0
		collision_mask = 0
	_update_damage_visual()
	set_weapon_stats(weapon_stats if weapon_stats != null else DEFAULT_WEAPON_STATS)

## The rig lives beside the player rather than under it, so it is not freed
## with the player the way a child would be. Left alone it outlives its owner
## as a headless weapon: joints pointing at a freed body, and a head still on
## the head layer, still able to hit people. `eliminate()` is what frees it
## every round now; this is the same cleanup for the path where the player
## node itself goes away (a scenario tearing down its stage).
##
## Rebuilt on re-entry so this stays a cleanup path rather than a one-way
## teardown; `_build_rig` clears before it builds, so the duplicate call on a
## player's first entry is harmless.
func _exit_tree() -> void:
	_clear_rig()
	_clear_projectiles()
	_clear_launched()

func _enter_tree() -> void:
	if _stats != null:
		_build_rig.call_deferred()

## Past the world's edge, measured from the player's parent: the stage a player
## is added to sits at the origin in a match, and elsewhere in a demo or a
## scenario copy, which must not read as out of the world.
func _is_out_of_the_world() -> bool:
	var origin := Vector2.ZERO
	var parent := get_parent() as Node2D
	if parent != null:
		origin = parent.global_position
	var rel: Vector2 = global_position - origin
	return rel.y > WORLD_FALL_LIMIT_Y or absf(rel.x) > WORLD_SIDE_LIMIT_X

func _physics_process(delta: float) -> void:
	_sync_spawn_ghosting()
	if not alive:
		return
	if _is_out_of_the_world():
		eliminate()
		return
	if _rig_is_live():
		_haft_tip_before = _haft_tip_at_tick_end
	_update_weapon_input(delta)
	_update_damage_visual()
	if not _rig_is_live():
		return
	# Whether something is holding the head up, read before the strike
	# scoring clears the sweep's half of it: see `_hold_min_reach()`.
	var head_stopped: bool = _head.swept_into != null or _head.get_contact_count() > 0
	_score_swept_strike()
	_head_velocity = _head.linear_velocity
	if head_stopped:
		_hold_min_reach()
	_update_gridlock_phase(delta)
	_update_head_grip()
	_drive_angle(delta)
	_drive_extension(delta)
	_update_weapon_visual()
	_tick_fire(delta)
	_tick_special(delta)
	_haft_tip_at_tick_end = to_local(_head.global_position)

## The haft line's far end, redrawn every rendered frame (issue #108).
##
## The line is the one part of the weapon that is not a body of its own: it
## hangs off the player and reaches out to the head, and its far end is a
## point written by script. Set only from `_physics_process`, it was a tick
## behind the head -- written before the step, drawn after it -- so a fast
## swing drew the haft ending tens of pixels short of the head it holds. And
## with physics interpolation on, the body and the head are each drawn
## between their last two ticks while a point is not, so the gap would come
## back between ticks.
##
## So here, each frame: the head's offset from the body at the last two ticks,
## blended by how far the frame is between them -- which is exactly how the
## body and the head are themselves being drawn, so the line meets the head.
## Presentation only: nothing reads the line back, and physics never sees it.
##
## "The last two ticks" means the two transforms the renderer blends, and the
## older one is not what the head reads at the start of `_physics_process`
## (issue #135). The renderer snapshots every transform as the previous one
## at the very start of a tick, and only after that does the physics server
## write the last step's result into the bodies, still before any
## `_physics_process` runs. Sampled there, the "before" offset was already
## the new one, the blend did nothing, and the line was drawn at the latest
## tick while the head was drawn up to a tick behind it: up to 94 px on the
## staff in a fast swing. So the older end is recorded where the renderer
## takes it, as the previous tick leaves the head: the end of
## `_physics_process`, after the facing guard has moved it for the last time.
func _process(_delta: float) -> void:
	if not alive or not _rig_is_live():
		return
	var tip: Vector2 = to_local(_head.global_position)
	if is_physics_interpolated_and_enabled() and is_finite(_haft_tip_before.x):
		tip = _haft_tip_before.lerp(tip, Engine.get_physics_interpolation_fraction())
	var pts := weapon_line.points
	pts[1] = tip
	weapon_line.points = pts

func _rig_is_live() -> bool:
	return _head != null and _head.is_inside_tree()

## Public interface the controller transport drives the weapon through.
##
## `v` is a relative input vector in the closed unit disc: its angle is the
## weapon's target angle and its length maps 0..1 onto the weapon's
## `min_reach`..`max_reach`. Longer vectors are clamped back onto the disc, so
## a caller may pass an unclamped drag without special-casing it.
## `Vector2.ZERO` means "not touching" -- the weapon holds its angle and eases
## back to rest.
##
## Non-finite components (NaN or infinity, reachable from a malformed or
## divide-by-zero packet) are rejected as `Vector2.ZERO`: `limit_length` lets
## NaN through, and one NaN reaching a force call destroys the RigidBody2D for
## the rest of the session.
## Issue #660: what a KO'd seat's controller says to its ghost. A mouse's raw
## motion (screen px) and queued action presses wait here, written by the
## input routing (ControllerServer) and drained by the Ghost each tick. Ignored
## while alive: only a ghost listens.
const GHOST_MAX_QUEUED_ACTIONS: int = 3
var ghost_mouse_px: Vector2 = Vector2.ZERO
var ghost_actions: int = 0

func push_ghost_mouse(px: Vector2) -> void:
	if alive or not is_finite(px.x) or not is_finite(px.y):
		return
	ghost_mouse_px += px

func push_ghost_action() -> void:
	if alive:
		return
	ghost_actions = mini(ghost_actions + 1, GHOST_MAX_QUEUED_ACTIONS)

func take_ghost_mouse() -> Vector2:
	var px: Vector2 = ghost_mouse_px
	ghost_mouse_px = Vector2.ZERO
	return px

func take_ghost_actions() -> int:
	var n: int = ghost_actions
	ghost_actions = 0
	return n

func set_input_vector(v: Vector2) -> void:
	if not is_finite(v.x) or not is_finite(v.y):
		input_vector = Vector2.ZERO
		return
	input_vector = v.limit_length(1.0)

## Issue #463, ADR-0022: an explicit "released" state beside the vector. A
## phone's finger lift is a zero vector, but a mouse never sends one, so a PC or
## gamepad player lets go with a button (Space tap, shoulder hold, stick click)
## and the controller layer sets this flag. A zero vector still counts as
## released, whatever the flag says.
var input_released: bool = false

## Issue #487: whether a flick launches the grapple or the boomerang. Phones
## (no button) keep it; seats with an action button (host PC, Online client,
## gamepad) turn it off, since a mouse's fast drags are how you swing, and the
## action tap launches instead. ControllerServer sets it as a seat binds.
var flick_launch_enabled: bool = true

func set_input_released(released: bool) -> void:
	input_released = released

func bind_controller() -> void:
	has_controller = true

func unbind_controller() -> void:
	has_controller = false
	input_vector = Vector2.ZERO
	input_released = false

## Where the weapon's head actually is this tick, in world space. This is the
## weapon's live geometry -- the observable a player judges aim and reach by,
## and the one thing about the rig that stays true whatever the rig is.
func weapon_head_position() -> Vector2:
	return _head.global_position if _head != null else global_position

## The non-deferred half of a weapon swap: just the bookkeeping, no rig
## rebuild. Split out so `start_round()` can reset `weapon_stats` and still
## only rebuild the rig once (in its own trailing deferred call), rather than
## once here and once more there.
func _assign_weapon_stats(stats: WeaponStatsType) -> void:
	weapon_stats = stats
	_stats = stats
	_fire_clock = 0.0
	if _weapon_stats_modifier.is_valid():
		_stats = _weapon_stats_modifier.call(stats)
	weapon_min_length = stats.min_reach
	weapon_length = clampf(weapon_length, stats.min_reach, stats.max_reach)

## Swap the weapon. Rebuilds the rig from the new stats, so reach, weight,
## responsiveness, force ceiling and head shape all change together.
func set_weapon_stats(stats: WeaponStatsType) -> void:
	_assign_weapon_stats(stats)
	# Deferred because a player is usually given its weapon while its own
	# parent is still adding it to the tree, and the rig has to be added to
	# that same parent: the weapon's bodies cannot live under the player's,
	# since a RigidBody2D driven by another one's transform fights physics.
	# It also means a caller may set position and stats in either order and
	# still get a rig built where the player ended up.
	_build_rig.call_deferred()

## Round modifiers (issue #50, ADR-0015): `modifier` takes the held weapon's
## stats and returns the stats the rig is actually built from, for every
## weapon this player holds until it is cleared with an empty `Callable()`.
## `weapon_stats` stays the resource the player really holds, so what a
## round's winner carries into the next round, or a scenario reads back, is
## never the modified copy. Rebuilds the rig only if one is live; a round
## sets this before `start_round()`'s deferred build and clears it once the
## player is inert, so neither needs one.
func set_weapon_stats_modifier(modifier: Callable) -> void:
	_weapon_stats_modifier = modifier
	if weapon_stats == null:
		return
	_assign_weapon_stats(weapon_stats)
	if alive and _rig_is_live():
		_build_rig.call_deferred()

## Move the player and its weapon together. The rig lives beside the player in
## the tree rather than under it (a RigidBody2D cannot drive another one
## through the scene transform), so anything that relocates a live player --
## a scenario's setup, today -- has to relocate the weapon too or the joints
## get torn across the arena.
func teleport_to(pos: Vector2) -> void:
	var offset: Vector2 = pos - global_position
	global_position = pos
	linear_velocity = Vector2.ZERO
	var moved: Array[RigidBody2D] = [_haft, _head]
	if _flail != null:
		moved.append_array(_flail.bodies())
	for body: RigidBody2D in moved:
		if body == null:
			continue
		body.global_position += offset
		body.linear_velocity = Vector2.ZERO
		body.angular_velocity = 0.0
	# A teleport is not motion, so the head must not sweep along it: left to
	# it, the next sweep would find the arena in the way and put the head back
	# where it was moved away from.
	if _head != null:
		_head.forget_previous_position()
	if _flail != null and _flail.ball != null:
		_flail.ball.forget_previous_position()
	# Nor is it something to draw as motion (issue #108): with physics
	# interpolation on, the body and the rig would otherwise be drawn sliding
	# across the arena from where they were for a tick.
	reset_physics_interpolation()
	if _rig != null:
		_rig.reset_physics_interpolation()

## Take a hit. Damage accumulates within a round; enough of it eliminates.
##
## Public because whoever landed the strike is the one who knows how hard it
## was -- the attacking player scores its own head's speed against its own
## weapon's damage and hands over the result. A no-op once eliminated: an
## eliminated player's head has no collision layer to be struck through, but
## nothing here should rely on that alone.
##
## Returns the damage actually applied, after the umbrella and shield
## reductions (issue #514), so a caller can report the real figure. A shield
## shoves its attacker back only when `recoil` is true: melee hits do, ranged
## ones (`land_projectile_hit`) never shove a shooter across the stage.
func take_damage(amount: float, point: Vector2 = Vector2.INF, attacker: Node = null, recoil: bool = true) -> float:
	if amount <= 0.0 or not alive or spawn_protected:
		return 0.0
	# An open umbrella's canopy takes a hit that lands on its face (issue #269).
	if point != Vector2.INF and canopy_open() and canopy_faces(point):
		amount *= CANOPY_BLOCK_FACTOR
	# A shield takes a hit that lands on the side it faces (issue #275).
	if point != Vector2.INF and shield_blocks(point):
		amount *= SHIELD_BLOCK_FACTOR
		if recoil:
			_shield_recoil(attacker)
	damage += amount
	if _face != null:
		_face.on_hit(amount)
	if damage >= DEATH_DAMAGE:
		eliminate()
	return amount

## What happened to this player lately, for the achievements (#689):
## `RoundManager` reads these when the player is eliminated. A hazard calls
## `mark_hazard()` just before it deals damage or eliminates, so `eliminate()`
## can tell a hazard death ("lava", "damage", "rock" or "meteor") from a hit by
## a player; the fishing rod's hook stamps `note_reeled()` and a ghost's boo
## `note_booed()` with game time.
const ACHIEVEMENT_STAMP_NEVER: int = 1000000
var death_hazard: String = ""
var last_reeled_by: Node = null
var last_reeled_msec: int = -ACHIEVEMENT_STAMP_NEVER
var last_booed_by_slot: int = -1
var last_booed_msec: int = -ACHIEVEMENT_STAMP_NEVER
var _hazard_frame: int = -1
var _hazard_kind: String = ""

func mark_hazard(kind: String) -> void:
	_hazard_frame = Engine.get_physics_frames()
	_hazard_kind = kind

func note_reeled(by: Node) -> void:
	last_reeled_by = by
	last_reeled_msec = GameClockScript.now_msec()

func note_booed(by_slot: int) -> void:
	last_booed_by_slot = by_slot
	last_booed_msec = GameClockScript.now_msec()

## Eliminate this player, by whatever route. Both routes there -- accumulated
## damage and the kill zone -- end here, so there is one description of what
## being eliminated does rather than two that can drift apart.
##
## A round is elimination-based (ADR-0004): this is not a respawn, so the
## body freezes and hides exactly where it was, carrying whatever damage it
## had. It stays out of the round until `start_round()` brings every
## surviving and newly-joined player back for the next one, which is also
## where damage resets -- at the round boundary, not here.
func eliminate() -> void:
	if not alive:
		return
	deaths += 1
	death_hazard = _hazard_kind if _hazard_frame == Engine.get_physics_frames() else ""
	_spawn_death_burst()
	# Issue #570: shots already fired keep flying and can still land.
	_go_inert(true)
	eliminated.emit()

## The elimination effect goes on the player's parent at the body's last
## position, since the body itself is hidden by `_go_inert()` straight after.
func _spawn_death_burst() -> void:
	var host: Node = get_parent()
	if host == null:
		return
	EffectStreamScript.record("ko", {"p": global_position, "c": identity_color}, self) # the joiner's burst (#976)
	var burst: Node2D = DeathBurstScript.new()
	burst.colour = identity_color
	host.add_child.call_deferred(burst)
	burst.set_deferred("global_position", global_position)

## Take this player out of play without it counting as an elimination.
##
## The round loop's use: once a round is decided, every player who is still
## `alive` -- the winner included -- has to go back to the same inert state
## `eliminate()` leaves a loser in, so that `start_round()` is the one path
## everyone re-enters the next round through. Scoring reads `alive` and
## `deaths` before calling this, so it never sees the winner as having died.
func leave_round() -> void:
	if not alive:
		return
	_go_inert()

## Issue #570: free every shot (bullets, a thrown boomerang) this player has in
## flight, alive or not. Round end and a kick call it, so nothing outlives them.
func clear_shots() -> void:
	_clear_projectiles()
	_clear_launched()

## The state an out-of-play player sits in: no rig, no collision, invisible,
## frozen in place. Shared by `eliminate()` (which also counts a death) and
## `leave_round()` (which does not) so there is exactly one description of
## what "out of the round" looks like.
func _go_inert(keep_shots: bool = false) -> void:
	alive = false
	round_locked = false
	_clear_rig()
	if keep_shots:
		# Issue #570: only the tether (the hook) is tied to its owner.
		if is_instance_valid(_hook):
			(_hook as Node).queue_free()
		_hook = null
	else:
		_clear_projectiles()
		_clear_launched()
	# Deferred: eliminate() can run from KillZone's body_entered, which fires
	# mid-physics-step while the physics server is still flushing queries --
	# changing a RigidBody2D's mode synchronously from there is refused
	# ("Can't change this state while flushing queries"). Deferring is
	# harmless from leave_round()'s ordinary call sites too.
	set_deferred("freeze", true)
	linear_velocity = Vector2.ZERO
	visible = false
	collision_layer = 0
	collision_mask = 0

## Bring this player into a fresh round at `spawn_pos`: alive, full health,
## visible, collidable, and holding either the weapon it enters with
## (`keeps_weapon = true`, per ADR-0005 the previous round's winner only) or
## the default pickaxe (`keeps_weapon = false`, everyone else -- including a
## no-survivors round, and a roster entry only now being spawned in for the
## first time).
func start_round(spawn_pos: Vector2, keeps_weapon: bool = false) -> void:
	alive = true
	damage = 0.0
	death_hazard = ""
	last_reeled_by = null
	last_reeled_msec = -ACHIEVEMENT_STAMP_NEVER
	last_booed_by_slot = -1
	last_booed_msec = -ACHIEVEMENT_STAMP_NEVER
	input_released = false
	_pogo_charge = 0.0
	_pogo_cooldown = 0.0
	_stomp_lock = 0.0
	if not keeps_weapon:
		_assign_weapon_stats(DEFAULT_WEAPON_STATS)
	_reset_weapon_pose()
	freeze = false
	# A leave_round() earlier this frame (an End match re-seating the lobby as the first
	# round starts) queued set_deferred("freeze", true); it would flush after
	# this and leave the body frozen at its spawn (#505). Queued later, this
	# one flushes after it.
	set_deferred("freeze", false)
	visible = true
	collision_layer = LAYER_WORLD
	collision_mask = LAYER_WORLD
	global_position = spawn_pos
	# Hand the spawn to the physics server directly; the assignment above
	# cannot be trusted to. A body's node transform reaches the server through
	# a queued transform notification, and assigning over a transform the
	# physics sync last wrote (which marks it stale without notifying) skips
	# queuing one. That is exactly the state a ring-out leaves the body in, so
	# without this the unfrozen body was simulated where it died -- inside the
	# kill zone -- and eliminated again two ticks into every round (issue #5).
	PhysicsServer2D.body_set_state(get_rid(), PhysicsServer2D.BODY_STATE_TRANSFORM, global_transform)
	linear_velocity = Vector2.ZERO
	# A spawn, not a move: drawn at the spawn from the first frame rather than
	# interpolated in from wherever the player was eliminated (issue #108).
	reset_physics_interpolation()
	_build_rig.call_deferred()

## Issue #1185: the weapon angle a round starts at, the same one a player that
## has never been given input holds.
const NEUTRAL_WEAPON_ANGLE: float = 0.0

## Issue #1185: a round starts with the weapon at rest, not in the pose the last
## round left it in. The rig `start_round()` builds next is built along
## `weapon_angle`, so the setpoints go back to neutral first, together with
## the input that drives them and every debug source's own drag state.
## Input still held on a controller is ControllerServer's to drop
## (`_reset_release_on_respawn()`).
func _reset_weapon_pose() -> void:
	input_vector = Vector2.ZERO
	_effective_input = Vector2.ZERO
	_drag_released = true
	weapon_angle = NEUTRAL_WEAPON_ANGLE
	weapon_length = _stats.min_reach if _stats != null else weapon_min_length
	_keyboard_angle = NEUTRAL_WEAPON_ANGLE
	_keyboard_t = 0.5
	_mouse_anchor = Vector2(NAN, NAN)
	_swing_rate = 0.0
	_swing_tracking = false
	_pogo_aim = Vector2.DOWN

# --- Weapon rig -------------------------------------------------------------

func _build_rig() -> void:
	# Deferred callers (set_weapon_stats(), _enter_tree()) can land here
	# after the player has since gone inert -- a round ending, an
	# elimination landing in the same frame. Nothing should be built for a
	# player that is not in play; start_round() is what flips `alive` back
	# and asks again.
	if not alive:
		return
	_clear_rig()
	_fire_clock = 0.0
	var host: Node = get_parent()
	if host == null:
		return

	var axis: Vector2 = Vector2.RIGHT.rotated(weapon_angle)

	_rig = Node2D.new()
	_rig.name = "%sWeaponRig" % name
	host.add_child(_rig)
	_rig.global_position = Vector2.ZERO

	var haft_mass: float = maxf(MIN_HAFT_MASS, _stats.mass * HAFT_MASS_FRACTION)
	_haft_inertia = haft_mass * _stats.max_reach * _stats.max_reach / 3.0
	_haft = RigidBody2D.new()
	_haft.name = "Haft"
	_haft.mass = haft_mass
	_haft.inertia = _haft_inertia
	_haft.gravity_scale = gravity_scale
	_haft.angular_damp = 0.0
	_haft.linear_damp = linear_damp
	# No collision shape, so nothing to place on a layer: the haft passes
	# through terrain, through players and through other weapons.
	_haft.collision_layer = 0
	_haft.collision_mask = 0
	_rig.add_child(_haft)
	_haft.global_position = global_position
	_haft.rotation = weapon_angle

	_head = WeaponHeadType.new()
	_head.name = "Head"
	_head.mass = _stats.mass
	_head.gravity_scale = gravity_scale
	_head.linear_damp = linear_damp
	# The head's own spin is not part of the moveset, and a free-spinning head
	# would grind against whatever it is planted on. Its shape is turned to
	# face along the haft each tick instead, so a non-circular head still
	# points where the weapon points.
	_head.lock_rotation = true
	# Its own material, so its grip can change tick to tick without touching
	# anyone else's head: see `_update_head_grip()`.
	_head_material = PhysicsMaterial.new()
	_head.physics_material_override = _head_material
	_head.collision_layer = LAYER_HEAD
	_head.collision_mask = LAYER_WORLD | LAYER_HEAD
	# The head is small and can be swung fast; without continuous detection it
	# is exactly the shape that tunnels through a thin platform. Continuous
	# detection is necessary here but not sufficient -- it works from the
	# velocity the head has going into a step, and the joints add to that
	# during the solve -- so WeaponHead sweeps the motion that actually
	# happened afterwards as well. See WeaponHead for the measurements.
	_head.continuous_cd = RigidBody2D.CCD_MODE_CAST_SHAPE
	# The head is one body with a circle on it per circle the weapon was
	# fitted with (ADR-0010): a cluster is how a drawn head -- a crescent, a
	# blade -- gets a hitbox that follows the art without collision ever
	# becoming a traced polygon.
	_head_shapes.clear()
	_head_circle_offsets = _stats.head_circle_offsets.slice(0, _stats.head_circle_count())
	for i in _stats.head_circle_count():
		var circle := CircleShape2D.new()
		circle.radius = _stats.head_circle_radii[i]
		var node := CollisionShape2D.new()
		node.name = "HeadCircle%d" % i
		node.shape = circle
		node.position = _head_circle_offsets[i]
		_head.add_child(node)
		_head_shapes.append(node)
	_head_polygon_node = null
	if _stats.head_polygon.size() >= 3:
		# The collision follows the outline (#465); the circles stay in
		# `_head_shapes` as the sweep proxy and no longer collide themselves.
		var poly := ConvexPolygonShape2D.new()
		poly.points = _stats.head_polygon
		_head_polygon_node = CollisionShape2D.new()
		_head_polygon_node.name = "HeadPolygon"
		_head_polygon_node.shape = poly
		_head.add_child(_head_polygon_node)
		for circle_node: CollisionShape2D in _head_shapes:
			circle_node.disabled = true
	if _head_shapes.is_empty():
		push_warning("Player: weapon stats carry no head circles, so this head collides with nothing")
	# Copied, not handed over. GDScript Arrays are reference types, so
	# assigning `_head_shapes` itself would leave the head reading the very
	# array this player goes on mutating -- and the mutation is not
	# hypothetical: `set_weapon_stats()` defers the rebuild, `_clear_rig()`
	# clears `_head_shapes` and `_build_rig()` refills it with the *new*
	# head's circles, all while the old head is still inside the tree, still
	# not queued for deletion, and so still answering the group scan in
	# `WeaponHead._find_head_crossing` for the rest of the frame. Aliased,
	# that dying head would offer circles parented to a different body, and
	# another player's head could be corrected onto a position derived from a
	# cluster that is nowhere near it. The nodes are shared on purpose -- they
	# are the head's own children and the per-tick facing turn in
	# `_update_weapon_visual()` has to reach them -- it is the array itself
	# that each side must own.
	_head.sweep_shapes = _head_shapes.duplicate()
	# The sweep is against the world -- terrain and other players' bodies --
	# and never against this player's own body, which the head passes through.
	# Other heads are left out on purpose: a clash is two driven heads
	# contesting, and two heads each correcting themselves against the other
	# would fight rather than resolve. The head handles that pair itself, with
	# one correction between the two of them.
	_head.sweep_mask = LAYER_WORLD
	_head.sweep_exclude = [get_rid()]
	# Which of two heads does that one correction is settled by the same
	# number that settles the clash itself, so the two agree instead of
	# competing. The head does not drive with it.
	_head.drive_force = _stats.max_drive_force
	# The head has to report what it hits: a strike is head-to-player contact
	# and this is where it is noticed. Four is plenty for a nub that can only
	# be touching so many things at once.
	_head.contact_monitor = true
	_head.max_contacts_reported = 4
	_head.body_entered.connect(_on_head_hit)
	_head_visual = _build_head_visual(_stats)
	_head.add_child(_head_visual)
	_rig.add_child(_head)
	_head.global_position = global_position + axis * _stats.min_reach
	# Layers alone cannot express "every player's body except my own", so the
	# one exception is stated directly.
	_head.add_collision_exception_with(self)

	# Passive constraint only. The motor is left disabled deliberately: it has
	# no force cap on 4.6.2, so it would win every clash by definition.
	_pin = PinJoint2D.new()
	_pin.name = "BodyToHaft"
	_rig.add_child(_pin)
	_pin.global_position = global_position
	_pin.motor_enabled = false
	_pin.node_a = _pin.get_path_to(self)
	_pin.node_b = _pin.get_path_to(_haft)

	# The slider half of the rig. Its groove runs along the haft from
	# min_reach to max_reach, so reach is a physical limit on where the head
	# can be rather than a number the drive is trusted to respect.
	_groove = GrooveJoint2D.new()
	_groove.name = "HaftToHead"
	_rig.add_child(_groove)
	_groove.global_position = global_position + axis * _stats.min_reach
	# A GrooveJoint2D's groove runs along its own local +Y; this turns that
	# axis onto the haft's forward direction.
	_groove.global_rotation = weapon_angle - PI * 0.5
	_groove.length = maxf(1.0, _stats.max_reach - _stats.min_reach)
	_groove.initial_offset = 0.0
	_groove.node_a = _groove.get_path_to(_haft)
	_groove.node_b = _groove.get_path_to(_head)
	# The grapple's hook or the boomerang drawn loaded, or the flail's chain
	# and ball (issue #150): nothing for an ordinary weapon.
	_build_special(axis)
	# The rig's bodies were placed after entering the tree, so without this the
	# first frame would draw them sliding in from the origin (issue #108).
	_rig.reset_physics_interpolation()
	_haft_tip_before = Vector2(NAN, NAN)
	_haft_tip_at_tick_end = Vector2(NAN, NAN)
	# A fresh head is built solid, at rest, out of the terrain, and with no
	# swing carried over from the rig it replaces.
	_release_time = 0.0
	_embedded_time = 0.0
	_head_velocity = Vector2.ZERO
	_head_terrain_ticks = 0
	_swing_rate = 0.0
	_swing_tracking = false

func _clear_rig() -> void:
	if _rig == null:
		return
	if _flail != null:
		_flail.retire()
	if _magnet != null:
		_magnet.retire()
		_magnet = null
	# Joints first: a half-freed rig that still constrains the body would
	# drag the player around for the rest of the frame.
	if _pin != null:
		_pin.free()
	if _groove != null:
		_groove.free()
	# Not remove_child(): this runs from _exit_tree too, where the parent is
	# mid-removal and refuses it. queue_free() unparents on its own; the only
	# part that cannot wait for end of frame is the head continuing to collide,
	# so its layers are cleared now.
	if _head != null:
		_head.collision_layer = 0
		_head.collision_mask = 0
	# Renamed on the way out: a mid-round swap (a pickup, issue #14) builds the
	# new rig this same frame, and while this one waits for end-of-frame
	# deletion it would hold the "<name>WeaponRig" name, so Godot would
	# silently rename the live rig instead.
	_rig.name = "%sRetiredRig" % name
	_rig.queue_free()
	_rig = null
	_haft = null
	_head = null
	_head_shapes.clear()
	_head_polygon_node = null
	_head_circle_offsets = PackedVector2Array()
	_pin = null
	_groove = null
	_head_visual = null
	_head_visual_is_fallback = false
	_flail = null
	_loaded_visual = null

func _head_distance() -> float:
	return (_head.global_position - global_position).length()

## Angle drive: clamped torque on the haft, per ADR-0006.
##
## Inside its limits this asks for exactly the angular velocity that lands on
## the commanded angle next tick, which is what keeps aim 1:1 with the drag
## instead of lagging behind it by a spring's worth of error. Two things bound
## that: the weapon's slew limit, and how fast it could still stop from here.
## The stopping bound is what a clamped drive needs and an uncapped engine
## motor does not -- ask for a speed the weapon cannot brake out of and it
## sails past the angle the player pointed at and rings around it.
##
## The torque that would take is then clamped to what the weapon can actually
## push with: `max_drive_force` through the lever arm to the head. A head
## blocked in the way it is being turned gets the extension drive's stall
## floor (issue #180), so it turns into what blocks it at that full torque.
func _drive_angle(delta: float) -> void:
	var error: float = wrapf(weapon_angle - _haft.rotation, -PI, PI)
	var lever: float = maxf(_head_distance(), _stats.min_reach)
	var inertia: float = _haft_inertia + _stats.mass * lever * lever
	var max_torque: float = _stats.max_drive_force * lever
	var stop_limit: float = sqrt(2.0 * (max_torque / inertia) * absf(error))
	var limit: float = minf(_stats.drive_speed, stop_limit)
	var target_w: float = clampf(error / delta, -limit, limit)
	# The same stall floor as the extension drive, along the way the head
	# is being turned: see `_stalled_mass`.
	var spin: float = target_w - _haft.angular_velocity
	var tangent: Vector2 = Vector2.DOWN.rotated(_haft.rotation) * signf(spin)
	var sized: float = _stalled_mass(tangent, inertia, max_torque * delta / _stats.drive_speed,
			_haft_inertia, lever * lever)
	var torque: float = spin * sized / delta
	_haft.apply_torque(clampf(torque, -max_torque, max_torque))

## The groove's inner end as a hard stop for the body (issue #83).
##
## `min_reach` is meant to be a physical limit, like `max_reach`: the groove
## runs from one to the other. But a joint is only as stiff as the solver can
## make it, and this one is a chain -- body, pin, a haft of 0.05, groove, head
## -- asked to stop a body ten and twenty times heavier than what is on it.
## When the head is stopped on something and the body keeps coming, the
## solver gives, and the body runs on past its own head. Measured on the
## boomstick (head 0.1) launched off a bounce pad straight up under a
## ceiling: the muzzle stopped on the ceiling, the body at 1600 px/s took five
## ticks to stop, and it did so 22.9 px *past* its anchor, with the gun still
## pointing up and drawn through the body and the haft line running backwards
## from the body to the anchor for seven ticks. The same happens without the
## head's world sweep, only less (10 px), so it is the joint and not the
## sweep; and it is the boomstick because it is the lightest head.
##
## So here, between steps, a body inside `min_reach` of its own anchor loses
## the part of its velocity that is still carrying it onto the head. Only
## that part, and only down to the head's own speed along the haft or to
## zero, whichever is more: the body is never pushed back or sped up, so this
## can take energy out of a collision but never put any in, and a head
## knocked back into its owner does not throw the owner. The extension drive
## then brings the reach back out as it does from any other error.
##
## Only while the head is stopped on something -- touching it, or caught by
## the world sweep this tick -- because that is the only case the solver
## gets wrong. A head in clear air inside `min_reach` is one the body is
## about to carry along, and there the joint shares the velocity out between
## the two, which is right: stopping the body instead would throw away the
## body's momentum, and a shove on the body alone (a knockback, a bullet, a
## scenario setting the body's velocity) would come out a fraction of itself.
##
## It acts between steps, so it cannot undo a step that carried the body past
## the anchor on its own. Off the pad that step leaves the anchor 7 px ahead
## of the body, so it holds. Two bodies thrown at each other in mid-air at
## 1200-1800 px/s each close 40-60 px a tick, and there the body can still
## end up to 10 px behind for a tick or two, where it used to go 34 px behind
## for seven.
func _hold_min_reach() -> void:
	var axis: Vector2 = Vector2.RIGHT.rotated(_haft.rotation)
	var reach: float = (_head.global_position - global_position).dot(axis)
	if reach >= _stats.min_reach - MIN_REACH_SLACK:
		return
	var onto: float = linear_velocity.dot(axis)
	var allowed: float = maxf(_head.linear_velocity.dot(axis), 0.0)
	if onto > allowed:
		linear_velocity -= axis * (onto - allowed)

## Issue #667: which way the drag is circling, and whether the ground may
## shove the player against it.
##
## A steady circle swung on flat ground is meant to roll the player along
## the way it turns: the planted head bites and the angle drive's reaction
## carries the body round it. But the extension drive is an actuator between
## head and body too, and a head planted ahead of the body, pushing out,
## throws the body *back* (the reaction is the other way along the haft).
## Circling with a thumb that wanders off the stick's centre makes the drag
## length swell exactly as the head comes down in front of the player, so
## that push-off cancelled or beat the bite and the player went the wrong
## way (measured: the magnet and boomstick backed off flat ground on every
## lap of an off-centre circle, in both directions).
##
## So while the drag is clearly circling (`SWING_MIN_RATE`) and the head is
## on terrain, the part of the extension drive that would throw the body
## against the circling is faded out, fully once the haft is `SWING_YIELD`
## off vertical. A push straight down (a vault), or any drag not turning,
## is untouched.
const SWING_MIN_RATE: float = 2.0
const SWING_RATE_SMOOTHING: float = 0.4
const SWING_MIN_DRAG: float = 0.15
const SWING_YIELD: float = 0.5
## A drag that turns faster than this (rad/s) between two ticks has been
## snapped to a new aim, not swung, and carries no direction.
const SWING_MAX_RATE: float = 30.0
var _swing_rate: float = 0.0
var _swing_last_angle: float = 0.0
var _swing_tracking: bool = false

## The drag's turning rate (rad/s, positive clockwise on screen), smoothed.
func _track_swing(drag: Vector2, delta: float) -> void:
	if drag.length() < SWING_MIN_DRAG or _drag_released:
		_swing_rate = 0.0
		_swing_tracking = false
		return
	var angle: float = drag.angle()
	if _swing_tracking:
		var rate: float = wrapf(angle - _swing_last_angle, -PI, PI) / delta
		_swing_rate = 0.0 if absf(rate) > SWING_MAX_RATE else lerpf(_swing_rate, rate, SWING_RATE_SMOOTHING)
	_swing_last_angle = angle
	_swing_tracking = true

## +1 or -1 while the drag is circling, 0 otherwise.
func _swing_sign() -> float:
	return signf(_swing_rate) if absf(_swing_rate) >= SWING_MIN_RATE else 0.0

## A circling head hops on the floor, touching it every other tick, and a
## long head (the sword's blade) touches it with its centre well off the
## ground, so a probe under the centre misses it. The head counts as planted
## for SWING_PLANTED_TICKS after it last touched terrain.
const SWING_PLANTED_TICKS: int = 4
var _head_terrain_ticks: int = 0

func _track_head_terrain_contact() -> void:
	_head_terrain_ticks = maxi(_head_terrain_ticks - 1, 0)
	_scan_head_contacts()
	if _head_on_terrain:
		_head_terrain_ticks = SWING_PLANTED_TICKS

## What the head is touching this tick, read once: `_head_on_terrain` (anything
## but a player or a weapon head) and `_head_on_rival` (a player or a weapon
## head). The grip, the swing's planting and the pogo all ask; the head's
## contacts do not change within a tick, so one scan of them answers all three.
var _head_on_terrain: bool = false
var _head_on_rival: bool = false
var _contacts_frame: int = -1
var _contacts_head_id: int = 0

func _scan_head_contacts() -> void:
	var frame: int = Engine.get_physics_frames()
	var head_id: int = _head.get_instance_id()
	if frame == _contacts_frame and head_id == _contacts_head_id:
		return
	_contacts_frame = frame
	_contacts_head_id = head_id
	_head_on_terrain = false
	_head_on_rival = false
	for body: Node2D in _head.get_colliding_bodies():
		if body.is_in_group("players") or body is WeaponHeadType:
			_head_on_rival = true
		else:
			_head_on_terrain = true

## How much of `force` along `axis` to keep, so that the reaction on the body
## never runs against the circling. 1.0 when it does not.
func _swing_force_scale(axis: Vector2, force: float) -> float:
	var swing: float = _swing_sign()
	if swing == 0.0:
		return 1.0
	var against: float = swing * signf(force) * axis.x
	if against <= 0.0 or _head_terrain_ticks <= 0:
		return 1.0
	return 1.0 - clampf(against / SWING_YIELD, 0.0, 1.0)

## Extension drive: clamped force along the haft, per ADR-0006.
##
## Applied as an actuator between the two ends of the weapon -- the head takes
## the force, the body takes the reaction -- rather than as a shove on the
## head alone. That pairing is what makes a planted head able to move anyone:
## push out against something solid and the body is thrown the other way,
## which is the whole moveset.
##
## Same shape as the angle drive: ask for the velocity that lands on the
## commanded reach, bounded by the weapon's extension speed and by what it
## could still stop from, then clamp the force to `max_drive_force`. Easing
## back to rest needs nothing special here, because the commanded reach is
## what eases (see `_update_weapon_input`).
##
## Blocked, the drive pushes with its full rated force (issue #180). Sized on
## the pair's reduced mass, a head that cannot move -- planted for a vault,
## hooked over a ledge, pressed into another head in a clash -- could only
## ever be asked for `extend_speed * reduced_mass / delta`, however far it was
## from where it was told to be: 300 x 0.333 x 60, about 6000, for the axe
## rated 11000, which is why the axe used to fight a 6000 pickaxe to a dead
## heat. So while the head is blocked in the direction the drive is pushing
## it, the servo is sized so that a full stall -- asking for all of
## `extend_speed` from standing -- asks for exactly `max_drive_force`. See
## `_stalled_mass`. The speed it asks for is unchanged, so nothing is driven
## past `extend_speed`, and a head in clear air is sized exactly as before.
##
## The one exception is a steep push off the ground (#1278,
## `_ground_launch_scale`): there both `max_drive_force` and `extend_speed` are
## scaled up, by at most GROUND_LAUNCH_BOOST.
func _drive_extension(delta: float) -> void:
	var axis: Vector2 = Vector2.RIGHT.rotated(_haft.rotation)
	var reach: float = (_head.global_position - global_position).dot(axis)
	var error: float = weapon_length - reach
	var boost: float = _ground_launch_scale(axis, error)
	var max_force: float = _stats.max_drive_force * boost
	var extend_speed: float = _stats.extend_speed * boost
	# Both ends move, so the mass the drive is working against is the pair's
	# reduced mass, not the head's alone.
	var reduced_mass: float = 1.0 / (1.0 / _stats.mass + 1.0 / mass)
	var stop_limit: float = sqrt(2.0 * (max_force / reduced_mass) * absf(error))
	var limit: float = minf(extend_speed, stop_limit)
	var target_v: float = clampf(error / delta, -limit, limit)
	var relative_v: float = (_head.linear_velocity - linear_velocity).dot(axis)
	var drive_mass: float = _stalled_mass(axis * signf(target_v - relative_v), reduced_mass,
			max_force * delta / extend_speed, 0.0, 1.0)
	var force: float = clampf((target_v - relative_v) * drive_mass / delta, -max_force, max_force)
	force *= _swing_force_scale(axis, force)
	_head.apply_central_force(axis * force)
	apply_central_force(-axis * force)

## Issue #1278: launch power. Shoving a planted head into the ground throws
## the body up harder, for every weapon: while the head is on terrain and the
## arm is extending, the extension drive's force and speed are both scaled up
## by as much as GROUND_LAUNCH_BOOST. Both, because a vault is capped by
## `extend_speed` as much as by `max_drive_force`: the push stops adding once the
## body leaves the head at that speed, so more force alone would only get there
## sooner. Only a near-vertical shove gets it: the boost ramps in from nothing
## with the haft about 30 degrees off straight down (GROUND_LAUNCH_FROM_Y) to
## all of it straight down. So wall pushes, pokes along the floor, the
## steady-swing roll (#667), angled vaults and the bots' brake plants (60
## degrees below level, #963) are as they were. A head also touching a player or
## another weapon head gets none, so strikes and clashes are unchanged too (and
## `_head.drive_force`, which the clash rule compares, stays the true rating).
## The retired pogo gets none: a push into the ground charges its own launch
## (#271, #622).
## `ground_launch_boost` is the instance's copy: a scenario compares with it off,
## and a bot holds it at 1.0 so bots keep the drive they were tuned on
## (`Bot._keep_tuned_drive`).
const GROUND_LAUNCH_BOOST: float = 1.5
const GROUND_LAUNCH_FROM_Y: float = 0.87
var ground_launch_boost: float = GROUND_LAUNCH_BOOST

func _ground_launch_scale(axis: Vector2, error: float) -> float:
	if error <= 0.0 or not _head_on_terrain or _head_on_rival or _stats.special == &"pogo":
		return 1.0
	var steep: float = clampf((axis.y - GROUND_LAUNCH_FROM_Y) / (1.0 - GROUND_LAUNCH_FROM_Y), 0.0, 1.0)
	return 1.0 + (ground_launch_boost - 1.0) * steep

## What a drive sizes its servo on while its head is pushed along `push`
## (issue #180), for the extension drive (a mass) and the angle drive (an
## inertia: the haft's own `base` plus a mass at the end of the lever, whose
## square is `lever_sq`).
##
## In clear air, `free` -- what it always used. Blocked, `stall`: the size at
## which a full stall asks for exactly the drive's rated force. That is the
## floor this exists to add, so a stalled head pushes its rating and not the
## fraction of it that `free` works out to. But never above what the push
## really moves once the head is stopped -- the body, swinging or sliding
## against the head, plus whatever is behind the thing that stopped it -- so
## a head that is only stopped by something loose and light is not sized past
## the mass it is actually shoving. Sized past that, a velocity servo
## overshoots; at or under it, it cannot.
##
## Only the weapons whose `free` stall push was under their rating change at
## all: the axe (its 300 px/s over a 0.333 reduced mass) and the boomstick
## (0.1 head). For the rest `free` already stalled out past the clamp, and
## `stall` comes out under `free`.
func _stalled_mass(push: Vector2, free: float, stall: float, base: float, lever_sq: float) -> float:
	if push == Vector2.ZERO or stall <= free:
		return free
	var held: float = _head.mass_blocking(push)
	if held <= 0.0:
		return free
	var moved: float = 1.0 / (1.0 / (_stats.mass + held) + 1.0 / mass)
	return clampf(stall, free, maxf(free, base + moved * lever_sq))

func _update_weapon_visual() -> void:
	var pts := weapon_line.points
	pts[1] = to_local(_head.global_position)
	weapon_line.points = pts
	# The head body is rotation-locked, so the head's facing lives on what
	# hangs off it: every collision circle and the drawn art are turned to
	# point along the haft here. The circles are placed from the authored
	# offset each tick rather than turned from wherever they sat last tick --
	# a circle off the head's centre has to orbit the anchor, not spin in
	# place, and re-deriving it cannot accumulate drift.
	var held: float = _head_visual.rotation
	var turn: float = wrapf(_haft.rotation - _head.rotation - held, -PI, PI)
	var before := PackedVector2Array()
	for node: CollisionShape2D in _head_shapes:
		before.append(node.position)
	_place_head_circles(_head_circle_layout(held + turn), held + turn)
	# The turn just made is a teleport the engine never sees as motion; on a
	# long blade it can carry the tip through a thin slab. The head guards
	# it before the step runs (issue #48). If terrain is in the way, the head
	# keeps only the part of the turn before the first circle reaches it
	# (issue #109), and the facing catches up with the haft on a later tick.
	var allowed: float = _head.guard_turn(before)
	var facing: float = held + turn * allowed
	if allowed < 1.0:
		_place_head_circles(_head_circle_layout(facing), facing)
		_head.turn_placed()
	_head_visual.rotation = wrapf(facing, -PI, PI)

## Where each head circle sits relative to the anchor at `facing`.
func _head_circle_layout(facing: float) -> PackedVector2Array:
	var layout := PackedVector2Array()
	for i in _head_shapes.size():
		layout.append(_head_circle_offsets[i].rotated(facing))
	return layout

## Puts each head circle at `layout`, turned to `facing`.
func _place_head_circles(layout: PackedVector2Array, facing: float) -> void:
	for i in _head_shapes.size():
		var node: CollisionShape2D = _head_shapes[i]
		node.position = layout[i]
		node.rotation = facing
	if _head_polygon_node != null:
		_head_polygon_node.position = Vector2.ZERO
		_head_polygon_node.rotation = facing

# --- Presentation: identity and damage --------------------------------------
#
# AC-16/AC-17 and the D4 scope change. Three rules, all in this block:
#
#   * The body fill is the only thing damage is allowed to touch, and it is
#     free to converge toward DAMAGE_FILL_COLOR for every player alike --
#     that is what "how hurt someone is shows on their body" means.
#   * `identity_color` is what a player is found by. It changes only when the
#     player's phone picks another colour (`set_identity_color()`, issue
#     #151), and it is drawn in exactly two places: the outline traced around
#     the body, and the weapon head's fill.
#   * The weapon head is drawn as `WeaponStats.art_outline` and collides as
#     the circles fitted inside it (ADR-0010), so a hit lands where the art
#     is. The two cannot drift the way they had (a circular hitbox drawn as a
#     square): `weapon_head_circles_within_art` in the scenario runner reads
#     both back off a built rig and checks every circle against the drawn
#     polygon.

## Traces the body's own polygon once, in `identity_color`, and never touches
## it again. This is what stays legible once the fill has reddened past the
## point of being recognisable as anyone in particular.
func _build_identity_outline() -> void:
	var outline: Line2D = build_identity_outline_line(body_visual.polygon, identity_color)
	add_child(outline)
	# Just behind the haft in tree order (#91): same z_index, so the arm
	# draws over the outline rather than under it. The weapon head lives in
	# the rig beside the player and hit feedback sits at z 100, so neither's
	# layering changes.
	move_child(outline, weapon_line.get_index())
	_identity_outline = outline

## Gives the haft a taper and a haft-like colour instead of a bar of uniform
## width and stock white, so it reads as a handle rather than a floating line.
## Purely presentational -- the haft has no collision shape to derive a width
## from (it collides with nothing, per CONTEXT.md).
func _style_haft() -> void:
	style_haft_line(weapon_line)

# --- Shared with the Online client (issue #976) -------------------------------
#
# The builders below make the nodes a player is drawn with, from data alone, so
# the Online client's puppet (RemotePuppet.gd) builds the very same nodes rather
# than a second copy of the drawing that could drift (the #930 lesson).

## The identity outline traced round `polygon` (the body's), in `colour`.
static func build_identity_outline_line(polygon: PackedVector2Array, colour: Color) -> Line2D:
	var outline := Line2D.new()
	outline.name = "IdentityOutline"
	var pts: PackedVector2Array = polygon.duplicate()
	if pts.size() > 0:
		pts.append(pts[0])
	outline.points = pts
	outline.width = 4.0
	outline.default_color = colour
	outline.begin_cap_mode = Line2D.LINE_CAP_ROUND
	outline.end_cap_mode = Line2D.LINE_CAP_ROUND
	return outline

## Styles `line` as the haft: tapered from HAFT_BASE_WIDTH to HAFT_TIP_WIDTH, in HAFT_COLOR.
static func style_haft_line(line: Line2D) -> void:
	line.default_color = HAFT_COLOR
	line.width = HAFT_BASE_WIDTH
	line.begin_cap_mode = Line2D.LINE_CAP_ROUND
	line.end_cap_mode = Line2D.LINE_CAP_ROUND
	var taper := Curve.new()
	taper.add_point(Vector2(0.0, 1.0))
	taper.add_point(Vector2(1.0, HAFT_TIP_WIDTH / HAFT_BASE_WIDTH))
	line.width_curve = taper

## The body's fill for a player of `colour` at `amount` damage.
static func damage_fill(colour: Color, amount: float) -> Color:
	return colour.lerp(DAMAGE_FILL_COLOR, clampf(amount / DEATH_DAMAGE, 0.0, 1.0))

## The weapon head as drawn for `stats` (head-local, unrotated): its
## `art_outline` in `colour`, or the circles' bounding box in
## FALLBACK_HEAD_COLOR without art, with the dark `ink` outline as a child.
static func build_head_visual_for(stats: Resource, colour: Color, ink: Color) -> Polygon2D:
	var visual := Polygon2D.new()
	visual.name = "HeadVisual"
	if head_visual_is_fallback_for(stats):
		visual.polygon = _rect_from_bounds(_head_circle_bounds(stats))
		visual.color = FALLBACK_HEAD_COLOR
	else:
		visual.polygon = stats.art_outline
		visual.color = colour
	# Issue #360: a dark ink outline traced around the head, a child so it
	# rides the head's rotation and fades with its modulate. Drawing only.
	var edge := Line2D.new()
	edge.name = "HeadOutline"
	edge.points = visual.polygon
	edge.closed = true
	edge.width = 2.0
	edge.default_color = ink
	edge.joint_mode = Line2D.LINE_JOINT_ROUND
	visual.add_child(edge)
	return visual

## Whether `stats` has no art of its own, so its head draws as the fallback box.
static func head_visual_is_fallback_for(stats: Resource) -> bool:
	return stats.art_outline.size() < 3

## The grapple's hook or the boomerang drawn loaded on the head (issue #150),
## or null for a weapon with no loaded art.
static func build_loaded_visual(stats: Resource, colour: Color) -> Polygon2D:
	if stats.loaded_art.size() < 3:
		return null
	var visual := Polygon2D.new()
	visual.name = "LoadedVisual"
	visual.polygon = stats.loaded_art
	visual.color = colour
	return visual

## Repaints the body fill from `identity_color` (at zero damage) toward
## `DAMAGE_FILL_COLOR` (at `DEATH_DAMAGE`). Runs every physics tick rather
## than only from `take_damage()`, so the fill stays true to `damage` however
## it changed -- a strike, `start_round()`'s reset, or a scenario setting it
## directly, which is how this suite's own scenarios read and drive it.
func _update_damage_visual() -> void:
	var fill: Color = damage_fill(identity_color, damage)
	# Written only when it moved: setting it redraws the polygon every tick.
	if body_visual.color != fill:
		body_visual.color = fill

## Draws the weapon head as the art it was fitted to (ADR-0010): the weapon's
## own `art_outline`, in `identity_color`.
##
## A stats resource without a usable outline -- fewer than three points --
## falls back to the bounding box of its collision circles in
## `FALLBACK_HEAD_COLOR`, a colour that belongs to no player, so a weapon
## authored without art is visibly wrong rather than quietly guessed at. That
## is the same stance the shape-derived silhouette this replaces took, and
## for the same reason: the failure being guarded is the drawing and the
## hitbox parting ways. See `weapon_head_visual_is_fallback()`.
func _build_head_visual(stats: WeaponStatsType) -> Polygon2D:
	_head_visual_is_fallback = head_visual_is_fallback_for(stats)
	if _head_visual_is_fallback:
		push_warning("Player: weapon stats carry no art outline (%d points); falling back to the head circles' bounding box" % stats.art_outline.size())
	return build_head_visual_for(stats, identity_color, face_ink())

## The ink of the weapon head's dark outline (#360).
func head_outline_color() -> Color:
	if _head_visual == null:
		return face_ink()
	var edge: Line2D = _head_visual.get_node_or_null("HeadOutline") as Line2D
	return edge.default_color if edge != null else face_ink()

## The box the head's collision circles occupy, in head-local space. Only the
## fallback needs it: a head with no art still has to be drawn as something,
## and the circles are the only statement of where the head is.
static func _head_circle_bounds(stats: Resource) -> Rect2:
	var bounds := Rect2()
	for i in stats.head_circle_count():
		var centre: Vector2 = stats.head_circle_offsets[i]
		var radius: float = stats.head_circle_radii[i]
		var circle := Rect2(centre - Vector2(radius, radius), Vector2(radius, radius) * 2.0)
		bounds = circle if i == 0 else bounds.merge(circle)
	return bounds

static func _rect_from_bounds(rect: Rect2) -> PackedVector2Array:
	return PackedVector2Array([
		rect.position, Vector2(rect.end.x, rect.position.y),
		rect.end, Vector2(rect.position.x, rect.end.y)])

## The colour of the persistent identity outline as actually drawn, rather
## than the `identity_color` setting a caller trusts to have produced it.
func identity_outline_color() -> Color:
	return _identity_outline.default_color if _identity_outline != null else identity_color

## The colour the weapon's head is actually drawn in. Constant at any damage
## level (ADR-0005) for a known head shape; see `weapon_head_visual_is_fallback()`
## for the one case where it is deliberately not `identity_color`.
func weapon_head_color() -> Color:
	return _head_visual.color if _head_visual != null else identity_color

## The body's own fill colour -- the one visual here that `damage` is allowed
## to change.
func body_fill_color() -> Color:
	return body_visual.color

## The polygon the weapon's head is drawn as, in the head's local space.
## Exposed so a scenario can check the head's art against the head's hitbox
## without reaching into the rig's internals.
func weapon_head_visual_polygon() -> PackedVector2Array:
	return _head_visual.polygon if _head_visual != null else PackedVector2Array()

## The head's collision circles as the rig actually built them -- each an
## `offset` and a `radius` -- with the haft-facing turn taken back out, so
## they are in the same head-local space as `weapon_head_visual_polygon()`
## and the two can be compared directly. The pair is what ADR-0010's
## guarantee is about, and reading both off a live rig is how a scenario
## checks it without being told by the resource they both came from.
func weapon_head_circles() -> Array[Dictionary]:
	var circles: Array[Dictionary] = []
	if _head_visual == null:
		return circles
	var facing: float = _head_visual.rotation
	for node: CollisionShape2D in _head_shapes:
		var circle := node.shape as CircleShape2D
		if circle == null:
			continue
		circles.append({"offset": node.position.rotated(-facing), "radius": circle.radius})
	return circles

## The head's collision circles where the physics has them, in world space:
## each a `centre` and a `radius`. Not rebuilt from the anchor and the
## player-to-head direction the way a scenario can rebuild them from
## `weapon_head_circles()`: the head's facing follows the haft, which lags
## the anchor by a tick and need not point at it, and on a long blade that
## difference is several pixels at the tip. A question about where the blade
## actually went through (issue #48) has to be asked of where it actually is.
func weapon_head_circles_world() -> Array[Dictionary]:
	var circles: Array[Dictionary] = []
	for node: CollisionShape2D in _head_shapes:
		var circle := node.shape as CircleShape2D
		if circle == null or not node.is_inside_tree():
			continue
		circles.append({"centre": node.global_position, "radius": circle.radius})
	return circles

## The head's polygon collision shape, or null for a circles-only head (#465).
func weapon_head_polygon_shape() -> ConvexPolygonShape2D:
	if _head_polygon_node == null:
		return null
	return _head_polygon_node.shape as ConvexPolygonShape2D

## Whether the head is drawn as the bounding box of its circles -- the
## fallback for a weapon with no art -- rather than as its own `art_outline`.
func weapon_head_visual_is_fallback() -> bool:
	return _head_visual_is_fallback

# --- Presentation: hat and chosen colour (issue #151) -------------------------
#
# Both are picked on the phone and applied by ControllerServer. The hat is a
# child of the body, so it rides every swing (the body never rotates), hides
# with the body at an elimination and comes back with it at the next spawn;
# nothing here has to re-attach it.

## Issue #254: the face (outline, eyes) goes last, over the body and hat; the
## arm goes first, under them. The whole player draws one z above the stage's
## layer and the haft one below the player, so the haft stays at the stage's
## own z while the body covers it. The weapon head, in the rig beside the
## player, is at z 0 as well, so it too is under the body.
## The stage mood's ink for the outline and pupils (#255).
func set_ink(colour: Color) -> void:
	if _face != null:
		_face.set_ink(colour)
	if _head_visual != null:
		var edge: Line2D = _head_visual.get_node_or_null("HeadOutline") as Line2D
		if edge != null:
			edge.default_color = colour

func face_ink() -> Color:
	return _face.ink if _face != null else Color.BLACK

func _build_face() -> void:
	z_index = 1
	weapon_line.z_index = -1
	var face: Node2D = PlayerFaceScript.new()
	face.name = "Face"
	add_child(face)
	move_child(weapon_line, 0)
	move_child(face, get_child_count() - 1)
	var visuals: Array[Node2D] = [body_visual, _identity_outline]
	face.setup(self, visuals, _hat)
	_face = face

## Unit vector from this player toward its weapon head, which is where the
## eyes look. Falls back to the weapon's aim while there is no head.
func eye_look_dir() -> Vector2:
	if _head != null and is_instance_valid(_head):
		var d: Vector2 = _head.global_position - global_position
		if d.length() > 1.0:
			return d.normalized()
	return Vector2.from_angle(weapon_angle)

## Current eye state ("open", "blink", "squint", "dead") for the scenarios.
func eye_state() -> String:
	return _face.eye_state() if _face != null else "open"

## Current visual squash and stretch scale (Vector2.ONE at rest).
func squash_scale() -> Vector2:
	return _face.squash_scale() if _face != null else Vector2.ONE

func _build_hat() -> void:
	var hat: HatScript = HatScript.new()
	hat.name = "Hat"
	hat.position = Vector2(0.0, _body_top())
	hat.set_tint(identity_color)
	add_child(hat)
	# Over the body and its outline, under the haft: a swing passes in front.
	move_child(hat, weapon_line.get_index())
	_hat = hat

## The body polygon's top edge, in the body's frame (negative: above centre).
func _body_top() -> float:
	var top: float = 0.0
	for p: Vector2 in body_visual.polygon:
		top = minf(top, p.y)
	return top

## Wear hat `id`, one of `Hat.gd`'s IDS; anything else (or "none") is bare.
func set_hat(id: String) -> void:
	if _hat != null:
		_hat.set_hat(id)

## Eye style (issue #297), one of PlayerFace.gd's EYE_IDS; anything else is round.
func set_eyes(id: String) -> void:
	if _face != null:
		_face.set_eyes(id)

func eyes_id() -> String:
	return _face.eyes_style if _face != null else "round"

## The face node, for a scenario to read the pupils from.
func face_node() -> Node2D:
	return _face

func hat_id() -> String:
	return _hat.hat_id if _hat != null else HatScript.NONE

## The hat node itself, for a scenario to check where it sits.
func hat_node() -> Node2D:
	return _hat

## How far above the body's centre the top of this player reaches: the top of
## its hat, or the body's own top edge when bare. The name tag goes above it.
func hat_top() -> float:
	return -_body_top() + HatScript.height_of(hat_id())

## Repaint this player in `colour` (issue #151): the outline, the weapon head
## (unless it is the no-art fallback, which belongs to no one), the body fill's
## undamaged end, and whatever of the hat comes in the wearer's colour.
func set_identity_color(colour: Color) -> void:
	identity_color = colour
	if _identity_outline != null:
		_identity_outline.default_color = colour
	if _head_visual != null and not _head_visual_is_fallback:
		_head_visual.color = colour
	if _hat != null:
		_hat.set_tint(colour)
	if _loaded_visual != null:
		_loaded_visual.color = colour
	if _flail != null:
		_flail.set_colour(colour)
	_update_damage_visual()

# --- Input ------------------------------------------------------------------

func _update_weapon_input(delta: float) -> void:
	var effective_vector: Vector2 = _get_effective_vector(delta)
	_effective_input = effective_vector
	_drag_released = effective_vector == Vector2.ZERO or (has_controller and input_released)
	_track_swing(effective_vector, delta)
	if effective_vector != Vector2.ZERO:
		weapon_angle = effective_vector.angle()
		weapon_length = lerp(_stats.min_reach, _stats.max_reach, effective_vector.length())
		# Reeling in on a stuck hook (issue #150), the launcher is held in
		# on the rope: an arm pushed out at the surface it is reeling toward
		# would plant there and hold the player off at its own reach.
		if _is_out(_hook) and _hook.is_stuck():
			weapon_length = _stats.min_reach
	else:
		# Released: hold the last angle and ease the extension back to rest
		# over several physics frames rather than snapping or drifting.
		weapon_length = move_toward(weapon_length, _stats.min_reach, _stats.rest_return_speed * delta)

func _get_effective_vector(delta: float) -> Vector2:
	if round_locked:
		return Vector2.ZERO
	if has_controller:
		return input_vector
	match debug_source:
		DebugSource.MOUSE:
			return _update_mouse_vector()
		DebugSource.KEYBOARD:
			return _update_keyboard_vector(delta)
		_:
			return Vector2.ZERO

## Mirrors the phone's `pointerdown` anchor semantics: the drag is relative to
## where the button went down, and while no button is held the source reports
## `Vector2.ZERO` -- "not touching" -- so the weapon eases to rest exactly as a
## released touch does. Without the button gate the mouse asserts a non-zero
## vector permanently, which both snaps the weapon the instant a controller
## unbinds and silently drives a player during headless runs.
func _update_mouse_vector() -> Vector2:
	if not Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT):
		_mouse_anchor = Vector2(NAN, NAN)
		return Vector2.ZERO
	var mouse: Vector2 = get_global_mouse_position()
	if not is_finite(_mouse_anchor.x):
		_mouse_anchor = mouse
	var v: Vector2 = (mouse - _mouse_anchor) / mouse_drag_radius
	return v.limit_length(1.0)

func _update_keyboard_vector(delta: float) -> Vector2:
	var rotate_dir := float(Input.is_physical_key_pressed(KEY_D)) - float(Input.is_physical_key_pressed(KEY_A))
	var extend_dir := float(Input.is_physical_key_pressed(KEY_W)) - float(Input.is_physical_key_pressed(KEY_S))
	_keyboard_angle += rotate_dir * rotate_speed * delta
	var extend_range: float = _stats.max_reach - _stats.min_reach
	var t_speed: float = reach_speed / extend_range if extend_range > 0.0 else 0.0
	# Keep t just above zero so rotation keeps responding even when fully
	# retracted; a real zero vector is reserved for "not touching".
	_keyboard_t = clamp(_keyboard_t + extend_dir * t_speed * delta, KEYBOARD_MIN_T, 1.0)
	return Vector2.RIGHT.rotated(_keyboard_angle) * _keyboard_t

# --- Spawn ghosting (issue #1196) -------------------------------------------
#
# While spawn protected, this fighter's body and weapon pass through every
# other fighter's body and weapon, both ways, so nobody is shoved off at spawn:
# a collision exception between each pair of their bodies (the solver checks
# either body's list), each head's own sweep told to ignore the other's body,
# and each head pair left out of the clash correction. Stage, hazards and
# pickups are untouched: they are not other fighters. Kept up every tick,
# because a pickup rebuilds a rig with a fresh head. When protection ends, a
# pair whose bodies still overlap stays ghosted until they come apart, so the
# solver never pops two stacked fighters out of each other.

## The other fighters this one is ghosted against.
var _ghosted: Dictionary = {}

func _sync_spawn_ghosting() -> void:
	if spawn_protected and alive:
		for node: Node in get_tree().get_nodes_in_group("players"):
			if node == self or not is_instance_valid(node) or not bool(node.get("alive")):
				continue
			if not _ghosted.has(node):
				_ghosted[node] = true
			_set_ghosted_with(node, true)
	if _ghosted.is_empty():
		return
	for node: Variant in _ghosted.keys():
		if not is_instance_valid(node):
			_ghosted.erase(node)
			continue
		var other: Node = node
		var keep: bool = spawn_protected and alive and bool(other.get("alive"))
		if keep:
			continue
		# The other one's own protection keeps the pair until it ends too.
		if bool(other.get("spawn_protected")) and bool(other.get("alive")):
			_ghosted.erase(other)
			continue
		if alive and bool(other.get("alive")) and _bodies_overlap(other):
			continue
		_set_ghosted_with(other, false)
		_ghosted.erase(other)

## Every physics body of this fighter another fighter could touch: the body,
## the weapon head and a flail's ball.
func ghost_bodies() -> Array[PhysicsBody2D]:
	var out: Array[PhysicsBody2D] = [self]
	if _head != null and is_instance_valid(_head):
		out.append(_head)
	if _flail != null and _flail.ball != null and is_instance_valid(_flail.ball):
		out.append(_flail.ball)
	return out

func _set_ghosted_with(other: Node, on: bool) -> void:
	if not other.has_method("ghost_bodies"):
		return
	var mine: Array[PhysicsBody2D] = ghost_bodies()
	var theirs: Array[PhysicsBody2D] = other.ghost_bodies()
	for a: PhysicsBody2D in mine:
		for b: PhysicsBody2D in theirs:
			# One side's list is enough (the solver checks both). A pair with a
			# head keeps it on the head, which is freed with it when a rig is
			# rebuilt, so no fighter's body is left holding a dead head's RID.
			var holder: PhysicsBody2D = b if a == self and b != other else a
			var target: PhysicsBody2D = a if holder == b else b
			if on:
				holder.add_collision_exception_with(target)
			else:
				holder.remove_collision_exception_with(target)
				target.remove_collision_exception_with(holder)
	var their_body: RigidBody2D = other as RigidBody2D
	for head: PhysicsBody2D in mine.slice(1):
		_set_head_ghosted(head, their_body, theirs.slice(1), on)
	for head: PhysicsBody2D in theirs.slice(1):
		_set_head_ghosted(head, self, mine.slice(1), on)

## `head`'s sweep ignores `body`, and its clash correction ignores `heads`.
## The lists are replaced rather than edited, which is how a head notices
## its sweep exclusions changed (`WeaponHead._refresh_own_exclude`).
func _set_head_ghosted(head: Object, body: RigidBody2D, heads: Array[PhysicsBody2D], on: bool) -> void:
	var sweep: Array[RID] = (head.get("sweep_exclude") as Array[RID]).duplicate()
	var rid: RID = body.get_rid()
	if on and not sweep.has(rid):
		sweep.append(rid)
		head.set("sweep_exclude", sweep)
	elif not on and sweep.has(rid):
		sweep.erase(rid)
		head.set("sweep_exclude", sweep)
	var pairs: Array[Node] = (head.get("pair_exclude") as Array[Node]).duplicate()
	var changed: bool = false
	for other_head: PhysicsBody2D in heads:
		if on and not pairs.has(other_head):
			pairs.append(other_head)
			changed = true
		elif not on and pairs.has(other_head):
			pairs.erase(other_head)
			changed = true
	if changed:
		head.set("pair_exclude", pairs)

## Whether this fighter's body circle and `other`'s still overlap.
func _bodies_overlap(other: Node) -> bool:
	var other_2d: Node2D = other as Node2D
	if other_2d == null:
		return false
	return global_position.distance_to(other_2d.global_position) < _body_radius() + float(other.call("_body_radius"))

func _body_radius() -> float:
	var shape_node: CollisionShape2D = get_node_or_null("CollisionShape2D") as CollisionShape2D
	var circle: CircleShape2D = shape_node.shape as CircleShape2D if shape_node != null else null
	return circle.radius * absf(global_scale.x) if circle != null else 0.0

# --- Knockback and damage ---------------------------------------------------

## Body-to-body contact: a shove, and nothing else.
##
## Deliberately no damage here, and this is the load-bearing half of
## ADR-0005's split rather than an omission. Knockback is a movement effect:
## it moves people, and that is the whole of it. Damage comes from the swing,
## so that winning is about swinging well rather than about having momentum.
func _on_body_entered(body: Node) -> void:
	if body == self or not body.is_in_group("players"):
		return
	_pogo_body_stomp(body)
	var rel_vel: Vector2 = linear_velocity - body.linear_velocity
	if rel_vel.length() > knockback_threshold:
		var dir: Vector2 = (body.global_position - global_position).normalized()
		var speed: float = minf(rel_vel.length(), max_knockback_speed)
		body.apply_central_impulse(dir * speed * knockback_scale)

## A strike the head's own sweep caught, which is where every hard one shows
## up.
##
## The head stops a fast strike itself, before the solver has generated a
## contact for it (see `WeaponHead.swept_into`), so `_on_head_hit` below only
## ever sees the aftermath: measured on a 2468 px/s swing, the contact the
## engine reported carried 18 px/s. Scoring strikes off that alone would call
## every committed swing a tap and leave only slow contacts hurting anyone,
## which is the design exactly backwards.
##
## The speed used is the one the sweep took out of the head -- the component
## heading into what it hit -- so a head skimming along a surface is not
## scored as having swung into it. Read here rather than in the head so that
## a death, which relocates two bodies, happens between physics steps rather
## than inside one.
func _score_swept_strike() -> void:
	var hit: Object = _head.swept_into
	var speed: float = _head.swept_speed
	_head.swept_into = null
	_head.swept_speed = 0.0
	var struck: Node = hit as Node
	if struck == null or struck == self or not struck.is_in_group("players"):
		return
	if _stats.special == &"pogo":
		speed = _stomp_speed(struck, _head.global_position)
		if speed > 0.0:
			_land_strike(struck, speed, true)
		return
	_land_strike(struck, speed)

## This weapon's head touched something slowly enough for the solver to be
## the one that noticed. If it was another player, that is a strike too --
## a gentle one, and usually worth nothing once scored.
##
## The head is on its own collision layer and holds an explicit exception for
## its own player, so what arrives here is terrain, other players' bodies and
## other players' heads. Only a player is a strike; a head meeting a head is
## a clash, which is `WeaponHead`'s pair correction and the solver's business
## between them, and nobody's damage.
func _on_head_hit(body: Node) -> void:
	if body == self or not body.is_in_group("players") or _head == null:
		return
	var to_body: Vector2 = body.global_position - _head.global_position
	if to_body.length_squared() == 0.0:
		return
	if _stats.special == &"pogo":
		var stomp: float = _stomp_speed(body, _head.global_position)
		if stomp > 0.0:
			_land_strike(body, stomp, true)
		return
	# Only the part of the head's motion heading into the player counts, so
	# that a head skimming past somebody at speed is not scored as if it had
	# swung into them.
	_land_strike(body, _head_velocity.dot(to_body.normalized()))

## Both strike paths end here: score the speed, hand the damage over, and
## report the strike for `strike_landed`. Nothing is reported for a victim
## already out of play, or a contact too slow to have been a swing at all.
func _land_strike(victim: Node, speed: float, stomp: bool = false) -> void:
	if not victim.alive:
		return
	var amount: float = _strike_damage(speed)
	if stomp:
		# One stomp is one hit: the head, the body and the sweep all see the
		# same landing within a few ticks. The lock is only taken once the stomp
		# really lands below, so a too-slow touch or a teammate underfoot does
		# not swallow the next real stomp.
		if _stomp_lock > 0.0:
			return
		amount = _stomp_damage(speed)
	if _stats.stab_multiplier != 1.0 and _is_stab():
		amount = minf(amount * _stats.stab_multiplier, MAX_STRIKE_DAMAGE)
	if amount <= 0.0 and speed <= knockback_threshold:
		return
	if is_teammate(victim):
		return
	if stomp:
		_stomp_lock = POGO_STOMP_LOCK
	var bash: Callable = _shield_bash if _stats.special == &"shield" else Callable()
	_deliver_hit(victim, amount, _strike_point(victim), true, bash)

## Every hit ends here -- a strike, a bullet, a flail ball: nothing for a
## teammate, nothing taken through spawn protection, the damage through the
## victim's `take_damage()` (`recoil` false for a shot), then `before_report`
## (the shield's bash) and the hit reported as `strike_landed`. Returns the
## damage the victim took.
func _deliver_hit(victim: Node, amount: float, point: Vector2, recoil: bool = true, before_report: Callable = Callable()) -> float:
	if is_teammate(victim):
		return 0.0
	# Either side protected (#1196: a protected fighter hurts nobody either).
	if spawn_protected or victim.get("spawn_protected") == true:
		amount = 0.0
	amount = victim.take_damage(amount, point, self, recoil)
	if before_report.is_valid():
		before_report.call(victim)
	strike_landed.emit(victim, amount, point, _strike_was_lethal(victim, amount, point))
	return amount

## Whether the head's motion relative to the body is a stab: pointed mostly
## straight out along the haft rather than across it. Read here, not off
## `speed` in `_land_strike`, because that speed is only the component of the
## head's swept velocity heading into the victim -- a glancing strike can
## score high on it while the head itself moves mostly sideways. `_haft` is
## null only while the rig is torn down, between strikes and never during one.
func _is_stab() -> bool:
	if _haft == null:
		return false
	var relative_v: Vector2 = _head_velocity - linear_velocity
	var speed: float = relative_v.length()
	if speed <= 0.0:
		return false
	var axis: Vector2 = Vector2.RIGHT.rotated(_haft.rotation)
	return relative_v.dot(axis) / speed >= STAB_MIN_ALIGNMENT

## Where the head met `victim`: the leading edge of whichever head circle is
## nearest them.
func _strike_point(victim: Node2D) -> Vector2:
	var best: Vector2 = _head.global_position
	var best_distance: float = INF
	var radius: float = 0.0
	for node: CollisionShape2D in _head_shapes:
		if node == null or not node.is_inside_tree() or not (node.shape is CircleShape2D):
			continue
		var distance: float = node.global_position.distance_squared_to(victim.global_position)
		if distance < best_distance:
			best_distance = distance
			best = node.global_position
			radius = (node.shape as CircleShape2D).radius
	return best + (victim.global_position - best).normalized() * radius

## What a strike at this head speed takes off, scaled per ADR-0005: the
## weapon's `damage` is what a full-speed committed swing does, a slow
## contact does nothing, and everything between is proportional.
##
## Tuned high on purpose. The swing is the only damage source in the game --
## there are no ranged weapons -- so a hit has to carry the pace of a whole
## exchange. Measured across the swing the moveset actually produces, the
## pickaxe's 34 comes out at 14 for a flick and 44 for a committed full-reach
## sweep: three clean strikes to kill, and two if the head is carried in by a
## body already moving. Stick Fight's punch weight would be ten or more and
## rounds would drag, which ADR-0005 warns about by name.
## `base` is the full-speed damage, the weapon's `damage` unless given (the
## flail's ball passes its `ball_damage`).
func _strike_damage(speed: float, base: float = -1.0) -> float:
	var over: float = speed - MIN_STRIKE_SPEED
	if over <= 0.0:
		return 0.0
	if base < 0.0:
		base = _stats.damage
	var strike_scale: float = minf(over / (FULL_STRIKE_SPEED - MIN_STRIKE_SPEED), MAX_STRIKE_SCALE)
	return minf(base * strike_scale, MAX_STRIKE_DAMAGE)

# --- Firing (issue #55, ADR-0014) --------------------------------------------
#
# A weapon with a `fire_interval` -- the boomstick -- fires on its own: no
# new control, the phone stays drag-only. Every interval it shoots one bullet
# straight down the barrel and the shot kicks the shooter back the other way.
# Nothing here runs for a weapon whose interval is 0, which is every other
# weapon, so they are untouched.

## Counts the held weapon's interval down and fires when it runs out. Called
## only while this player is alive with a live rig, so an eliminated player or
## one between rounds never fires. The count starts over whenever a weapon is
## assigned or its rig is rebuilt, so the first shot comes a whole interval
## after the weapon was put in hand.
func _tick_fire(delta: float) -> void:
	if _stats.fire_interval <= 0.0:
		return
	_fire_clock += delta
	if _fire_clock + FIRE_CLOCK_EPSILON < _stats.fire_interval:
		return
	_fire_clock -= _stats.fire_interval
	_fire()

## Issue #952: seconds until the held weapon fires its next shot, or INF for a
## weapon that never fires on its own. Read-only; bots use it to line up.
func fire_ready_in() -> float:
	if _stats == null or _stats.fire_interval <= 0.0:
		return INF
	return maxf(_stats.fire_interval - _fire_clock, 0.0)

## One shot. The bullet leaves from the head's anchor along the haft's actual
## direction -- the barrel as drawn, which is where the player sees it point
## -- and the body takes `recoil_impulse` straight back along it.
func _fire() -> void:
	var host: Node = get_parent()
	if host == null or not _rig_is_live():
		return
	var axis: Vector2 = Vector2.RIGHT.rotated(_haft.rotation)
	var bullet: Node2D = ProjectileScene.instantiate() as Node2D
	bullet.setup(self, _head.global_position, axis, _stats)
	if weapon_stats != null and weapon_stats.resource_path != "":
		bullet.weapon_id = weapon_stats.resource_path.get_file().get_basename()
	host.add_child(bullet)
	# Forget bullets already gone. Untyped on purpose: a freed bullet is no
	# longer a Node, and a typed loop variable would refuse it.
	var in_flight: Array[Node] = []
	for b in _projectiles:
		if is_instance_valid(b):
			in_flight.append(b)
	in_flight.append(bullet)
	_projectiles = in_flight
	apply_central_impulse(-axis * _stats.recoil_impulse)

## A bullet this player fired hit `victim`. The same end as a strike: the
## damage goes through `take_damage()` and the hit is reported as
## `strike_landed`, so the hitmarker (#33) and the phones' buzz (#34) treat a
## bullet exactly as they treat a swing. Public because the bullet, not the
## player, is what noticed the hit.
func land_projectile_hit(victim: Node, amount: float, point: Vector2, weapon_id: String = "") -> void:
	if victim == self or not victim.alive:
		return
	# Issue #516: the weapon that fired the bullet, not the one held on arrival.
	# Only `strike_landed`'s handlers read it.
	hit_weapon_id = weapon_id
	_deliver_hit(victim, amount, point, false)
	hit_weapon_id = ""

## Issue #516: weapon id (file basename) credited with the hit being reported
## by `strike_landed` right now, or "" for the weapon held. Set only for the
## synchronous emit of an in-flight shot.
var hit_weapon_id: String = ""

## Whether a reported hit eliminated `victim`. A one-hit-KO mode (Sudden Death
## marks its players with the `one_hit_ko` meta) eliminates in its own
## `strike_landed` handler, after this is read, so a damaging hit counts.
## A hit taken on a shield face or open canopy face does not count as lethal
## there (issue #569), the same test `SuddenDeath` applies before eliminating.
func _strike_was_lethal(victim: Node, amount: float, point: Vector2 = Vector2.INF) -> bool:
	return not victim.alive or (amount > 0.0 and victim.has_meta("one_hit_ko") and not victim.hit_blocked(point))

## Issue #236: whether `other` is on this player's team in a Teams match.
func is_teammate(other: Node) -> bool:
	return team >= 0 and other != self and other.get("team") == team

## The physics RID of this player's weapon head, or an empty RID with no live
## rig. A bullet reads it every tick, so its shooter's own head -- whichever
## head the shooter holds now -- never blocks it (issue #61, ADR-0014).
func weapon_head_rid() -> RID:
	return _head.get_rid() if _head != null else RID()

## Frees every bullet this player still has in flight.
func _clear_projectiles() -> void:
	for bullet in _projectiles:
		if is_instance_valid(bullet):
			bullet.queue_free()
	_projectiles.clear()

## Grip (issue #110): a head planted on terrain bites into it.
##
## Godot combines two bodies' friction by taking the lower, and terrain has
## the default 1.0, so a head can be given more only by marking its material
## `rough`, which makes the head's own friction the one that counts. At the
## default a planted head slid 13-14 px when the body standing on it was
## knocked sideways at 300 px/s, and 11 px along the floor pushing off at 70
## degrees off vertical; at HEAD_GRIP_FRICTION neither moves.
##
## It is friction, so it holds only as hard as the head is pressed in:
## releasing the drag stops the pressing, and the head comes away as it
## always did. What friction alone gets wrong is the wedge -- a head pressed
## into a wall by a body that cannot give way, the drag turned away from the
## wall. The extension drive presses along the haft, into the wall, while the
## angle drive tries to slide the head off it, and at four times the grip
## nothing moves at all: measured, the rig froze and fell asleep there. So the
## grip yields to the drag. Once the haft is more than HEAD_GRIP_YIELD_START
## off where the drag points it fades, and past HEAD_GRIP_YIELD_FULL the head
## is back on plain friction, which is what frees it today. A drag held where
## it planted, or one the weapon is keeping up with, keeps the full grip.
##
## Terrain only. Against another head or a player's body the head keeps plain,
## non-rough friction, exactly what it had before: a grippy head would drag a
## struck player along its swing and lock clashing heads together, and a head
## that planted on a slippery-floor player keeps the slip that modifier gives
## that player's body. The grip is set from what the head touched last tick,
## so the first tick of a new contact runs on whatever the one before was.
##
## Issue #181: the full grip is per weapon (`WeaponStats.grip_friction`,
## HEAD_GRIP_FRICTION by default), and a fully yielded head on terrain drops
## to HEAD_YIELD_FRICTION rather than 1.0. At 1.0 the wedge above still froze
## on plain friction whenever the stalled extension drive pressed about as
## hard as the angle drive turned (the pickaxe at 750, 950 and 1000 px/s).
const HEAD_GRIP_FRICTION: float = 4.0
const HEAD_BASE_FRICTION: float = 1.0
const HEAD_YIELD_FRICTION: float = 0.5
const HEAD_GRIP_YIELD_START: float = 0.15
const HEAD_GRIP_YIELD_FULL: float = 0.5

## How far below the body (the sine of the angle under horizontal) the head
## must lie, and how far under it terrain must be, to count as on the floor.
const HEAD_FLOOR_GRIP_SLOPE: float = 0.35
const HEAD_FLOOR_PROBE: float = 20.0
## The drag's downward component (of a unit vector) that counts as pressing.
const HEAD_FLOOR_PRESS_MIN: float = 0.3

var _head_material: PhysicsMaterial

func _head_on_floor() -> bool:
	var head_position: Vector2 = _head.global_position
	if (head_position - global_position).normalized().y <= HEAD_FLOOR_GRIP_SLOPE:
		return false
	var query := PhysicsRayQueryParameters2D.create(
			head_position, head_position + Vector2(0.0, HEAD_FLOOR_PROBE), _head.collision_mask, [_head.get_rid()])
	return not get_world_2d().direct_space_state.intersect_ray(query).is_empty()

func _update_head_grip() -> void:
	if _head_material == null:
		return
	_track_head_terrain_contact()
	# Terrain only: any player or weapon head in the contacts lets go.
	var grip: float = 1.0 if _head_on_terrain and not _head_on_rival else 0.0
	var floor_friction: float = HEAD_BASE_FRICTION
	if grip > 0.0:
		floor_friction = HEAD_YIELD_FRICTION
		var error: float = absf(wrapf(weapon_angle - _haft.rotation, -PI, PI))
		grip = 1.0 - clampf(inverse_lerp(HEAD_GRIP_YIELD_START, HEAD_GRIP_YIELD_FULL, error), 0.0, 1.0)
		# Issue #620: a head on the floor cannot wedge the rig the way one on
		# a wall can -- the body is held up, not held back -- so it keeps its
		# full grip however far the drag turns. On the floor means terrain
		# right under the head, with the head below the body. Only while the
		# drag still presses the head down: a released or lifting or sideways
		# drag lets go, which is how a walker or a braking bot peels off.
		if not _drag_released and _effective_input.y >= HEAD_FLOOR_PRESS_MIN and _head_on_floor():
			grip = 1.0
	var friction: float = lerpf(floor_friction, _stats.grip_friction, grip)
	var rough: bool = grip > 0.0
	# Only on a change: every write re-sends the material to the server.
	if _head_material.rough != rough:
		_head_material.rough = rough
	if not is_equal_approx(_head_material.friction, friction):
		_head_material.friction = friction

# --- Gridlock phasing (issue #115) --------------------------------------------
#
# A head can end up on the far side of terrain from its own body -- under a
# platform too wide to swing round -- and the player is then gridlocked: the
# arm is intangible, the head is not, and the retraction only drags the head
# into the underside of the slab. So once the drag has been released for
# GRIDLOCK_PHASE_DELAY without a break and terrain still lies between the body
# and its head, the head phases (`WeaponHead.set_phased`): it passes through
# everything on its way home, scores no hits, grips nothing and touches no
# pad or wall, and is drawn at PHASED_HEAD_ALPHA. It turns solid again once
# nothing lies between it and the body and it overlaps nothing -- or, with
# nothing between them, once it is home. A head at rest by a body standing on
# the ground dips its circles into that ground, so "overlaps nothing" alone
# would leave it a ghost for as long as the player stood still. At home the
# anchor is on the body's side of the surface and the overlap is a few
# pixels, which the solver resolves back out of that side, as it does for
# any head resting on a floor.
#
# A new drag during the delay starts the count again. A drag after the head
# has phased does not turn it solid: it may be inside a slab, and a head
# turned solid there is thrown out of whichever side is nearer.
#
# The ghost look is on the head's art, never on the player's `modulate`,
# which spawn protection owns (#114).

## Seconds the drag must stay released, with the head still cut off from its
## body by terrain, before the head phases.
const GRIDLOCK_PHASE_DELAY: float = 1.5
## Seconds a head must stay embedded in terrain before it phases (#664): a head
## with its circle centres 3 px inside a wall is never a plant. Held or
## released, and whether or not the body is cut off from the anchor. It stays
## a ghost, even at home, until its circles are out of the wall.
const EMBEDDED_PHASE_DELAY: float = 1.5
## Alpha of the head's art while it is phased.
const PHASED_HEAD_ALPHA: float = 0.4
## How far past `min_reach` a head still counts as home for turning solid.
const GRIDLOCK_HOME_SLACK: float = 6.0
## Players' bodies share the terrain layer; a line-of-sight ray steps past up
## to this many of them before giving up.
const GRIDLOCK_MAX_SKIPS: int = 4

## Whether the drag was released on the latest tick, and for how long it has
## stayed released.
var _drag_released: bool = true
var _release_time: float = 0.0
## How long the head has stayed embedded in terrain (#664).
var _embedded_time: float = 0.0

## Whether this player's head is phased right now (issue #115).
func is_head_phased() -> bool:
	return _head != null and _head.phased

func _update_gridlock_phase(delta: float) -> void:
	if _drag_released:
		_release_time += delta
	else:
		_release_time = 0.0
	# A head with its circle centres inside terrain is wedged whether or not
	# the body is cut off from its anchor (#664): a long barrel or blade sunk
	# into a wall by a swing sits there held or released.
	if not _head.phased and _head.is_embedded():
		_embedded_time += delta
	else:
		_embedded_time = 0.0
	if _head.phased:
		if not _head_cut_off() and not _head.is_embedded() \
				and (not _head.overlaps_world() or _head_is_home()):
			_head.set_phased(false)
	elif _drag_released and _release_time >= GRIDLOCK_PHASE_DELAY and _head_cut_off():
		_head.set_phased(true)
	elif _embedded_time >= EMBEDDED_PHASE_DELAY:
		_head.set_phased(true)
	if _head_visual != null:
		var alpha: float = PHASED_HEAD_ALPHA if _head.phased else 1.0
		if not is_equal_approx(_head_visual.modulate.a, alpha):
			_head_visual.modulate.a = alpha

func _head_is_home() -> bool:
	return _head_distance() <= _stats.min_reach + GRIDLOCK_HOME_SLACK

## Whether terrain lies on the straight line from this body to its head's
## anchor. Other players' bodies are on the same layer but are not terrain.
func _head_cut_off() -> bool:
	return ShotSweepScript.terrain_between(get_world_2d().direct_space_state, global_position,
		_head.global_position, LAYER_WORLD, [get_rid(), _head.get_rid()], GRIDLOCK_MAX_SKIPS)

# --- Special weapons (issue #150) ---------------------------------------------
#
# Three weapons do something besides swing, named by `WeaponStats.special`.
# Nothing in this block runs for a weapon whose `special` is empty, which is
# every weapon from before them, so those are untouched.
#
#   * The grapple and the boomerang each launch something on a FLICK: a drag
#     that goes from near the centre (FLICK_FROM) out to near full length
#     (FLICK_TO) within FLICK_TICKS. An ordinary drag that eases out, or one
#     held out and moved around, never launches. While the thing is out, the
#     head is drawn without it (`loaded_art`, over the head's own art, is
#     hidden) and still swings as the launcher itself does. Once it is back,
#     `launch_cooldown` has to pass before the next flick counts.
#   * The grapple's hook (`GrappleHook.gd`) is told each tick whether the drag
#     is still held; releasing lets go.
#   * The boomerang (`Boomerang.gd`) flies out and back on its own.
#   * The flail (`FlailChain.gd`) is a ball on a real jointed chain hanging off
#     the head, built into the rig. The ball scores its own strikes here, the
#     same two ways the head does (its sweep and its contacts), against
#     `ball_damage` on the same speed scale, plus a shove along its path that
#     grows with its momentum.
#
# Every hit any of them lands goes through `land_projectile_hit` or the same
# end as a strike, so it is a `strike_landed` like any other: hitmarker, buzz,
# kill feed, announcer and awards all see it. Timers here are summed physics
# deltas, never the wall clock.

const FLICK_TICKS: int = 8
const FLICK_FROM: float = 0.35
const FLICK_TO: float = 0.8
## A flick has to go out straight (playtest 2026-09-27: swinging in a circle
## that passed near the centre fired the grapple and threw the boomerang).
## From the flick's lowest point to now, the straight-line distance must be at
## least this share of the path the drag actually took. A fast loop's arc
## scores about 0.83; a thumb flick with a slight curve (up to ~70 degrees of
## arc) still clears it.
const FLICK_MIN_STRAIGHTNESS: float = 0.92
## The most a flail ball's shove can be, however hard it was whipped.
const BALL_KNOCKBACK_MAX: float = 700.0

var _flail: FlailChainScript
var _hook: Node2D
var _boomerang: Node2D
var _magnet: MagnetScript
## Whether a hook or boomerang was out on the last tick, so its return is seen.
var _was_launched: bool = false
var _launch_cooldown: float = 0.0
var _loaded_visual: Polygon2D
var _effective_input: Vector2 = Vector2.ZERO
var _flick_history: PackedVector2Array = PackedVector2Array()
var _flick_armed: bool = false
## A flick made while the launcher cooled down, kept this long (#678).
const FLICK_BUFFER_TIME: float = 0.4
var _flick_buffer: float = 0.0

## The held weapon's `special`, or empty.
func weapon_special() -> StringName:
	return _stats.special if _stats != null else &""

## The flail's chain and ball, or null for any other weapon.
func flail_chain() -> RefCounted:
	return _flail

func flail_ball() -> RigidBody2D:
	return _flail.ball if _flail != null else null

## The grapple's hook or the boomerang while it is out, else null.
func launched_hook() -> Node2D:
	return _hook if _is_out(_hook) else null

func launched_boomerang() -> Node2D:
	return _boomerang if _is_out(_boomerang) else null

## Whether the launcher's loaded art is showing: nothing out, and not cooling down.
func special_loaded() -> bool:
	return _loaded_visual != null and _loaded_visual.visible

## Whether a flick now would launch.
func special_ready() -> bool:
	return launched_hook() == null and launched_boomerang() == null and _launch_cooldown <= 0.0 \
		and not is_head_phased()

func _build_special(axis: Vector2) -> void:
	_clear_launched()
	_launch_cooldown = 0.0
	_pogo_charge = 0.0
	_pogo_cooldown = 0.0
	_stomp_lock = 0.0
	# A drag held through a weapon swap is not a flick.
	_flick_armed = false
	_flick_buffer = 0.0
	_flick_history.clear()
	match _stats.special:
		&"flail":
			_flail = FlailChainScript.new()
			_flail.build(self, _rig, _head, _stats, axis, identity_color)
			_flail.ball.body_entered.connect(_on_ball_hit)
		&"magnet":
			_magnet = MagnetScript.new()
			_magnet.setup(self, _stats)
			add_child(_magnet)
		&"grapple", &"boomerang":
			_loaded_visual = build_loaded_visual(_stats, identity_color)
			if _loaded_visual != null:
				_head_visual.add_child(_loaded_visual)

func _tick_special(delta: float) -> void:
	match _stats.special:
		&"flail":
			_tick_flail()
		&"umbrella":
			_tick_umbrella(delta)
		&"grapple", &"boomerang":
			_tick_launcher(delta)
		&"pogo":
			_tick_pogo(delta)

func _tick_launcher(delta: float) -> void:
	var flicked: bool = _detect_flick()
	if flicked and flick_launch_enabled and _recall_homing_hook():
		_launch_special() # a re-flick while the hook flies home fires at once (#678)
		return
	if _is_out(_hook):
		_hook.set_held(not _drag_released)
		return
	if _is_out(_boomerang):
		return
	if _was_launched:
		_was_launched = false
		_hook = null
		_boomerang = null
		_launch_cooldown = _stats.launch_cooldown
		_set_loaded(true)
	if _launch_cooldown > 0.0:
		_launch_cooldown = maxf(0.0, _launch_cooldown - delta)
	# A flick during the cooldown is kept a moment and fires once it is over,
	# while the drag is still held (#678).
	if flicked and _launch_cooldown > 0.0:
		_flick_buffer = FLICK_BUFFER_TIME
	elif _flick_buffer > 0.0:
		_flick_buffer = maxf(0.0, _flick_buffer - delta)
		flicked = _launch_cooldown <= 0.0 and not _drag_released
	# Not from a phased head (issue #115): a ghost scores nothing and grips
	# nothing, and it may be inside the slab it was trapped under.
	if flicked and flick_launch_enabled and _launch_cooldown <= 0.0 and not _head.phased:
		_flick_buffer = 0.0
		_launch_special()

## #678: a grapple hook flying home after a let-go is dropped so a new launch
## can go at once, with no cooldown. True when it was (or nothing is out and
## the hook is only cooling down); false while a hook is flying, stuck or
## reeling, or for any other weapon.
func _recall_homing_hook() -> bool:
	if _stats.special != &"grapple" or _head == null or _head.phased:
		return false
	if _is_out(_hook):
		if not _hook.is_going_home():
			return false
		_hook.queue_free()
	elif not _was_launched and _launch_cooldown <= 0.0:
		return false # nothing to recall: the ordinary path launches
	_hook = null
	_was_launched = false
	_launch_cooldown = 0.0
	_flick_buffer = 0.0
	_set_loaded(true)
	return true

## Whether this tick's drag completes a flick. Called every tick so the history
## stays current; a flick is spent whether or not anything could launch.
func _detect_flick() -> bool:
	# #1197: the countdown's held zero is not a drag at rest, so a drag held
	# through it does not flick at GO.
	if round_locked:
		_flick_armed = false
		_flick_history.clear()
		return false
	var input: Vector2 = _effective_input
	var length: float = input.length()
	_flick_history.append(input)
	if _flick_history.size() > FLICK_TICKS:
		_flick_history.remove_at(0)
	if length <= FLICK_FROM:
		_flick_armed = true
		return false
	if not _flick_armed or length < FLICK_TO:
		return false
	var lowest_at: int = -1
	var lowest: float = INF
	for i in _flick_history.size():
		if _flick_history[i].length() < lowest:
			lowest = _flick_history[i].length()
			lowest_at = i
	if lowest > FLICK_FROM:
		return false
	var path: float = 0.0
	for i in range(lowest_at, _flick_history.size() - 1):
		path += _flick_history[i].distance_to(_flick_history[i + 1])
	if _flick_history[lowest_at].distance_to(input) < FLICK_MIN_STRAIGHTNESS * path:
		# A curve, not a flick: spent, so the rest of the swing cannot fire.
		_flick_armed = false
		return false
	_flick_armed = false
	return true

## Issue #481: an action press (PC Space, a pad bumper or stick click) throws the
## boomerang the way a flick does -- same readiness, same launch -- and reports
## whether it did, so the caller toggles release only when it did not.
func try_action_throw() -> bool:
	if _stats == null or not alive or round_locked:
		return false
	if _stats.special != &"boomerang" and not (_stats.special == &"grapple" and not flick_launch_enabled):
		return false
	# A press while the hook flies home, or in its cooldown, throws again rather
	# than toggling release (#678).
	_recall_homing_hook()
	if not special_ready() or _head == null or _head.phased:
		return false
	_launch_special()
	return launched_boomerang() != null or launched_hook() != null

func _launch_special() -> void:
	var host: Node = get_parent()
	if host == null or not _rig_is_live():
		return
	var direction: Vector2 = _effective_input.normalized()
	if direction == Vector2.ZERO:
		direction = Vector2.RIGHT.rotated(_haft.rotation)
	var origin: Vector2 = _launch_origin(float(_stats.projectile_radius))
	var thrown: Node2D
	if _stats.special == &"grapple":
		thrown = GrappleHookScript.new()
		_hook = thrown
	else:
		thrown = BoomerangScript.new()
		_boomerang = thrown
	thrown.setup(self, origin, direction, _stats)
	host.add_child(thrown)
	_was_launched = true
	_set_loaded(false)

## Where a launch starts: the head's anchor, or as far toward it from the body's
## centre as a circle of `radius` gets without meeting anything, so a hook or
## a boomerang never starts inside a wall the head is pressed against.
func _launch_origin(radius: float) -> Vector2:
	var shape := CircleShape2D.new()
	shape.radius = maxf(0.5, radius)
	var query := PhysicsShapeQueryParameters2D.new()
	query.shape = shape
	query.transform = Transform2D(0.0, global_position)
	query.motion = _head.global_position - global_position
	query.collision_mask = LAYER_WORLD
	query.exclude = [get_rid()]
	var fractions: PackedFloat32Array = get_world_2d().direct_space_state.cast_motion(query)
	var safe: float = fractions[0] if fractions.size() >= 1 else 1.0
	return global_position + query.motion * safe

func _set_loaded(loaded: bool) -> void:
	if _loaded_visual != null:
		_loaded_visual.visible = loaded

func _is_out(node: Variant) -> bool:
	return is_instance_valid(node) and not (node as Node).is_queued_for_deletion()

## Frees a hook or boomerang still out: the player left play or changed weapon.
func _clear_launched() -> void:
	for node: Variant in [_hook, _boomerang]:
		if is_instance_valid(node):
			(node as Node).queue_free()
	_hook = null
	_boomerang = null
	_was_launched = false

func _tick_flail() -> void:
	if _flail == null or _flail.ball == null or not _flail.ball.is_inside_tree():
		return
	var ball: WeaponHeadType = _flail.ball
	var hit: Object = ball.swept_into
	var speed: float = ball.swept_speed
	ball.swept_into = null
	ball.swept_speed = 0.0
	var struck: Node = hit as Node
	if struck != null and struck != self and struck.is_in_group("players"):
		_land_ball_strike(struck, speed)
	_flail.tick(_release_time)

## The ball touched something slowly enough for the solver to notice it.
func _on_ball_hit(body: Node) -> void:
	if _flail == null or _flail.ball == null or body == self or not body.is_in_group("players"):
		return
	var to_body: Vector2 = body.global_position - _flail.ball.global_position
	if to_body.length_squared() == 0.0:
		return
	_land_ball_strike(body, _flail.ball_velocity.dot(to_body.normalized()))

## A flail ball strike: `ball_damage` on the strike scale, and a shove along the
## ball's path worth its momentum times `ball_knockback`, up to
## BALL_KNOCKBACK_MAX. Reported as `strike_landed` like any strike.
func _land_ball_strike(victim: Node, speed: float) -> void:
	if not victim.alive:
		return
	var amount: float = _strike_damage(speed, _stats.ball_damage)
	if amount <= 0.0 and speed <= knockback_threshold:
		return
	var ball: RigidBody2D = _flail.ball
	var toward: Vector2 = ((victim as Node2D).global_position - ball.global_position).normalized()
	var point: Vector2 = ball.global_position + toward * float(_stats.ball_radius)
	if amount > 0.0 and victim is RigidBody2D and victim.get("spawn_protected") != true:
		var shove: float = minf(speed * ball.mass * float(_stats.ball_knockback), BALL_KNOCKBACK_MAX)
		(victim as RigidBody2D).apply_central_impulse(toward * shove)
	_deliver_hit(victim, amount, point)

# --- Umbrella (issue #269) ---------------------------------------------------
#
# Held with the aim up, the umbrella is open: the canopy slows the fall, the
# wind zone pushes the holder harder, and a hit that lands on the canopy's face
# is mostly turned. Pointed anywhere else it is a short poker and does none of
# this. All of it keys on `WeaponStats.special == &"umbrella"`.

## How far from straight up the aim may be, as the cosine, and still count as
## held overhead (about 45 degrees).
const CANOPY_OVERHEAD_COS: float = 0.7
## The fastest an open canopy lets the body fall, in px/s (down from 140 in #666; a steady fall settles about one tick of gravity above it).
const CANOPY_FALL_CAP: float = 60.0
## How much harder a wind zone pushes a body under an open canopy.
const CANOPY_WIND_MULTIPLIER: float = 4.0
## Share of a hit's damage that gets through the canopy face.
const CANOPY_BLOCK_FACTOR: float = 0.25
## A hit is on the face when it comes from within this cosine of the aim.
const CANOPY_FACE_COS: float = 0.3

## Least gap between two canopy-open sounds from one fighter, in seconds (#1095).
const CANOPY_SOUND_GAP_SEC: float = 0.5
var _canopy_was_open: bool = false
var _canopy_sound_cooldown: float = 0.0

## Whether an umbrella is in hand and held overhead.
func canopy_open() -> bool:
	if _stats == null or _stats.special != &"umbrella" or not _rig_is_live():
		return false
	var offset: Vector2 = _head.global_position - global_position
	return offset.length() > 1.0 and offset.normalized().y <= -CANOPY_OVERHEAD_COS

## Whether `point` (world) is on the side of the body the open canopy covers.
func canopy_faces(point: Vector2) -> bool:
	var aim: Vector2 = (_head.global_position - global_position).normalized()
	var to_point: Vector2 = point - global_position
	return to_point.length() > 0.0 and aim.dot(to_point.normalized()) >= CANOPY_FACE_COS

## What a wind zone multiplies its push on this body by.
func wind_multiplier() -> float:
	return CANOPY_WIND_MULTIPLIER if canopy_open() else 1.0

func _tick_umbrella(delta: float) -> void:
	var open: bool = canopy_open()
	# A soft cue on the closed-to-open edge (#1095), at most once per
	# CANOPY_SOUND_GAP_SEC so a wobbling aim does not spam. Online clients hear
	# it through the generic Sfx snapshot trailer.
	_canopy_sound_cooldown = maxf(0.0, _canopy_sound_cooldown - delta)
	if open and not _canopy_was_open and _canopy_sound_cooldown <= 0.0 and bool(get("alive")):
		_canopy_sound_cooldown = CANOPY_SOUND_GAP_SEC
		var sfx: Node = get_node_or_null(^"/root/Sfx")
		if sfx != null:
			sfx.play(&"umbrella_open", global_position, 1.0)
	_canopy_was_open = open
	if open and linear_velocity.y > CANOPY_FALL_CAP:
		linear_velocity.y = CANOPY_FALL_CAP
# --- Pogo (issue #271) --------------------------------------------------------
#
# A head touching terrain bounces the player a little, by itself. Pushing the
# head into the ground charges it; letting go launches the player away from
# where the head was aimed. Damage comes only from a stomp: the player or the
# head coming down on an opponent from above, moving downward. A pogo swung
# into someone sideways does nothing (`_land_strike` is only reached with
# `stomp` for a pogo).

## How far down a pogo has to be moving, in px/s, for landing on someone to
## be a stomp rather than a touch.
const POGO_STOMP_MIN_SPEED: float = 250.0
## Pause after a bounce or launch before the next automatic bounce, so one
## ground contact is one bounce rather than one per tick.
const POGO_REBOUND_COOLDOWN: float = 0.25
## How far out the drag has to be to count as pushing into the ground.
const POGO_PUSH_FROM: float = 0.8
## How far below the pogo's body a victim's centre must be for a body landing
## on them to be from above.
const POGO_STOMP_BELOW: float = 12.0

## Seconds after a stomp lands before the next can.
const POGO_STOMP_LOCK: float = 0.5

var _stomp_lock: float = 0.0
var _pogo_charge: float = 0.0
var _pogo_cooldown: float = 0.0
var _pogo_aim: Vector2 = Vector2.DOWN

## How charged the pogo is, 0 to 1.
func pogo_charge() -> float:
	if _stats == null or _stats.pogo_charge_time <= 0.0:
		return 0.0
	return clampf(_pogo_charge / _stats.pogo_charge_time, 0.0, 1.0)

func _pogo_grounded() -> bool:
	_scan_head_contacts()
	return _head_on_terrain

func _tick_pogo(delta: float) -> void:
	_pogo_cooldown = maxf(0.0, _pogo_cooldown - delta)
	_stomp_lock = maxf(0.0, _stomp_lock - delta)
	var grounded: bool = _pogo_grounded()
	var pushing: bool = _effective_input.length() >= POGO_PUSH_FROM
	if pushing:
		_pogo_aim = _effective_input.normalized()
		if grounded:
			_pogo_charge = minf(_pogo_charge + delta, _stats.pogo_charge_time)
		return
	if _pogo_charge > 0.0:
		if grounded:
			_pogo_launch(lerpf(_stats.pogo_bounce_speed, _stats.pogo_launch_speed, pogo_charge()))
		_pogo_charge = 0.0
		return
	if grounded and _pogo_cooldown <= 0.0:
		_pogo_launch(_stats.pogo_bounce_speed)

## Sends the player away from the head's aim at `speed`, replacing their
## velocity along that direction rather than adding to it.
func _pogo_launch(speed: float) -> void:
	var direction: Vector2 = -_pogo_aim
	if _effective_input != Vector2.ZERO and _effective_input.length() < POGO_PUSH_FROM:
		direction = -_effective_input.normalized()
	linear_velocity = direction * speed
	_pogo_cooldown = POGO_REBOUND_COOLDOWN

## The downward speed, px/s, this pogo is landing on `victim` with from `from`
## (the head, or the body), or 0 when it is not a stomp: the victim is not
## below, or the pogo is not moving down fast enough.
func _stomp_speed(victim: Node2D, from: Vector2) -> float:
	if victim.global_position.y <= from.y + POGO_STOMP_BELOW:
		return 0.0
	var speed: float = maxf(_head_velocity.y, linear_velocity.y)
	return speed if speed >= POGO_STOMP_MIN_SPEED else 0.0

## Damage of a stomp: the pogo's `damage` for one at its launch speed, in
## proportion below and a little over above, capped like every strike.
func _stomp_damage(speed: float) -> float:
	if _stats.pogo_launch_speed <= 0.0:
		return 0.0
	return minf(_stats.damage * minf(speed / _stats.pogo_launch_speed, MAX_STRIKE_SCALE), MAX_STRIKE_DAMAGE)

## The pogo's body landing on `body` from above is a stomp.
func _pogo_body_stomp(body: Node) -> void:
	if _stats == null or _stats.special != &"pogo" or not _rig_is_live():
		return
	var speed: float = _stomp_speed(body, global_position)
	if speed > 0.0:
		_land_strike(body, speed, true)

# --- Shield (issue #275) -----------------------------------------------------
#
# Bash and block. A hit that lands on the side the shield faces is mostly
# turned; a strike with the shield does little damage but shoves its victim.

## Share of a hit's damage that gets through the shield's face.
const SHIELD_BLOCK_FACTOR: float = 0.1
## A hit is on the face when it comes from within this cosine of the aim.
const SHIELD_FACE_COS: float = 0.3
## Impulse a shield bash gives the victim, along the line from the holder.
const SHIELD_BASH_IMPULSE: float = 900.0
## Impulse a blocked hit gives its attacker, away from the shield holder.
const SHIELD_RECOIL_IMPULSE: float = 450.0

## Whether a shield is in hand and `point` (world) is on the side it covers.
func shield_blocks(point: Vector2) -> bool:
	if _stats == null or _stats.special != &"shield" or not _rig_is_live():
		return false
	var offset: Vector2 = _head.global_position - global_position
	var to_point: Vector2 = point - global_position
	if offset.length() <= 1.0 or to_point.length() <= 0.0:
		return false
	return offset.normalized().dot(to_point.normalized()) >= SHIELD_FACE_COS

## Issue #631, ADR-0024: whether the shield in hand turns a shot that flies
## from `from` to `to` (world) this tick, a shot `radius` thick. Only the
## shield's FACE does: the segment must touch the head's polygon, travelling
## against the side the shield faces (the same cosine as `shield_blocks`), so
## its back and its edges let a shot through. Swept: the whole segment is
## tested, never just its end, so a fast bullet cannot skip the plate.
func shield_face_blocks(from: Vector2, to: Vector2, radius: float = 0.0) -> bool:
	if _stats == null or _stats.special != &"shield" or not _rig_is_live() or not alive:
		return false
	var plate: ConvexPolygonShape2D = weapon_head_polygon_shape()
	if plate == null or to.is_equal_approx(from):
		return false
	var facing: Vector2 = _head.global_position - global_position
	if facing.length() <= 1.0:
		return false
	if (to - from).normalized().dot(facing.normalized()) >= -SHIELD_FACE_COS:
		return false
	var world := PackedVector2Array()
	for corner: Vector2 in plate.points:
		world.append(_head_polygon_node.global_transform * corner)
	if radius > 0.0:
		var grown: Array[PackedVector2Array] = Geometry2D.offset_polygon(world, radius)
		if not grown.is_empty():
			world = grown[0]
	if Geometry2D.is_point_in_polygon(from, world) or Geometry2D.is_point_in_polygon(to, world):
		return true
	for i in world.size():
		if Geometry2D.segment_intersects_segment(from, to, world[i], world[(i + 1) % world.size()]) != null:
			return true
	return false

## Whether a hit at `point` (world) lands on an open canopy's face or a
## shield's face: the hits that never eliminate in a one-hit mode (issue #569).
func hit_blocked(point: Vector2) -> bool:
	if point == Vector2.INF:
		return false
	return (canopy_open() and canopy_faces(point)) or shield_blocks(point)

func _shield_bash(victim: Node) -> void:
	if not victim.alive or not (victim is RigidBody2D) or victim.get("spawn_protected") == true:
		return
	var away: Vector2 = (victim.global_position - global_position).normalized()
	(victim as RigidBody2D).apply_central_impulse(away * SHIELD_BASH_IMPULSE)

func _shield_recoil(attacker: Node) -> void:
	if attacker == null or attacker == self or not (attacker is RigidBody2D):
		return
	var away: Vector2 = ((attacker as RigidBody2D).global_position - global_position).normalized()
	(attacker as RigidBody2D).apply_central_impulse(away * SHIELD_RECOIL_IMPULSE)
