extends Node

## The one Sudden Death tiebreaker (issues #554, #556): the players a round
## ended level between play on, one hit to KO (`SuddenDeath.gd`), and the
## stage escalates so a cautious pair cannot stall it. After `RAIN_START_SEC`
## the existing `FallingRock` hazard rains over the stage (announced "Sudden
## Death!"), faster every `RAIN_RAMP_STEP_SEC`; a rock is a one-hit KO like any
## damaging hit, and a hit on a shield or open canopy face is a block (#569).
## At `OVERTIME_BACKSTOP_SEC` a round somehow still tied ends as a draw: nobody
## scores and the announcer says "Draw!" -- except a Capture the Flag or Soccer
## overtime, which has no draw (#1365, `overtime_never_draws`).
##
## `RoundManager` starts one when a round ends level in any mode (the last
## players or teams going down on the same tick, `_start_tiebreaker`), and
## Stock's time limit starts one in place when the most lives are tied
## (`begin_overtime`). A double KO inside it replays it among the same players,
## keeping this clock and the rain. The rain and every rock stop at round end.
##
## Preloaded by path, never referenced by `class_name` (CLAUDE.md).

const SuddenDeathScript := preload("res://scripts/SuddenDeath.gd")
const NetSyncScript := preload("res://scripts/NetSync.gd")
const FallingRockScene: PackedScene = preload("res://scenes/parts/FallingRock.tscn")

## Seconds of tiebreaker before the first rock.
const RAIN_START_SEC: float = 15.0
## Seconds between rocks when the rain starts, and what each ramp step
## multiplies that gap by, down to a floor of `RAIN_MIN_INTERVAL_SEC`.
const RAIN_START_INTERVAL_SEC: float = 2.0
const RAIN_RAMP_STEP_SEC: float = 5.0
const RAIN_RAMP_FACTOR: float = 0.7
const RAIN_MIN_INTERVAL_SEC: float = 0.4
## Seconds of tiebreaker after which a still-tied round ends as a draw.
const OVERTIME_BACKSTOP_SEC: float = 60.0
## Rocks start this far above the stage's view and this far in from its sides.
const RAIN_TOP_MARGIN: float = 40.0
const RAIN_SIDE_MARGIN: float = 80.0
## A ceiling (#1364): one body that is the first solid thing under the top of
## the view across this many columns of the middle `CEILING_SPAN` of the rain
## band, with every spawn point under it. The CTF halls and the Soccer pitches
## are closed by such a roof. Under one, rain starts just below it instead.
const CEILING_SAMPLES: int = 9
const CEILING_SPAN: float = 0.8
## How far below the top of the ceiling a column is searched, in `CEILING_STEP`
## steps, for room for a rock; a column with none (a wall) picks another x, up
## to `CEILING_TRIES` times.
const CEILING_MAX_DEPTH: float = 320.0
const CEILING_STEP: float = 4.0
const CEILING_TRIES: int = 6
## Gap between a ceiling and a rock hanging under it.
const CEILING_GAP: float = 4.0
## Mirrors `Player.LAYER_WORLD` (terrain and players), as `FallingRock` does.
const _WORLD_LAYER: int = 1
const _PLAYERS_GROUP: StringName = &"players"

## An announcer line (#370); the Announcer listens for it.
signal callout(sound: StringName)

## Whether starting calls "Sudden Death!". `RoundManager` turns it off and
## announces through its banner (or Stock's "Overtime!") instead.
var announce_start: bool = true
var round_manager: Node
## Seconds since the tiebreaker began; not reset by a replay.
var elapsed: float = 0.0
## Rocks dropped so far.
var rocks_dropped: int = 0
## Whether the backstop ended it as a draw.
var drawn: bool = false

var _one_hit: Node = null
var _rain_on: bool = false
var _rocks: Array = []
var _rain_timer: float = 0.0
var _rain_rng: RandomNumberGenerator
var _slots: Array[int] = []
## The stage the ceiling was found for, and the ceiling's RID (empty: none).
var _ceiling_stage_id: int = 0
var _ceiling: RID = RID()
## slot -> the Callable connected to that player's `eliminated`.
var _handlers: Dictionary = {}

func setup(manager: Node) -> void:
	round_manager = manager

## Starts the tiebreaker among `slots`, or re-arms it among them after a
## double KO replay, keeping the clock and any rocks already falling.
func start_round(slots: Array[int]) -> void:
	if round_manager == null:
		return
	var first: bool = _one_hit == null
	_slots = slots.duplicate()
	if first:
		_one_hit = SuddenDeathScript.new()
		_one_hit.announce_start = false
		add_child(_one_hit)
		_one_hit.setup(round_manager)
	_one_hit.start_round(_slots)
	_watch_eliminations()
	if first and announce_start:
		callout.emit(&"announce_sudden_death")

func end_round() -> void:
	_unwatch_eliminations()
	if _one_hit != null and is_instance_valid(_one_hit):
		_one_hit.end_round()
		_one_hit.queue_free()
	_one_hit = null
	_stop_rain()
	_rain_on = false
	_slots.clear()
	elapsed = 0.0
	drawn = false

