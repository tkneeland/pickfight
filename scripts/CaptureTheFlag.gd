extends Node

## Capture the Flag (issue #403): a Teams-only mode. Each team has a base with
## a flag on a symmetric stage (`Flag0` / `Flag1` markers, `Base0` / `Base1`
## areas). Touching the enemy flag picks it up; the carrier keeps their weapon
## and can fight, but any hit makes them drop it. A dropped flag goes home by
## itself after `return_sec`, or at once when a player of its own team touches
## it. Bringing the enemy flag into your own base is a capture; the first team
## to `captures_to_win` captures takes the round.
##
## Team 0 (Red) owns flag 0 and defends base 0, team 1 (Blue) likewise. A
## knocked-out player comes back after `RESPAWN_SEC` (4 s, #648) through the same respawn
## Stock and Soccer use (`Respawn.gd`); they still count as standing
## (`is_pending`), so the round goes on.
##
## Like every mode it never touches `RoundManager._scores`: the round ends by
## eliminating the losing team, and the normal last-team-standing rule scores
## it. No random numbers are drawn here (#187). Preloaded by path, never
## referenced by `class_name` (CLAUDE.md).

const RespawnScript := preload("res://scripts/Respawn.gd")
const ModeKitScript := preload("res://scripts/ModeKit.gd")
const HostSettingsScript := preload("res://scripts/HostSettings.gd")
const NetSyncScript := preload("res://scripts/NetSync.gd")
const UiThemeScript := preload("res://scripts/UiTheme.gd")

## An announcer line for the mode (#370); the Announcer listens for it.
signal callout(sound: StringName)
## `team` captured the enemy flag; `scorer` is the carrier's slot.
signal flag_captured(team: int, scorer: int)
## `slot` picked up `team`'s flag.
signal flag_taken(team: int, slot: int)
## `team`'s flag was dropped by `slot` (after a hit or a KO).
signal flag_dropped(team: int, slot: int)
## `team`'s flag is back at its base.
signal flag_returned(team: int)

const HOME: int = 0
const CARRIED: int = 1
const DROPPED: int = 2

## How close a player's body must be to a flag to touch it.
const TOUCH_RADIUS: float = 55.0
## How long a player who just dropped the flag cannot pick it up again.
const REGRAB_LOCKOUT_SEC: float = 1.5
## How far below a drop to look for ground before giving up and sending the flag home.
const DROP_PROBE: float = 900.0
## A dropped flag further than this outside the stage's view goes home.
const OUT_OF_PLAY_MARGIN: float = 200.0
const FLAG_COLOURS: Array[Color] = [Color(1.0, 0.3, 0.3), Color(0.35, 0.55, 1.0)]

var captures_to_win: int = 2
## Seconds a dropped flag lies before it returns by itself.
var return_sec: float = 10.0
## How long a knocked-out player waits before coming back (#648), as Soccer's.
const RESPAWN_SEC: float = 4.0
var respawn_sec: float = RESPAWN_SEC
## Seconds between a capture short of the target and the next hall (#646).
var capture_pause_sec: float = 1.5

## The match clock (#1013): when it runs out the team with more captures wins;
## level scores play the shared Sudden Death tiebreaker, as Stock's time limit does.
## In that overtime the flags stay in play and the first capture wins; KOs are
## final, so wiping out the other team wins too; there is no 60 s draw (#1365).
const TIME_LIMIT_SEC: float = 360.0
## Seconds left on the clock; also the seam a scenario drives.
var time_left: float = TIME_LIMIT_SEC
## True once a level score at the clock went to Sudden Death: no more clock or respawns; the flags stay live (#1365).
var overtime: bool = false

var round_manager: Node
## team -> captures this round.
var scores: Dictionary = {0: 0, 1: 0}
## slot -> captures that player made this round.
var capturers: Dictionary = {}
## This round's flag events (#1271), handed to the match stats by `report_stats`.
## `drops_in_own_base` can include normal play (a carrier dying or hit at their
## own line); `carried_in_base_at_end` is the stronger "reached the end zone but
## did not score" signal. `carrier_in_base_during_pause` is no longer counted:
## that was #1269 itself, and a carrier in their base during the pause now scores.
var events: Dictionary = {}
## team -> HOME / CARRIED / DROPPED, for that team's flag.
var state: Dictionary = {0: HOME, 1: HOME}
## team -> slot carrying that team's flag, or -1.
var carrier: Dictionary = {0: -1, 1: -1}
## team -> where that team's flag is now.
var flag_position: Dictionary = {0: Vector2.ZERO, 1: Vector2.ZERO}
## team -> seconds left before a dropped flag goes home.
var return_left: Dictionary = {0: 0.0, 1: 0.0}

