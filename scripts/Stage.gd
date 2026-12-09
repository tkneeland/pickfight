extends Node2D

## A rotating arena layout (ADR-0008). `RoundManager` instances one of these
## per round and reads spawn points off it rather than owning its own export.
## Preloaded by path everywhere it's used -- see CLAUDE.md's `class_name` rule.

const StageBackgroundType := preload("res://scripts/StageBackground.gd")
const PaletteScript := preload("res://scripts/Palette.gd")
const NightLightingType := preload("res://scripts/NightLighting.gd")
const TeamBadgeScript := preload("res://scripts/TeamBadge.gd")
const PlatformRimScript := preload("res://scripts/PlatformRim.gd")
## Soccer goals and Capture the Flag bases carry their team's letter (#752).
const ZONE_BADGE_PX: float = 56.0

## This stage's index in the rotation, set by RoundManager before the stage
## enters the tree; it picks the palette mood (#255). -1 means Daylight.
var stage_index: int = -1
## The palette mood applied in `_ready()`.
var mood: Dictionary = {}

## The stage's backdrop (issue #117): a gradient sky and parallax
## silhouettes, built by `StageBackground.gd` when the stage enters the tree
## and drawn behind everything. Kept dark and muted -- below the grey of stage
## geometry -- so players, heads and platforms stay the brightest things on
## screen. The defaults are a dim dusk; each stage sets its own.
@export_group("Background")
@export var background_sky_top: Color = Color(0.1, 0.12, 0.2)
@export var background_sky_bottom: Color = Color(0.2, 0.22, 0.28)
## What the nearest silhouette layer is tinted towards; further layers sit
## closer to the sky.
@export var background_silhouette: Color = Color(0.12, 0.13, 0.18)
## Layer kinds, far to near: "clouds", "mountains", "hills", "rocks", "city".
@export var background_layers: PackedStringArray = ["clouds", "mountains", "hills"]
## Seeds the silhouettes' shapes; 0 derives one from the stage's name, so
## each stage's skyline is its own but the same every round.
@export var background_seed: int = 0
@export_group("")

const BACKGROUND_NODE_NAME: String = "Background"

## What the Main camera shows of a normal stage (issue #144): the project's
## 1600x900 viewport at zoom 1, centred on the stage's origin.
const DEFAULT_VIEW_SIZE: Vector2 = Vector2(1600.0, 900.0)

## How much of the world the camera must show for this stage, centred on its
## origin (issue #144). The default is the normal view; a large stage built
## for five to eight players declares a bigger one, and RoundManager zooms the
## Main camera out until all of it fits. Keep it 16:9 like the screen, or the
## camera shows extra on the other axis (see `get_view_rect()`). A stage whose
## view is bigger than the default on either axis is a large stage, which the
## rotation only offers to rounds of `RoundManager.large_stage_min_players`
## or more.
@export var view_size: Vector2 = DEFAULT_VIEW_SIZE

## Optional per-stage adjustment of the pickup pool (#310): weapon file stem
## (for example "umbrella") -> copies in the pickup bag. The base rate is 2 and
## a theme match adds 4; any listed weapon is set to the given count (at least
## 1, so it can still appear). Empty means just the derived theme.
@export var weapon_weight_overrides: Dictionary = {}

## Optional per-stage weight in the stage rotation (#373): `GameModes` id ->
## weight. A mode not listed takes the "_other" entry, or 1.0 without one. The
## rotation deals a stage `round(weight)` copies in each bag while that mode is
## playing, so 4.0 makes it about four times as likely; a weight w below 1
## puts it in a bag with probability w, so 0.3 is rare. Read off the packed
## scene by `mode_weight_of()`.
@export var mode_weights: Dictionary = {}
## Whether this is a no-frills competitive stage (#376): symmetrical, no
## hazards, no moving parts. The Stock stage picker (#375) lists these first.
@export var competitive: bool = false

## King of the Hill (#377): whether the hill hops between this stage's
## `get_hill_spots()` every ~30 s (with a warning) instead of staying on the
## first. Stages without hill spots leave the hill at the spawns' centre.
@export var hill_moves: bool = false

## Night variant (#332): set before the stage enters the tree. The stage then
## uses the Night palette mood and adds a `NightLighting` child. Visual only.
var night: bool = false
## The [fighters, pickups] groups the night lighting glows on; the Online
## joiner (#976) sets its puppets' groups before the stage enters the tree.
var night_light_groups: PackedStringArray = PackedStringArray(["players", "pickups"])

