extends Node

## Soccer (issue #402): a Teams-only mode. One physics ball sits at the centre
## of a pitch with a goal at each end, one per team; players bat it with their
## weapon heads and bodies. The first team to `goals_to_win` goals takes the
## match (#646: the goals are the match target, no rounds on top). After a goal
## there is a short pause with a "GOAL!" callout, then play moves to another
## pitch that is switched on and the ball and the players go to their kick-off
## places.
##
## Team 0 (Red) defends `Goal0`, team 1 (Blue) defends `Goal1`: a ball in a
## team's goal is a point for the other team. A knocked-out player comes back
## after `RESPAWN_SEC` (4 s, the team that got the KO has the edge) through the same respawn Stock uses (`Respawn.gd`), so
## nobody sits out; they still count as standing (`is_pending`) so the round
## goes on.
##
## A match clock (#1012) of `TIME_LIMIT_SEC` (5 minutes) runs while the ball is
## in play and stops during the goal pause and the kick-off. When it runs out
## the team with more goals wins; a level score plays the shared Sudden Death
## tiebreaker (`Tiebreaker.gd`, #554/#556) in place, announced "Overtime!", as
## Stock's time-limit tie does (`RoundManager.begin_overtime`). In overtime the
## ball stays in play from a centre kick-off and the first goal wins; KOs are
## final, so wiping out the other team wins too; there is no 60 s draw (#1365,
## replacing #1012's "no golden goal").
##
## Like every mode it never touches `RoundManager._scores`: the round ends by
## eliminating the losing team, and the normal last-team-standing rule scores
## it. Preloaded by path, never referenced by `class_name` (CLAUDE.md).

const RespawnScript := preload("res://scripts/Respawn.gd")
const SoccerBallScript := preload("res://scripts/SoccerBall.gd")
const ModeKitScript := preload("res://scripts/ModeKit.gd")
const UiThemeScript := preload("res://scripts/UiTheme.gd")
const HostSettingsScript := preload("res://scripts/HostSettings.gd")
const NetSyncScript := preload("res://scripts/NetSync.gd")

## An announcer line for the mode (#370); the Announcer listens for it.
signal callout(sound: StringName)
## A goal was scored by `team`; `scorer` is the player slot credited, or -1.
signal goal_scored(team: int, scorer: int)

## The ball took a hard strike or bounce at `point`; `strength` is 0..1 by how
## hard. `SfxHooks.gd` plays `ball_thump` from it (#899).
signal ball_thump(point: Vector2, strength: float)

## A sudden velocity change over this many px/s in one tick is an impact (a
## strike or a bounce); gravity and rolling change it far less.
const THUMP_MIN_DELTA_V: float = 260.0
## The velocity change that sounds at full strength.
const THUMP_FULL_DELTA_V: float = 1400.0
## At most one thump per this many seconds.
const THUMP_GAP_SEC: float = 0.15

## How long a knocked-out player waits before coming back (#648). Longer than
## Stock's 1.5 s (Capture the Flag waits 4 s too); tune it here.
const RESPAWN_SEC: float = 4.0
const BALL_RADIUS: float = 28.0
## How close a player's body or weapon head must be to the ball to count as
## the last one to touch it.
const TOUCH_RADIUS: float = 80.0
const BALL_MAX_SPEED: float = 2400.0
## The ball's mass and how hard gravity pulls it (#674: down from 0.35 and 1.0,
## so it gets launched upward and stays up more easily).
const BALL_MASS: float = 0.2
const BALL_GRAVITY_SCALE: float = 0.75
## How far outside the stage's view the ball may be before it is put back.
const OUT_OF_PLAY_MARGIN: float = 200.0
## A ball slower than this (px/s) with no fighter near it counts as stuck (#988).
const STUCK_SPEED: float = 20.0
## How long it must stay stuck before it goes back to the centre.
const STUCK_SEC: float = 8.0
## No fighter body or weapon head within this many px of the ball.
const STUCK_REACH: float = 80.0

## The match clock's length (#1012), seconds of play.
const TIME_LIMIT_SEC: float = 300.0

var goals_to_win: int = 3
## Seconds of play left; a scenario sets it to drive the clock (#1012).
var time_left: float = TIME_LIMIT_SEC
## True once a level score at time went to Sudden Death: no ball, no goals, no
## respawns, the next KO decides the round.
var overtime: bool = false
## Seconds between a goal and the kick-off.
var goal_pause_sec: float = 1.5
var respawn_sec: float = RESPAWN_SEC