var _watched: Dictionary = {}
var _handlers: Dictionary = {}
var _respawner: RefCounted
var _active: bool = false
var _finished: bool = false
var _pause_left: float = 0.0
var _pausing: bool = false
## slot -> the carrier's `damage` when last looked at; any rise is a hit.
var _damage_seen: Dictionary = {}
## slot -> seconds before that player may pick a flag up again.
var _lockout: Dictionary = {}
var _root: Node2D
var _flag_nodes: Dictionary = {}
var _hud: CanvasLayer
var _score_label: Label
var _clock_label: Label
## The CAPTURED! banner and the carrier's name under it (#1072), shown for the pause.
var _captured_label: Label
var _captured_name_label: Label
## The base rectangles `base_rect()` read last, and from which stage.
var _bases_key: Array = [-1]
var _base_rects: Array[Rect2] = [Rect2(), Rect2()]

func setup(manager: Node) -> void:
	round_manager = manager

func start_round(slots: Array[int]) -> void:
	end_round()
	if round_manager == null:
		return
	captures_to_win = int(HostSettingsScript.shared().ctf_captures)
	scores = {0: 0, 1: 0}
	capturers.clear()
	events = {}
	state = {0: HOME, 1: HOME}
	carrier = {0: -1, 1: -1}
	return_left = {0: 0.0, 1: 0.0}
	_damage_seen.clear()
	_lockout.clear()
	_finished = false
	time_left = TIME_LIMIT_SEC
	overtime = false
	_pause_left = 0.0
	_pausing = false
	_bases_key = [-1]
	_respawner = RespawnScript.new(round_manager, _watched, respawn_sec)
	_respawner.team_of = team_of
	_respawner.centre_x = func() -> float: return (home_position(0).x + home_position(1).x) * 0.5
	ModeKitScript.watch(round_manager, slots, &"eliminated", func(slot: int) -> Callable: return _on_eliminated.bind(slot),
			_watched, _handlers)
	_build_flags()
	_build_hud()
	for team: int in [0, 1]:
		flag_position[team] = home_position(team)
	_place_players()
	_refresh_flags()
	_update_hud()
	_active = true
	callout.emit(&"announce_capture_the_flag")

func end_round() -> void:
	_active = false
	ModeKitScript.unwatch(_watched, _handlers, &"eliminated")
	_damage_seen.clear()
	_lockout.clear()
	if _respawner != null:
		_respawner.clear()
	if _root != null and is_instance_valid(_root):
		_root.queue_free()
	_root = null
	_flag_nodes.clear()
	if _hud != null and is_instance_valid(_hud):
		_hud.queue_free()
	_hud = null
	_score_label = null
	_clock_label = null
	_captured_label = null
	_captured_name_label = null

## Hands this round's captures to the match stats (issue #355), once, at the
## round's end.
func report_stats(stats: RefCounted) -> void:
	for slot: int in capturers:
		stats.record_captures(slot, int(capturers[slot]))
	stats.record_ctf_events(live_events())

## This round's flag events so far (#1271), read-only: the counters plus the flags
## still carried in a base right now. `report_stats` hands these over at the round's
## end; the abandon path merges them into a copy for the abandoned record.
func live_events() -> Dictionary:
	var out: Dictionary = events.duplicate()
	var carried: int = _carried_in_base_count()
	if carried > 0:
		out["carried_in_base_at_end"] = int(out.get("carried_in_base_at_end", 0)) + carried
	return out

## Flags carried by someone standing in their own base, who reached the end zone
## and did not score (#1269). A flag a capture sent home has no carrier, so the
## capturer is not counted; the other team's carrier still is.
func _carried_in_base_count() -> int:
	var count: int = 0
	for team: int in [0, 1]:
		var slot: int = int(carrier[team])
		if slot != -1 and _in_own_base(slot, 1 - team):
			count += 1
	return count

## The one "standing in a base" rule: `position` is inside team `base_team`'s base.
func _at_base(position: Vector2, base_team: int) -> bool:
	var rect: Rect2 = base_rect(base_team)
	return rect.size != Vector2.ZERO and rect.has_point(position)