func _ready() -> void:
	_mark_team_zones()
	if get_node_or_null(BACKGROUND_NODE_NAME) != null:
		return
	var background: Node2D = StageBackgroundType.new()
	background.name = BACKGROUND_NODE_NAME
	var seed_value: int = background_seed if background_seed != 0 else hash(String(name))
	mood = PaletteScript.NIGHT if night else PaletteScript.mood_for_stage(stage_index)
	background.configure(mood["sky_top"], mood["sky_bottom"], background_silhouette,
		background_layers, seed_value, get_view_rect().size)
	background.far_hill = mood["far"]
	background.mid_hill = mood["mid"]
	background.use_hill_colours = true
	background.configure_dressing(mood, stage_index)
	add_child(background)
	# First in tree order as well as lowest in z, belt and braces.
	move_child(background, 0)
	_tint_bodies(self)
	var kill_zone: Node = get_node_or_null("KillZone")
	if kill_zone != null and kill_zone.has_method("set_kill_color"):
		kill_zone.set_kill_color(mood["kill"])
	if night:
		var lighting: Node2D = NightLightingType.new()
		if night_light_groups.size() == 2:
			lighting.player_group = StringName(night_light_groups[0])
			lighting.pickup_group = StringName(night_light_groups[1])
		add_child(lighting)
		var lamp_points: Array[Vector2] = []
		for spawn in get_spawn_points():
			lamp_points.append(spawn + Vector2(0.0, -220.0))
		lighting.setup(lamp_points)

## A team badge (the letter in ink on the team's colour) centred on each Soccer goal and each Capture the
## Flag base this stage has, so the sides are told apart by more than colour (#752).
func _mark_team_zones() -> void:
	var zones: Array = []
	if has_goals():
		for team: int in [0, 1]:
			zones.append(["GoalBadge%d" % team, team, get_goal_rect(team)])
	if has_bases():
		for team: int in [0, 1]:
			zones.append(["BaseBadge%d" % team, team, get_base_rect(team)])
	for zone: Array in zones:
		if get_node_or_null(str(zone[0])) != null:
			continue
		var badge: Control = TeamBadgeScript.new(int(zone[1]), ZONE_BADGE_PX)
		badge.name = str(zone[0])
		badge.z_index = 5
		badge.position = to_local((zone[2] as Rect2).get_center()) - Vector2(ZONE_BADGE_PX, ZONE_BADGE_PX) * 0.5
		add_child(badge)

## Recolours every static platform or stage-body visual: the Polygon2Ds under
## a plain StaticBody2D (no script, so breakables, ledges and pads keep their
## own colours) take the mood's platform colour, and so does every part with a
## `set_platform_color()` -- `scenes/parts/Platform.tscn`, the plain platform
## most stages are built from, among them. A mood with a `platform_rim` (Night,
## #1366; Dusk, #1367) also outlines each of them in it.
func _tint_bodies(node: Node) -> void:
	for child in node.get_children():
		if child.has_method("set_platform_color"):
			child.set_platform_color(mood["platform"])
			if mood.has("platform_rim") and child.has_method("set_platform_rim"):
				child.set_platform_rim(mood["platform_rim"])
		if child.has_method("set_hazard_color"):
			child.set_hazard_color(mood["kill"])
		if child is Polygon2D and node.get_class() == "StaticBody2D" and node.get_script() == null:
			(child as Polygon2D).color = mood["platform"]
			if mood.has("platform_rim"):
				PlatformRimScript.outline(child as Polygon2D, mood["platform_rim"])
		_tint_bodies(child)

## The camera zoom that fits `view` inside the default view: 1 for a normal
## stage, under 1 for a large one. Uniform, so nothing is stretched.
static func zoom_for_view(view: Vector2) -> float:
	if view.x <= 0.0 or view.y <= 0.0:
		return 1.0
	return minf(DEFAULT_VIEW_SIZE.x / view.x, DEFAULT_VIEW_SIZE.y / view.y)

## What the Main camera actually shows of this stage, in world coordinates:
## `view_size` centred on the stage's origin, widened on one axis to the
## screen's 16:9 when the declared size is another shape. The spawn, terrain
## and background checks all measure against this.
func get_view_rect() -> Rect2:
	var shown: Vector2 = DEFAULT_VIEW_SIZE / zoom_for_view(view_size)
	var origin: Vector2 = global_position if is_inside_tree() else position
	return Rect2(origin - shown * 0.5, shown)