var round_manager: Node
## team -> goals this round.
var scores: Dictionary = {0: 0, 1: 0}
## slot -> goals that player scored this round.
var scorers: Dictionary = {}
## The ball, a RigidBody2D built per round.
var ball: RigidBody2D
var _watched: Dictionary = {}
var _handlers: Dictionary = {}
var _respawner: RefCounted
var _active: bool = false
var _finished: bool = false
var _pause_left: float = 0.0
var _last_touch: int = -1
var _prev_velocity: Vector2 = Vector2.ZERO
var _thump_cool: float = 0.0
var _stuck_sec: float = 0.0
var _hud: CanvasLayer
var _score_label: Label
var _clock_label: Label
var _goal_label: Label
## The scorer's name under GOAL! (#1070); blank for an own goal.
var _goal_name_label: Label
var _goal_scorer: int = -1
## The stage geometry `_refresh_geometry()` read last, and from which stage.
var _geometry_key: Array = [-1]
var _goal_rects: Array[Rect2] = [Rect2(), Rect2()]
var _has_play_rect: bool = false
## The stage's view grown by `OUT_OF_PLAY_MARGIN`.
var _play_rect: Rect2 = Rect2()

func setup(manager: Node) -> void:
	round_manager = manager

func start_round(slots: Array[int]) -> void:
	end_round()
	if round_manager == null:
		return
	goals_to_win = int(HostSettingsScript.shared().soccer_goals)
	scores = {0: 0, 1: 0}
	scorers.clear()
	_finished = false
	_pause_left = 0.0
	time_left = TIME_LIMIT_SEC
	overtime = false
	_stuck_sec = 0.0
	_last_touch = -1
	_geometry_key = [-1]
	_respawner = RespawnScript.new(round_manager, _watched, respawn_sec)
	_respawner.team_of = team_of
	_respawner.centre_x = func() -> float: return _ball_spawn().x
	_respawner.avoid_rects = func() -> Array: return [_goal_rect(0), _goal_rect(1)]
	ModeKitScript.watch(round_manager, slots, &"eliminated", func(slot: int) -> Callable: return _on_eliminated.bind(slot),
			_watched, _handlers)
	_build_ball()
	_build_hud()
	_active = true
	_place_ball()
	_place_players()
	_update_hud()
	callout.emit(&"announce_soccer")

func end_round() -> void:
	_active = false
	ModeKitScript.unwatch(_watched, _handlers, &"eliminated")
	_stuck_sec = 0.0
	if _respawner != null:
		_respawner.clear()
	if ball != null and is_instance_valid(ball):
		ball.queue_free()
	ball = null
	if _hud != null and is_instance_valid(_hud):
		_hud.queue_free()
	_hud = null
	_score_label = null
	_clock_label = null
	_goal_label = null
	_goal_name_label = null

## Hands this round's goals to the match stats (issue #355).
func report_stats(stats: RefCounted) -> void:
	for slot: int in scorers:
		stats.record_goals(slot, int(scorers[slot]))

func connected_count() -> int:
	return _handlers.size()

## Whether `slot` was knocked out and is waiting to come back; the round
## manager counts such a player as still standing (as in Stock).
func is_pending(slot: int) -> bool:
	return ModeKitScript.is_pending(_respawner, slot)

## The host kicked `slot` (#593, as Stock #521): it does not come back, and a
## pending respawn must not keep it standing while the other team is handed the round.
func cancel_respawn(slot: int) -> void:
	ModeKitScript.cancel_respawn(_respawner, slot)

## `slot`'s team: its Teams team, or by slot parity outside a Teams match (a
## scenario seam).
func team_of(slot: int) -> int:
	return ModeKitScript.team_of(round_manager, slot)

## Where `team` scores: the centre of the goal the other team defends, or the
## stage's far end. Used by the bots.
func attack_point(team: int) -> Vector2:
	var rect: Rect2 = _goal_rect(1 - team)
	return rect.get_center() if rect.size != Vector2.ZERO else Vector2.ZERO

## The centre of the goal `team` defends.
func defend_point(team: int) -> Vector2:
	var rect: Rect2 = _goal_rect(team)
	return rect.get_center() if rect.size != Vector2.ZERO else Vector2.ZERO

func _stage() -> Node:
	return ModeKitScript.stage(round_manager)

func _goal_rect(team: int) -> Rect2:
	_refresh_geometry()
	return _goal_rects[team]