func _in_own_base(slot: int, base_team: int) -> bool:
	var player: Node2D = _watched.get(slot)
	return player != null and is_instance_valid(player) and _at_base(player.global_position, base_team)

func _count_event(key: String) -> void:
	events[key] = int(events.get(key, 0)) + 1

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

## The flag `slot` carries (the team whose flag it is), or -1.
func carried_flag_of(slot: int) -> int:
	for team: int in [0, 1]:
		if int(carrier[team]) == slot:
			return team
	return -1

## Where `team`'s flag sits when home: the centre of its base marker, or the
## stage's origin on a stage with none.
func home_position(team: int) -> Vector2:
	var stage: Node = _stage()
	if stage != null and stage.has_method("get_flag_home"):
		return stage.get_flag_home(team)
	return Vector2.ZERO

## The rectangle of `team`'s base, where a carrier of the enemy flag scores.
## Read off the stage once per stage, not every tick (the bots and the capture
## check ask each tick): a new hall after a capture is read afresh.
func base_rect(team: int) -> Rect2:
	var stage: Node = _stage()
	var key: Array = ModeKitScript.stage_key(stage)
	if key != _bases_key:
		_bases_key = key
		for each: int in [0, 1]:
			_base_rects[each] = stage.get_base_rect(each) if stage != null and stage.has_method("get_base_rect") else Rect2()
	return _base_rects[team]

func _stage() -> Node:
	return ModeKitScript.stage(round_manager)

# --- Play ----------------------------------------------------------------------

func _on_eliminated(slot: int) -> void:
	if not _active or _finished:
		return
	var held: int = carried_flag_of(slot)
	if held != -1:
		drop_flag(held)
	if overtime:
		return # a one-hit overtime: whoever goes down stays down
	_respawner.queue(slot)

func _physics_process(delta: float) -> void:
	if not _active:
		return
	_respawner.tick(delta)
	if _finished:
		return
	if _pausing:
		# #1269: the carrying rules still hold during the pause, in play's order:
		# a hit (or a KO) drops the flag, and the other side's carrier reaching
		# their base is a capture that scores (and may win), restarting the pause on
		# its banner. Before, the pause skipped both and the next hall reset the
		# flag with no point. Only the clock, pick-ups, returns and the hall change
		# wait for the pause.
		_check_carrier_hits()
		_check_captures()
		if _finished:
			return
		_pause_left -= delta
		if _pause_left <= 0.0:
			_pausing = false
			_next_hall()
		_refresh_flags() # a flag still carried rides on its carrier through the pause
		return
	for slot: int in _lockout.keys():
		_lockout[slot] = float(_lockout[slot]) - delta
		if float(_lockout[slot]) <= 0.0:
			_lockout.erase(slot)
	# In overtime (#1365) the clock is gone but the flags stay in play: the next
	# capture wins, as does wiping out the other team.
	if not overtime:
		time_left = maxf(time_left - delta, 0.0)
		_update_hud()
		if time_left <= 0.0:
			_timeout()
			return
	_check_carrier_hits()
	_check_touches()
	_check_captures()
	_tick_returns(delta)
	_refresh_flags()

## The clock ran out (#1013): more captures wins; level plays Sudden Death in
## place among everyone, announced "Overtime!", as Stock's timeout tie does.
func _timeout() -> void:
	if scores[0] != scores[1]:
		_win(0 if int(scores[0]) > int(scores[1]) else 1)
		return
	var tied: Array[int] = []
	for slot: int in _watched.keys():
		if is_instance_valid(_watched[slot]):
			tied.append(slot)
	tied.sort()
	begin_tiebreak(tied)
	round_manager.begin_overtime(tied)
	callout.emit(&"announce_overtime")

## The tiebreaker started among `slots` (here from the clock, or a double-KO
## replay run by `RoundManager`): everyone is back, flags home, no respawns.
## The flags stay in play (#1365): the first capture wins the match.
func begin_tiebreak(slots: Array[int]) -> void:
	overtime = true
	for team: int in [0, 1]:
		return_flag(team, false)
	for slot: int in slots:
		var player: Node2D = _watched.get(slot)
		if player != null and is_instance_valid(player) and not bool(player.alive) and _respawner.is_pending(slot):
			_respawner.respawn_now(slot)
		_respawner.cancel(slot)
	_refresh_flags()