## Whether this stage is bigger than the normal view (issue #144).
func is_large() -> bool:
	return is_large_view(view_size)

static func is_large_view(view: Vector2) -> bool:
	return view.x > DEFAULT_VIEW_SIZE.x or view.y > DEFAULT_VIEW_SIZE.y

## A stage scene's `view_size`, read off its packed root without instancing
## it, so the rotation can skip a large stage it is not going to play. A
## scene that never sets it (every normal stage) has the default.
static func view_size_of(scene: PackedScene) -> Vector2:
	return _root_prop(scene, &"view_size", DEFAULT_VIEW_SIZE)

## Issue #1201: a small stage is only offered to a round of
## `StageRotation.small_stage_max_players` or fewer. Nobody keeps a list: a stage
## is small when its spawn footprint (the spawn markers' bounding box, width plus
## height) is at most this many pixels. 1200 is the footprint of the 16th
## smallest of the 47 stages (ties included), so it marks the smallest third.
## A stage that sets a large `view_size` is never small. Retune it when the
## stage set grows enough that the small share leaves 25-40% (a scenario checks).
const SMALL_STAGE_MAX_FOOTPRINT: float = 1200.0

## A stage scene's spawn footprint, read off its packed children like
## `view_size_of()` (no instancing): the bounding box of its `Spawn*` markers,
## width plus height. 0 for a scene with no spawns.
static func spawn_footprint_of(scene: PackedScene) -> float:
	if scene == null:
		return 0.0
	var state: SceneState = scene.get_state()
	var low := Vector2(INF, INF)
	var high := Vector2(-INF, -INF)
	for n in state.get_node_count():
		if state.get_node_type(n) != &"Marker2D" or str(state.get_node_path(n)).count("/") != 1:
			continue
		if not str(state.get_node_name(n)).begins_with("Spawn"):
			continue
		var at := Vector2.ZERO
		for p in state.get_node_property_count(n):
			if state.get_node_property_name(n, p) == &"position":
				at = state.get_node_property_value(n, p)
		low = low.min(at)
		high = high.max(at)
	if low.x == INF:
		return 0.0
	var span: Vector2 = high - low
	return span.x + span.y

## Whether a stage scene is small (#1201): a footprint at or under
## `SMALL_STAGE_MAX_FOOTPRINT` and a normal-sized view.
static func is_small_scene(scene: PackedScene) -> bool:
	return not is_large_view(view_size_of(scene)) and spawn_footprint_of(scene) <= SMALL_STAGE_MAX_FOOTPRINT

## Property `prop` as a stage scene's packed root sets it, read without
## instancing the scene, or `fallback` where it is not set (or no scene).
static func _root_prop(scene: PackedScene, prop: StringName, fallback: Variant) -> Variant:
	if scene == null:
		return fallback
	var state: SceneState = scene.get_state()
	if state.get_node_count() == 0:
		return fallback
	for p in state.get_node_property_count(0):
		if state.get_node_property_name(0, p) == prop:
			return state.get_node_property_value(0, p)
	return fallback

## A stage scene's rotation weight for `mode_id` (#373), read off its packed
## root like `view_size_of()`; 1.0 when the scene lists none for that mode.
static func mode_weight_of(scene: PackedScene, mode_id: String) -> float:
	var weights: Variant = _root_prop(scene, &"mode_weights", null)
	if weights == null:
		return 1.0
	return float((weights as Dictionary).get(mode_id, (weights as Dictionary).get("_other", 1.0)))
## Whether a stage scene's `mode_weights` name `mode_id` itself (not only
## through "_other"): a stage built for that mode.
static func names_mode(scene: PackedScene, mode_id: String) -> bool:
	var weights: Variant = _root_prop(scene, &"mode_weights", null)
	return weights != null and (weights as Dictionary).has(mode_id)
## Whether a stage scene is flagged `competitive` (issue #375), read off its
## packed root like `view_size_of`. Defaults to false: no stage sets it yet.
static func competitive_of(scene: PackedScene) -> bool:
	return bool(_root_prop(scene, &"competitive", false))

## The backdrop built in `_ready()`, or null outside the tree.
func get_background() -> Node2D:
	return get_node_or_null(BACKGROUND_NODE_NAME) as Node2D