func connected_count() -> int:
	return _one_hit.connected_count() if _one_hit != null else 0

## Whether the rocks are falling.
func rain_on() -> bool:
	return _rain_on

func _physics_process(delta: float) -> void:
	if _one_hit == null or drawn:
		return
	elapsed += delta
	if elapsed >= OVERTIME_BACKSTOP_SEC and _backstop_applies():
		_end_in_draw()
	elif elapsed >= RAIN_START_SEC:
		_tick_rain(delta)

# --- Rain ----------------------------------------------------------------------

## Seconds between rocks `at` seconds into the tiebreaker: the start gap,
## shrunk by `RAIN_RAMP_FACTOR` every `RAIN_RAMP_STEP_SEC`.
func rain_interval(at: float) -> float:
	var steps: int = maxi(int(floor((at - RAIN_START_SEC) / RAIN_RAMP_STEP_SEC)), 0)
	return maxf(RAIN_START_INTERVAL_SEC * pow(RAIN_RAMP_FACTOR, steps), RAIN_MIN_INTERVAL_SEC)

## Rocks still in the air or warning.
func live_rock_count() -> int:
	var live: Array = []
	for rock: Variant in _rocks:
		if is_instance_valid(rock) and not (rock as Node).is_queued_for_deletion():
			live.append(rock)
	_rocks = live
	return _rocks.size()

func _tick_rain(delta: float) -> void:
	if not _rain_on:
		_rain_on = true
		_rain_timer = 0.0
		callout.emit(&"announce_sudden_death")
	_rain_timer -= delta
	if _rain_timer <= 0.0:
		_drop_rock()
		_rain_timer += rain_interval(elapsed)

func _drop_rock() -> void:
	if _rain_rng == null:
		_rain_rng = round_manager.match_rng("sudden_death_rain") if round_manager.has_method("match_rng") \
			else RandomNumberGenerator.new()
	var view := Rect2(-800.0, -450.0, 1600.0, 900.0)
	var stage: Variant = round_manager.get("_current_stage")
	if stage != null and is_instance_valid(stage) and (stage as Object).has_method("get_view_rect"):
		view = stage.get_view_rect()
	else:
		stage = null
	var rock: Node2D = FallingRockScene.instantiate()
	rock.set("auto_drop", false)
	rock.set("one_shot", true)
	NetSyncScript.mark_prop(rock, NetSyncScript.PROP_ROCK) # drawn on Online clients too (#976)
	add_child(rock)
	rock.global_position = rain_start(view, stage, float(rock.get("rock_radius")))
	if rock.drop_now():
		rocks_dropped += 1
		live_rock_count()
		_rocks.append(rock)
	else:
		rock.queue_free()

## Where the next rock starts: a random column across `view`, above the top of
## the view, or, on a stage closed by a ceiling, just under the ceiling so the
## rock can reach the players (#1364).
func rain_start(view: Rect2, stage: Variant, radius: float) -> Vector2:
	var margin: float = minf(RAIN_SIDE_MARGIN, view.size.x * 0.25)
	var left: float = view.position.x + margin
	var right: float = view.end.x - margin
	var top: float = view.position.y - RAIN_TOP_MARGIN
	var x: float = _rain_rng.randf_range(left, right)
	if stage == null or not _find_ceiling(view, stage, left, right, top).is_valid():
		return Vector2(x, top)
	for attempt in CEILING_TRIES:
		if attempt > 0:
			x = _rain_rng.randf_range(left, right)
		var under: float = _room_under_ceiling(x, top, view.end.y, radius)
		if not is_nan(under):
			return Vector2(x, under)
	return Vector2(x, top)

## The RID of the ceiling closing `stage`, or an empty RID. Found once per stage:
## a ceiling is fixed terrain.
func _find_ceiling(view: Rect2, stage: Variant, left: float, right: float, top: float) -> RID:
	var id: int = (stage as Object).get_instance_id()
	if id == _ceiling_stage_id:
		return _ceiling
	_ceiling_stage_id = id
	_ceiling = RID()
	var spawns: Array[Vector2] = []
	if (stage as Object).has_method("get_spawn_points"):
		spawns = stage.get_spawn_points()
	if spawns.is_empty():
		return _ceiling
	var found := RID()
	var inset: float = (right - left) * (1.0 - CEILING_SPAN) * 0.5
	for i in CEILING_SAMPLES:
		var x: float = lerpf(left + inset, right - inset, float(i) / float(CEILING_SAMPLES - 1))
		var hit: Dictionary = _first_solid(Vector2(x, top), Vector2(x, view.end.y))
		if hit.is_empty() or (found.is_valid() and hit["rid"] != found):
			return _ceiling
		found = hit["rid"]
	# Every spawn lies under it: looking down from the top of the view at a spawn,
	# the ceiling is the first thing in the way (a crossbar under it may be too).
	for spawn: Vector2 in spawns:
		var hit: Dictionary = _first_solid(Vector2(spawn.x, top), spawn)
		if hit.is_empty() or hit["rid"] != found:
			return _ceiling
	_ceiling = found
	return _ceiling