## Any rise in a carrier's damage is a hit: the flag drops.
func _check_carrier_hits() -> void:
	for team: int in [0, 1]:
		var slot: int = int(carrier[team])
		if slot == -1:
			continue
		var player: Node2D = _watched.get(slot)
		if player == null or not is_instance_valid(player) or not bool(player.alive):
			drop_flag(team)
			continue
		if float(player.damage) > float(_damage_seen.get(slot, 0.0)) + 0.0001:
			drop_flag(team)
		_damage_seen[slot] = float(player.damage)

## Pick-ups and defender returns: any standing player close to a flag that is
## not being carried.
func _check_touches() -> void:
	var slots: Array = _watched.keys()
	slots.sort()
	for team: int in [0, 1]:
		if int(state[team]) == CARRIED:
			continue
		for slot: int in slots:
			var player: Node2D = _watched[slot]
			if not is_instance_valid(player) or not bool(player.alive):
				continue
			if player.global_position.distance_to(flag_position[team]) > TOUCH_RADIUS:
				continue
			if team_of(slot) == team:
				if int(state[team]) == DROPPED:
					return_flag(team)
					break
				continue
			if _lockout.has(slot) or carried_flag_of(slot) != -1:
				continue
			take_flag(team, slot)
			break

func _check_captures() -> void:
	for team: int in [0, 1]:
		var enemy_flag: int = 1 - team
		var slot: int = int(carrier[enemy_flag])
		if slot == -1:
			continue
		var player: Node2D = _watched.get(slot)
		if player == null or not is_instance_valid(player):
			continue
		if _at_base(player.global_position, team):
			capture(team, slot)
			if _finished:
				return

func _tick_returns(delta: float) -> void:
	for team: int in [0, 1]:
		if int(state[team]) != DROPPED:
			continue
		return_left[team] = float(return_left[team]) - delta
		if float(return_left[team]) <= 0.0:
			_count_event("timed_returns")
			return_flag(team)

## `slot` picks up `team`'s flag. Public so a scenario can drive it.
func take_flag(team: int, slot: int) -> void:
	if not _active or _finished or int(state[team]) == CARRIED:
		return
	var player: Node2D = _watched.get(slot)
	if player == null or not is_instance_valid(player):
		return
	state[team] = CARRIED
	carrier[team] = slot
	_count_event("takes")
	_damage_seen[slot] = float(player.damage)
	flag_position[team] = player.global_position
	flag_taken.emit(team, slot)
	callout.emit(&"announce_flag_taken")

## `team`'s flag is dropped where its carrier stands, falls to the ground
## below, and starts its countdown home. Public so a scenario can drive it.
func drop_flag(team: int) -> void:
	if int(state[team]) != CARRIED:
		return
	var slot: int = int(carrier[team])
	var player: Node2D = _watched.get(slot)
	carrier[team] = -1
	_lockout[slot] = REGRAB_LOCKOUT_SEC
	var at: Vector2 = flag_position[team]
	if player != null and is_instance_valid(player):
		at = player.global_position
	_count_event("drops")
	# #1271: dropped where the carrier would have scored (their own base).
	if _at_base(at, 1 - team):
		_count_event("drops_in_own_base")
	flag_dropped.emit(team, slot)
	_cue(&"flag_drop", at)
	var ground: Vector2 = _ground_below(at)
	if ground == Vector2.INF:
		_count_event("void_returns")
		return_flag(team)
		return
	flag_position[team] = ground
	state[team] = DROPPED
	return_left[team] = return_sec

## `team`'s flag goes back to its base, whatever it was doing. `cue` is false
## for a capture (the "Captured!" line covers it) and a reset (#1115).
func return_flag(team: int, cue: bool = true) -> void:
	state[team] = HOME
	carrier[team] = -1
	return_left[team] = 0.0
	flag_position[team] = home_position(team)
	flag_returned.emit(team)
	if cue:
		_cue(&"flag_return", flag_position[team])

## One short cue through Sfx (#1115). Host only: Online joiners hear it
## through the generic Sfx snapshot trailer.
func _cue(sound: StringName, at: Vector2) -> void:
	var sfx: Node = get_node_or_null(^"/root/Sfx")
	if sfx != null:
		sfx.play(sound, at, 1.0)