## Spawn points declared as `Marker2D` children named `Spawn0`, `Spawn1`, ...
## Sorted by name, regardless of the order children were added in the editor
## -- naturally, so `Spawn10` lands after `Spawn9` rather than after `Spawn1`.
## RoundManager hands them out in roster order (#163): the round's first
## player gets `Spawn0`, its second `Spawn1`, whatever their slot numbers, so
## a stage that pairs its spawns left/right splits any two players.
##
## World positions, so a stage root placed anywhere other than the origin
## still spawns players on its own geometry. `RoundManager` reads these after
## adding the stage to the tree; outside the tree each marker's local
## position is the best answer there is.
func get_spawn_points() -> Array[Vector2]:
	return _marker_points("Spawn")

## Where the King of the Hill hill may sit (#377): `Marker2D` children named
## `HillSpot0`, `HillSpot1`, ... The first is where it starts. A stage may
## declare none, and the hill then sits at the centre of the spawns.
func get_hill_spots() -> Array[Vector2]:
	return _marker_points("HillSpot")

## Where pickups may appear (issue #14, ADR-0009): `Marker2D` children named
## `PickupSpawn0`, `PickupSpawn1`, ..., collected the same way as player
## spawns. A stage may declare none; `RoundManager` then falls back to a point
## above the stage's centre, so a stage author is never forced to add them.
func get_pickup_spawn_points() -> Array[Vector2]:
	return _marker_points("PickupSpawn")

## Soccer (#402): the world-space rectangle of the goal `team` defends (team 0
## `Goal0`, team 1 `Goal1`): an `Area2D` with a rectangle `CollisionShape2D`.
## An empty Rect2 for a stage with no such goal.
func get_goal_rect(team: int) -> Rect2:
	return _zone_rect("Goal%d" % team)

## The world-space rectangle of the child zone `zone_name` (an `Area2D` with a
## rectangle `CollisionShape2D`), or an empty Rect2 without one.
func _zone_rect(zone_name: String) -> Rect2:
	var zone: Node2D = get_node_or_null(zone_name) as Node2D
	if zone == null:
		return Rect2()
	for child in zone.get_children():
		if child is CollisionShape2D and (child as CollisionShape2D).shape is RectangleShape2D:
			var size: Vector2 = ((child as CollisionShape2D).shape as RectangleShape2D).size
			var centre: Vector2 = (child as CollisionShape2D).global_position if child.is_inside_tree() else zone.position + (child as CollisionShape2D).position
			return Rect2(centre - size * 0.5, size)
	return Rect2()

## Whether this stage has a goal at each end (Soccer, #402).
func has_goals() -> bool:
	return get_goal_rect(0).size != Vector2.ZERO and get_goal_rect(1).size != Vector2.ZERO

## Where Soccer's ball kicks off (#402): a `BallSpawn` marker, else the
## stage's origin.
func get_ball_spawn() -> Vector2:
	return _marker_or_origin("BallSpawn")

## Where the child marker `marker_name` sits (world space once in the tree),
## else the stage's own origin.
func _marker_or_origin(marker_name: String) -> Vector2:
	var marker: Node2D = get_node_or_null(marker_name) as Node2D
	if marker == null:
		return global_position if is_inside_tree() else position
	return marker.global_position if marker.is_inside_tree() else marker.position

## Capture the Flag (#403): where `team`'s flag sits at home, a `Flag0` /
## `Flag1` marker; the stage's origin without one.
func get_flag_home(team: int) -> Vector2:
	return _marker_or_origin("Flag%d" % team)

## The world-space rectangle of `team`'s base (`Base0` / `Base1`, an `Area2D`
## with a rectangle `CollisionShape2D`), where a carrier of the enemy flag
## captures. An empty Rect2 for a stage with no such base.
func get_base_rect(team: int) -> Rect2:
	return _zone_rect("Base%d" % team)

## Whether this stage has a flag and a base for each team (#403).
func has_bases() -> bool:
	return get_base_rect(0).size != Vector2.ZERO and get_base_rect(1).size != Vector2.ZERO \
			and get_node_or_null("Flag0") != null and get_node_or_null("Flag1") != null

func _marker_points(prefix: String) -> Array[Vector2]:
	var markers: Array[Marker2D] = []
	for child in get_children():
		if child is Marker2D and child.name.begins_with(prefix):
			markers.append(child)
	markers.sort_custom(func(a: Marker2D, b: Marker2D) -> bool:
		return String(a.name).naturalnocasecmp_to(String(b.name)) < 0)

	var points: Array[Vector2] = []
	for marker in markers:
		points.append(marker.global_position if marker.is_inside_tree() else marker.position)
	return points