## Reads the stage's goals and its out-of-play bounds again when the stage is
## not the one they were read from (a new round, or the next pitch after a
## goal), rather than every tick.
func _refresh_geometry() -> void:
	var stage: Node = _stage()
	var key: Array = ModeKitScript.stage_key(stage)
	if key == _geometry_key:
		return
	_geometry_key = key
	for team: int in [0, 1]:
		_goal_rects[team] = stage.get_goal_rect(team) if stage != null and stage.has_method("get_goal_rect") else Rect2()
	_has_play_rect = stage != null and stage.has_method("get_view_rect")
	_play_rect = stage.get_view_rect().grow(OUT_OF_PLAY_MARGIN) if _has_play_rect else Rect2()

func _ball_spawn() -> Vector2:
	var stage: Node = _stage()
	if stage != null and stage.has_method("get_ball_spawn"):
		return stage.get_ball_spawn()
	return Vector2.ZERO

# --- The ball ------------------------------------------------------------------

func _build_ball() -> void:
	# Its own script sweeps each step against terrain, so a strike made inside the
	# solve cannot carry it through the floor, roof or walls (#1368).
	var swept: RigidBody2D = SoccerBallScript.new()
	swept.set("radius", BALL_RADIUS)
	ball = swept
	ball.name = "SoccerBall"
	ball.add_to_group("soccer_ball")
	# On the world and head layers, so bodies and weapon heads both strike it.
	ball.collision_layer = 3
	ball.collision_mask = 3
	ball.continuous_cd = RigidBody2D.CCD_MODE_CAST_RAY
	# Light and floaty so a strike lifts it into the air (#649, #674).
	ball.mass = BALL_MASS
	ball.gravity_scale = BALL_GRAVITY_SCALE
	ball.linear_damp = 0.1
	ball.angular_damp = 0.6
	var material := PhysicsMaterial.new()
	material.bounce = 0.6
	material.friction = 0.5
	ball.physics_material_override = material
	var shape := CollisionShape2D.new()
	var circle := CircleShape2D.new()
	circle.radius = BALL_RADIUS
	shape.shape = circle
	ball.add_child(shape)
	build_ball_visuals(ball)
	ball.z_index = 5
	NetSyncScript.mark_prop(ball, NetSyncScript.PROP_SOCCER_BALL) # drawn on Online clients too (#976)
	add_child(ball)

## Issue #976: the ball's drawing (a white disc with a dark seam), added to
## `node`. Shared with the Online client (NetSync.gd) so both draw the same ball.
static func build_ball_visuals(node: Node2D) -> void:
	var disc := Polygon2D.new()
	var points := PackedVector2Array()
	for i in 24:
		points.append(Vector2.RIGHT.rotated(TAU * float(i) / 24.0) * BALL_RADIUS)
	disc.polygon = points
	disc.color = Color(0.96, 0.96, 0.92)
	node.add_child(disc)
	var seam := Polygon2D.new()
	seam.polygon = PackedVector2Array([Vector2(-10, -4), Vector2(10, -4), Vector2(14, 8), Vector2(0, 16), Vector2(-14, 8)])
	seam.color = Color(0.15, 0.15, 0.18)
	node.add_child(seam)

func _place_ball() -> void:
	if ball == null:
		return
	ball.freeze = false
	if ball.has_method("forget_previous_position"):
		ball.forget_previous_position() # a placement, not motion: never swept (#1368)
	ball.global_position = _ball_spawn()
	PhysicsServer2D.body_set_state(ball.get_rid(), PhysicsServer2D.BODY_STATE_TRANSFORM, ball.global_transform)
	ball.linear_velocity = Vector2.ZERO
	ball.angular_velocity = 0.0
	ball.rotation = 0.0
	ball.reset_physics_interpolation()
	_prev_velocity = Vector2.ZERO
	_last_touch = -1

## Everyone back to their own half. A player who is down stays down: their
## respawn is already counting.
func _place_players() -> void:
	ModeKitScript.place_teams(round_manager, _watched, team_of, _ball_spawn().x, _in_a_goal)

## Whether `point` lies inside either goal (#648): no one is placed there.
func _in_a_goal(point: Vector2) -> bool:
	return _goal_rect(0).has_point(point) or _goal_rect(1).has_point(point)

# --- Play ----------------------------------------------------------------------

func _on_eliminated(slot: int) -> void:
	if not _active or _finished or overtime:
		return # in overtime a KO is final (#1012)
	_respawner.queue(slot)

func _physics_process(delta: float) -> void:
	if not _active:
		return
	_respawner.tick(delta)
	if _finished or ball == null:
		return
	if _pause_left > 0.0:
		_pause_left -= delta
		_prev_velocity = Vector2.ZERO
		if _pause_left <= 0.0:
			_kick_off()
		return
	if not overtime: # overtime has no clock (#1365)
		time_left = maxf(time_left - delta, 0.0)
		_update_hud()
		if time_left <= 0.0:
			_time_up()
			return
	if ball.linear_velocity.length() > BALL_MAX_SPEED:
		ball.linear_velocity = ball.linear_velocity.normalized() * BALL_MAX_SPEED
	_check_thump(delta)
	_track_touch()
	_check_goals()
	_check_out_of_play()
	_check_stuck(delta)