## `team` captures with `slot` carrying the other flag, which goes home.
## Public so a scenario can drive it.
func capture(team: int, slot: int) -> void:
	var enemy_flag: int = 1 - team
	if not _active or _finished or int(carrier[enemy_flag]) != slot:
		return
	scores[team] = int(scores[team]) + 1
	_count_event("captures")
	capturers[slot] = int(capturers.get(slot, 0)) + 1
	carrier[enemy_flag] = -1
	return_flag(enemy_flag, false)
	flag_captured.emit(team, slot)
	callout.emit(&"announce_captured")
	_update_hud()
	if int(scores[team]) >= captures_to_win or overtime:
		_win(team) # in overtime the first capture wins (#1365)
		return
	_pause_left = capture_pause_sec
	_pausing = true
	_show_captured(team, slot)

## After a capture short of the target (#646): another hall that is switched on,
## flags home, everyone back on their own side.
func _next_hall() -> void:
	_hide_captured()
	round_manager.change_stage_mid_round()
	_bases_key = [-1]
	_damage_seen.clear()
	_lockout.clear()
	state = {0: HOME, 1: HOME}
	carrier = {0: -1, 1: -1}
	return_left = {0: 0.0, 1: 0.0}
	for team: int in [0, 1]:
		flag_position[team] = home_position(team)
	_place_players()
	_refresh_flags()

## The nearest walkable surface below `from`, or Vector2.INF with none (a
## flag lost down a pit or off the stage).
func _ground_below(from: Vector2) -> Vector2:
	var stage: Node = _stage()
	if stage != null and stage.has_method("get_view_rect") \
			and not stage.get_view_rect().grow(OUT_OF_PLAY_MARGIN).has_point(from):
		return Vector2.INF
	if _root == null or not is_instance_valid(_root) or not _root.is_inside_tree():
		return from
	var query := PhysicsRayQueryParameters2D.create(from, from + Vector2(0.0, DROP_PROBE), 1)
	var skip: Array[RID] = []
	for slot: int in _watched.keys():
		if is_instance_valid(_watched[slot]):
			skip.append((_watched[slot] as CollisionObject2D).get_rid())
	query.exclude = skip
	var hit: Dictionary = _root.get_world_2d().direct_space_state.intersect_ray(query)
	if hit.is_empty():
		return Vector2.INF
	return (hit["position"] as Vector2) + Vector2(0.0, -20.0)

## Everyone to their own side at the start: Red on the left, Blue on the right,
## nearest the stage's own spawn points on that side. A player who is down
## stays down: their respawn is already counting.
func _place_players() -> void:
	ModeKitScript.place_teams(round_manager, _watched, team_of, (home_position(0).x + home_position(1).x) * 0.5)

## Whether the shared Sudden Death may end this overtime as a draw at its 60 s
## backstop: never (#1365). A draw would restart the one-round match at 0-0; it
## goes on until a capture or a wipe-out decides it, the rock rain escalating.
func overtime_never_draws() -> bool:
	return overtime

## Whether a capture has won the round, so the eliminations after it are no KOs (#521).
func is_won() -> bool:
	return _finished

## `team` has the captures: everyone on the other team is out, so the round
## manager's last-team-standing rule scores it.
func _win(team: int) -> void:
	_finished = true
	_hide_captured() # a win from inside a capture pause (#1269) shows no banner, as any winning capture
	ModeKitScript.eliminate_other_team(round_manager, _watched, _respawner, team_of, team)

# --- Display -------------------------------------------------------------------

const TeamBadgeScript := preload("res://scripts/TeamBadge.gd")
const FLAG_BADGE_PX: float = 24.0

func _build_flags() -> void:
	_root = Node2D.new()
	_root.name = "CtfFlags"
	_root.z_index = 6
	add_child(_root)
	for team: int in [0, 1]:
		var flag: Node2D = build_flag(team)
		NetSyncScript.mark_prop(flag, NetSyncScript.PROP_CTF_FLAG) # drawn on Online clients too (#976)
		_root.add_child(flag)
		_flag_nodes[team] = flag