## The highest centre, under the first solid thing in column `x`, where a rock
## of `radius` overlaps no terrain (plus `CEILING_GAP`); NAN when the column has
## no such room within `CEILING_MAX_DEPTH` (a wall).
func _room_under_ceiling(x: float, top: float, bottom: float, radius: float) -> float:
	var hit: Dictionary = _first_solid(Vector2(x, top), Vector2(x, bottom))
	if hit.is_empty():
		return NAN
	var space: PhysicsDirectSpaceState2D = get_viewport().get_world_2d().direct_space_state
	var circle := CircleShape2D.new()
	circle.radius = radius + CEILING_GAP
	var query := PhysicsShapeQueryParameters2D.new()
	query.shape = circle
	query.collision_mask = _WORLD_LAYER
	var y: float = float(hit["position"].y)
	var deepest: float = y + CEILING_MAX_DEPTH
	while y <= deepest:
		query.transform = Transform2D(0.0, Vector2(x, y))
		if not _touches_terrain(space.intersect_shape(query, 8)):
			return y
		y += CEILING_STEP
	return NAN

func _touches_terrain(hits: Array[Dictionary]) -> bool:
	for hit: Dictionary in hits:
		var body: Object = hit.get("collider")
		if body != null and not (body is Node and (body as Node).is_in_group(_PLAYERS_GROUP)):
			return true
	return false

## The first terrain a ray from `from` to `to` meets, stepping past players (they
## share terrain's layer), as `FallingRock._find_landing` does. Empty: none.
func _first_solid(from: Vector2, to: Vector2) -> Dictionary:
	var space: PhysicsDirectSpaceState2D = get_viewport().get_world_2d().direct_space_state
	var exclude: Array[RID] = []
	for _attempt in 8:
		var hit: Dictionary = space.intersect_ray(PhysicsRayQueryParameters2D.create(from, to, _WORLD_LAYER, exclude))
		if hit.is_empty():
			return {}
		var body: Object = hit.get("collider")
		if body is Node and (body as Node).is_in_group(_PLAYERS_GROUP):
			exclude.append(hit["rid"])
			continue
		return hit
	return {}

## Stops the rain and clears every rock still out (round end, a draw).
func _stop_rain() -> void:
	for rock: Variant in _rocks:
		if is_instance_valid(rock):
			if (rock as Node).get_parent() == self:
				remove_child(rock)
			(rock as Node).queue_free()
	_rocks.clear()
	_rain_on = false
	_rain_timer = 0.0
	rocks_dropped = 0

# --- The backstop --------------------------------------------------------------

## Whether the 60 s draw applies. Capture the Flag and Soccer overtimes have none
## (#1365): their whole match is the round, so a draw would restart it at 0-0.
## They go on until the objective or a wipe-out decides them, under the rain.
func _backstop_applies() -> bool:
	var mode: Variant = round_manager.get("_game_mode_node")
	if mode != null and is_instance_valid(mode) and (mode as Object).has_method("overtime_never_draws"):
		return not bool(mode.overtime_never_draws())
	return true

## Still tied at the backstop: everyone standing leaves the round without being
## eliminated (no KO is counted), so the round ends with nobody to score.
func _end_in_draw() -> void:
	drawn = true
	_stop_rain()
	for slot: int in _slots:
		var player: Variant = round_manager._players[slot]
		if player != null and is_instance_valid(player):
			player.leave_round()
	var mode: Variant = round_manager.get("_game_mode_node")
	if mode != null and is_instance_valid(mode) and (mode as Object).has_method("tiebreak_drawn"):
		mode.tiebreak_drawn(_slots)
	round_manager.set("_survivor_slot", -1)
	round_manager.set("_survivor_team", -1)
	callout.emit(&"announce_draw")

# --- Shots ---------------------------------------------------------------------

func _watch_eliminations() -> void:
	_unwatch_eliminations()
	for slot: int in _slots:
		var player: Variant = round_manager._players[slot]
		if player == null or not is_instance_valid(player) or not player.has_signal("eliminated"):
			continue
		var handler: Callable = _clear_shots_if_decided
		_handlers[slot] = [player, handler]
		player.eliminated.connect(handler)

func _unwatch_eliminations() -> void:
	for slot: int in _handlers.keys():
		var player: Variant = _handlers[slot][0]
		var handler: Callable = _handlers[slot][1]
		if player != null and is_instance_valid(player) and player.eliminated.is_connected(handler):
			player.eliminated.disconnect(handler)
	_handlers.clear()

## Once at most one of the tied is standing, no bullet still in flight may kill
## them on a later tick than the shooter's own KO, which the same-tick double-KO
## rule would miss and leave the round winnerless (#611).
func _clear_shots_if_decided() -> void:
	var standing: int = 0
	for slot: int in _slots:
		var player: Variant = round_manager._players[slot]
		if player != null and is_instance_valid(player) and bool(player.get("alive")):
			standing += 1
	if standing > 1:
		return
	for shot: Node in get_tree().get_nodes_in_group(&"projectiles"):
		shot.queue_free()