## The clock ran out (#1012): the team with more goals wins; level plays Sudden
## Death in place, among everyone still in the round, as Stock does.
func _time_up() -> void:
	if int(scores[0]) != int(scores[1]):
		ball.freeze = true
		_win(0 if int(scores[0]) > int(scores[1]) else 1, false)
		return
	var tied: Array[int] = []
	for slot: int in _watched.keys():
		var player: Node2D = _watched[slot]
		if is_instance_valid(player) and (bool(player.alive) or is_pending(slot)):
			tied.append(slot)
	tied.sort()
	begin_tiebreak(tied)
	round_manager.begin_overtime(tied)
	callout.emit(&"announce_overtime")

## The tiebreaker started among `slots` (here from the clock, or a double-KO
## replay run by `RoundManager`): everyone is back at once and no respawn timer
## outlives the whistle (#1106), as Capture the Flag does (#1013). The ball is
## kicked off from the centre and stays in play: the next goal wins (#1365).
func begin_tiebreak(slots: Array[int]) -> void:
	overtime = true
	_stuck_sec = 0.0
	_place_ball()
	for slot: int in slots:
		var player: Node2D = _watched.get(slot)
		if player != null and is_instance_valid(player) and not bool(player.alive) and _respawner.is_pending(slot):
			_respawner.respawn_now(slot)
		_respawner.cancel(slot)

## #988: a ball that stays nearly still with nobody in reach for `STUCK_SEC`
## goes back to the centre like a kick-off: no score change, no banner.
func _check_stuck(delta: float) -> void:
	if ball == null or ball.linear_velocity.length() >= STUCK_SPEED or _fighter_near_ball():
		_stuck_sec = 0.0
		return
	_stuck_sec += delta
	if _stuck_sec >= STUCK_SEC:
		_stuck_sec = 0.0
		_place_ball()

func _fighter_near_ball() -> bool:
	for slot: int in _watched.keys():
		var player: Node2D = _watched[slot]
		if not is_instance_valid(player) or not bool(player.alive):
			continue
		if ball.global_position.distance_to(player.global_position) <= STUCK_REACH:
			return true
		if player.has_method("weapon_head_position") and ball.global_position.distance_to(player.weapon_head_position()) <= STUCK_REACH:
			return true
	return false

## Emits `ball_thump` when the ball's velocity jumped this tick (a strike or a
## bounce), at most once per `THUMP_GAP_SEC`; a roll stays silent.
func _check_thump(delta: float) -> void:
	_thump_cool = maxf(0.0, _thump_cool - delta)
	var jump: float = (ball.linear_velocity - _prev_velocity).length()
	_prev_velocity = ball.linear_velocity
	if jump < THUMP_MIN_DELTA_V or _thump_cool > 0.0:
		return
	_thump_cool = THUMP_GAP_SEC
	ball_thump.emit(ball.global_position, clampf(jump / THUMP_FULL_DELTA_V, 0.1, 1.0))

func _track_touch() -> void:
	var nearest: float = TOUCH_RADIUS
	var toucher: int = -1
	for slot: int in _watched.keys():
		var player: Node2D = _watched[slot]
		if not is_instance_valid(player) or not bool(player.alive):
			continue
		var near: float = ball.global_position.distance_to(player.global_position)
		if player.has_method("weapon_head_position"):
			near = minf(near, ball.global_position.distance_to(player.weapon_head_position()))
		if near <= nearest:
			nearest = near
			toucher = slot
	if toucher != -1:
		_last_touch = toucher # the nearest player in reach, not the last listed

func _check_goals() -> void:
	for defender: int in [0, 1]:
		var rect: Rect2 = _goal_rect(defender)
		if rect.size != Vector2.ZERO and rect.has_point(ball.global_position):
			score_goal(1 - defender)
			return

## The ball strayed out of the pitch (a stage without a closed roof): back to
## the centre rather than lost.
func _check_out_of_play() -> void:
	_refresh_geometry()
	if not _has_play_rect:
		return
	if not _play_rect.has_point(ball.global_position):
		_place_ball()