## Draws each flag where it is: on its carrier's back, or on the ground.
## Issue #976: team `team`'s flag as drawn (pole, cloth in the team's colour,
## the team letter on it). Shared with the Online client (NetSync.gd).
static func build_flag(team: int) -> Node2D:
	var flag := Node2D.new()
	flag.name = "Flag%d" % team
	var pole := Polygon2D.new()
	pole.polygon = PackedVector2Array([Vector2(-2, 0), Vector2(2, 0), Vector2(2, -70), Vector2(-2, -70)])
	pole.color = Color(0.85, 0.85, 0.88)
	flag.add_child(pole)
	var cloth := Polygon2D.new()
	cloth.polygon = PackedVector2Array([Vector2(2, -70), Vector2(40, -58), Vector2(2, -44)])
	cloth.color = FLAG_COLOURS[team]
	flag.add_child(cloth)
	var badge: Control = TeamBadgeScript.new(team, FLAG_BADGE_PX) # the letter on the cloth (#752)
	badge.position = Vector2(8.0, -69.0)
	flag.add_child(badge)
	flag.set_meta(&"team", team)
	return flag

func _refresh_flags() -> void:
	for team: int in [0, 1]:
		var flag: Node2D = _flag_nodes.get(team)
		if flag == null or not is_instance_valid(flag):
			continue
		var at: Vector2 = flag_position[team]
		if int(state[team]) == CARRIED:
			var player: Node2D = _watched.get(int(carrier[team]))
			if player != null and is_instance_valid(player):
				at = player.global_position + Vector2(0.0, 20.0)
				flag_position[team] = player.global_position
		flag.global_position = at
		flag.scale = Vector2(0.6, 0.6) if int(state[team]) == CARRIED else Vector2.ONE

func _build_hud() -> void:
	_hud = CanvasLayer.new()
	_hud.name = "CtfHud"
	_score_label = ModeKitScript.hud_pill("CtfScore", 12)
	_hud.add_child(_score_label)
	_clock_label = ModeKitScript.hud_pill("CtfClock", 72)
	_clock_label.visible = false
	_hud.add_child(_clock_label)
	_captured_label = Label.new()
	_captured_label.name = "CtfCaptured"
	_captured_label.set_anchors_and_offsets_preset(Control.PRESET_CENTER, Control.PRESET_MODE_MINSIZE, 0)
	_captured_label.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_captured_label.grow_vertical = Control.GROW_DIRECTION_BOTH
	_captured_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_captured_label.theme_type_variation = UiThemeScript.HUD_HEADING_LABEL
	_captured_label.add_theme_font_size_override("font_size", 120)
	_captured_label.add_theme_constant_override("outline_size", 18)
	_captured_label.text = tr("CTF_CAPTURED")
	_captured_label.visible = false
	_hud.add_child(_captured_label)
	_captured_name_label = Label.new()
	_captured_name_label.name = "CtfCapturedName"
	_captured_name_label.set_anchors_preset(Control.PRESET_CENTER)
	_captured_name_label.offset_left = -600.0
	_captured_name_label.offset_right = 600.0
	_captured_name_label.offset_top = 70.0
	_captured_name_label.offset_bottom = 150.0
	_captured_name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_captured_name_label.theme_type_variation = UiThemeScript.HUD_HEADING_LABEL
	_captured_name_label.add_theme_font_size_override("font_size", 56)
	_captured_name_label.add_theme_constant_override("outline_size", 18)
	_captured_name_label.visible = false
	_hud.add_child(_captured_name_label)
	add_child(_hud)

## The CAPTURED! banner in the capturing team's colour and the carrier's name
## under it in theirs (#1072), for the pause after a capture short of the target.
func _show_captured(team: int, slot: int) -> void:
	if _captured_label == null:
		return
	_captured_label.add_theme_color_override("font_color", FLAG_COLOURS[team])
	_captured_label.visible = true
	_captured_name_label.text = str(round_manager._slot_name(slot))
	_captured_name_label.add_theme_color_override("font_color", round_manager._slot_color(slot) as Color)
	_captured_name_label.visible = true

func _hide_captured() -> void:
	if _captured_label != null:
		_captured_label.visible = false
	if _captured_name_label != null:
		_captured_name_label.visible = false

## The match clock's text (#1040): "m:ss" in its last 30 s, as King of the
## Hill shows its own; "" before that, once it has run out, or in Sudden Death.
func clock_text() -> String:
	if time_left <= 0.0:
		return ""
	return ModeKitScript.clock_text(time_left, ModeKitScript.CLOCK_SHOWN_SEC)

## "1 - 0": Red's captures, then Blue's.
func score_text() -> String:
	return ModeKitScript.score_text(scores)

func _update_hud() -> void:
	if _clock_label != null:
		var clock: String = clock_text()
		_clock_label.text = clock
		_clock_label.visible = clock != ""
	if _score_label != null:
		_score_label.text = score_text()