## `team` scores. The player credited is the last of that team to have touched
## the ball (none for an own goal). Public so a scenario can drive it.
func score_goal(team: int) -> void:
	if not _active or _finished or _pause_left > 0.0:
		return
	scores[team] = int(scores[team]) + 1
	var scorer: int = _last_touch if _last_touch != -1 and team_of(_last_touch) == team else -1
	if scorer != -1:
		scorers[scorer] = int(scorers.get(scorer, 0)) + 1
	_goal_scorer = scorer
	goal_scored.emit(team, scorer)
	callout.emit(&"announce_goal")
	ball.freeze = true
	_stuck_sec = 0.0
	_update_hud()
	if int(scores[team]) >= goals_to_win or overtime:
		_win(team) # in overtime the first goal wins (#1365)
		return
	_pause_left = goal_pause_sec
	_show_goal(true)

## Whether the shared Sudden Death may end this overtime as a draw at its 60 s
## backstop: never (#1365). A draw would restart the one-round match at 0-0; it
## goes on until a goal or a wipe-out decides it, the rock rain escalating.
func overtime_never_draws() -> bool:
	return overtime

## Whether a goal has won the round, so the eliminations after it are no KOs (#521).
func is_won() -> bool:
	return _finished

func _kick_off() -> void:
	_show_goal(false)
	# A different pitch for the next kick-off (#646), then its title card.
	round_manager.change_stage_mid_round()
	_geometry_key = [-1]
	_place_ball()
	_place_players()

## `team` has the goals: everyone on the other team is out, so the round
## manager's last-team-standing rule scores it.
func _win(team: int, goal: bool = true) -> void:
	_finished = true
	if goal:
		_show_goal(true) # a clock win scored no goal, so no GOAL! banner (#1012)
	ModeKitScript.eliminate_other_team(round_manager, _watched, _respawner, team_of, team)

# --- Display -------------------------------------------------------------------

func _build_hud() -> void:
	_hud = CanvasLayer.new()
	_hud.name = "SoccerHud"
	_score_label = ModeKitScript.hud_pill("SoccerScore", 12)
	_hud.add_child(_score_label)
	_clock_label = ModeKitScript.hud_pill("SoccerClock", 72)
	_clock_label.visible = false
	_hud.add_child(_clock_label)
	_goal_label = Label.new()
	_goal_label.name = "SoccerGoal"
	_goal_label.set_anchors_and_offsets_preset(Control.PRESET_CENTER, Control.PRESET_MODE_MINSIZE, 0)
	_goal_label.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_goal_label.grow_vertical = Control.GROW_DIRECTION_BOTH
	_goal_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_goal_label.theme_type_variation = UiThemeScript.HUD_HEADING_LABEL
	_goal_label.add_theme_font_size_override("font_size", 120)
	_goal_label.add_theme_color_override("font_color", UiThemeScript.YELLOW)
	_goal_label.add_theme_constant_override("outline_size", 18)
	_goal_label.text = tr("SOCCER_GOAL")
	_goal_label.visible = false
	_hud.add_child(_goal_label)
	_goal_name_label = Label.new()
	_goal_name_label.name = "SoccerGoalName"
	_goal_name_label.set_anchors_preset(Control.PRESET_CENTER)
	_goal_name_label.offset_left = -600.0
	_goal_name_label.offset_right = 600.0
	_goal_name_label.offset_top = 70.0
	_goal_name_label.offset_bottom = 150.0
	_goal_name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_goal_name_label.theme_type_variation = UiThemeScript.HUD_HEADING_LABEL
	_goal_name_label.add_theme_font_size_override("font_size", 56)
	_goal_name_label.add_theme_constant_override("outline_size", 18)
	_goal_name_label.visible = false
	_hud.add_child(_goal_name_label)
	add_child(_hud)

## The match clock's text (#1040): "m:ss" in its last 30 s, as King of the
## Hill shows its own; "" before that, once it has run out, or in Sudden Death.
func clock_text() -> String:
	if time_left <= 0.0:
		return ""
	return ModeKitScript.clock_text(time_left, ModeKitScript.CLOCK_SHOWN_SEC)

## "2 - 1": Red's goals, then Blue's.
func score_text() -> String:
	return ModeKitScript.score_text(scores)

func _update_hud() -> void:
	if _clock_label != null:
		var clock: String = clock_text()
		_clock_label.text = clock
		_clock_label.visible = clock != ""
	if _score_label != null:
		_score_label.text = score_text()

func _show_goal(on: bool) -> void:
	if _goal_label != null:
		_goal_label.visible = on
	if _goal_name_label != null:
		var named: bool = on and _goal_scorer != -1
		_goal_name_label.visible = named
		if named:
			_goal_name_label.text = str(round_manager._slot_name(_goal_scorer))
			_goal_name_label.add_theme_color_override("font_color", round_manager._slot_color(_goal_scorer) as Color)
