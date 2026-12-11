extends Node

## One bot's brain (issue #152). It reads the stage the way a player reads the
## shared screen, and answers with the one thing a phone sends: a relative
## unit-disc input vector (ADR-0003). It never moves its `Player` itself.
## Every decision leaves through `output`, which `BotDirector` points at
## `ControllerServer.push_virtual_input()`, so a bot's input is smoothed and
## applied exactly the way a phone's is.
##
## There is one skill level, "decent":
##
## - **Moving** uses the vault every human learns first. The bot points the
##   weapon, short, at the nearest terrain on the side away from where it
##   wants to go, then shoves it out to full reach. The head plants and the
##   body is thrown the other way (ADR-0006): along the ground, or up onto a
##   ledge. That is how it climbs with the pickaxe.
## - **Fighting**: too close to someone to swing hard, it steps back first.
##   Within reach, it chops the head down through
##   them from above and swings it back up, over and over. Strike damage
##   scales with head speed, so the swing is fast.
## - **Targets**: a pickup while it still holds the pickaxe, or when one is
##   much nearer than anyone to hit; otherwise the nearest player.
## - **Staying alive**: it will not vault towards open air with no ground
##   under it, and once the lava comes close it heads up instead.
## - **Reading the stage** (issue #176): the ground ahead has to be ground it
##   can trust. Hazard zones (with a margin) and the column under a falling
##   rock's warning count as no ground at all, and so does a spinning
##   platform, a crumbling ledge or collapsing floor that is already giving
##   way, and a bounce pad (it throws the body somewhere else). Crumbling
##   ledges, collapsing floors and see-saws are "unstable": the bot does not
##   step onto one from solid ground, and standing on one it heads for the
##   nearest solid ground. It only steps over a gap narrow enough to step
##   over; a wider one it waits at, well back from the edge, so a moving
##   platform is boarded when it comes alongside. It does not swing with an
##   edge close behind it, nor back off towards one. Standing under a rock's
##   warning, in a hazard's margin or on ground that is giving way, it
##   flees. A bounce pad is used on purpose when the target is high above
##   and a pad on the bot's own floor is the way up.
##
## Preloaded by path (CLAUDE.md), never referenced by a `class_name`.

const KillZoneScript: GDScript = preload("res://scripts/KillZone.gd")
const CrumblingLedgeScript: GDScript = preload("res://scripts/CrumblingLedge.gd")
const CollapsingFloorScript: GDScript = preload("res://scripts/CollapsingFloor.gd")
const RotatingPlatformScript: GDScript = preload("res://scripts/RotatingPlatform.gd")
const IcePatchScript: GDScript = preload("res://scripts/IcePatch.gd")
const ConveyorScript: GDScript = preload("res://scripts/Conveyor.gd")
const BouncePadScript: GDScript = preload("res://scripts/BouncePad.gd")
const BotRoutesScript: GDScript = preload("res://scripts/BotRoutes.gd")
const FallingRockScript: GDScript = preload("res://scripts/FallingRock.gd")
const MovingPlatformScript: GDScript = preload("res://scripts/MovingPlatform.gd")
const BreakableWallScript: GDScript = preload("res://scripts/BreakableWall.gd")
const SpikesScript: GDScript = preload("res://scripts/Spikes.gd")
const SawScript: GDScript = preload("res://scripts/Saw.gd")
const GameModesScript: GDScript = preload("res://scripts/GameModes.gd")

## Player.LAYER_WORLD: terrain and bodies. Heads are on their own layer, so
## the rays below never see one.
const HostSettingsScript: GDScript = preload("res://scripts/HostSettings.gd")
const LAYER_WORLD: int = 1
## How often the target is picked again, in seconds. Between picks the bot
## keeps what it chose, so it does not dither between two targets.
const THINK_SEC: float = 0.25
## Vault timing: aim the head at the anchor, short, then push it out.
const AIM_SEC: float = 0.15
const PUSH_SEC: float = 0.22
## Swing timing: each half of the chop, up and down.
const SWING_SEC: float = 0.22
## The chop's arc, either side of the line to the target. The wind-up is on
## the upper side, so the chop comes down through the target and the head
## only meets the floor after it. The whole arc is under PI, because the
## angle drive always takes the short way round.
const SWING_ABOVE: float = 1.45
const SWING_BELOW: float = 0.6
## The gentler chop used with a drop close past the rival (issue #302).
const SWING_ABOVE_GENTLE: float = 0.7
const SWING_BELOW_GENTLE: float = 0.15
const SWING_SEC_GENTLE: float = 0.35
## Drop this close past the rival and the chop is gentle.
const GENTLE_EDGE_ROOM: float = 450.0
## Input length while aiming a vault, and while holding the head in the air.
const AIM_LENGTH: float = 0.15
const AIR_LENGTH: float = 0.3
## Input length of a vault's push with the pickaxe (#181). The vaults were
## tuned at its old 700 px/s, pushing to full reach; at 1000 px/s a full push
## threw the bot off Ferry's landing and Updraft's ledge from 7 of 14 starts
## within 45 px of the spawns. At 0.6 it survives all 14 again. Other
## weapons still push to full reach, as before.
const PICKAXE_PUSH_LENGTH: float = 0.6
## How far past full reach the anchor may be and still count as ground.
const ANCHOR_SLACK: float = 30.0
## A goal this far above counts as up, and the bot vaults for height.
const CLIMB_THRESHOLD: float = 50.0
## The goal has to be this close horizontally before the bot climbs for it.
const CLIMB_RANGE: float = 220.0
## Nearer than this share of its reach, the bot backs off before swinging,
## by about BACK_OFF_DISTANCE.
const CLOSE_FRACTION: float = 0.5
const BACK_OFF_DISTANCE: float = 160.0
## Horizontally this close to the goal, the bot stops heading sideways.
const ARRIVED_X: float = 30.0
## How far up the bot looks for a ceiling, and how far sideways (in steps)
## for a clear way round it.
const CEILING_PROBE: float = 220.0
const CEILING_SCAN_STEP: float = 40.0
const CEILING_SCAN_MAX: float = 480.0
## Player body radius: a head reaches a body this much past its own reach.
const BODY_RADIUS: float = 24.0
## How far below a point the bot looks for ground to land on.
const GROUND_PROBE: float = 1400.0
## How far ahead the bot checks for ground before vaulting sideways. (Issue
## #176 dropped the jump over any gap with ground 320 px beyond it: measured,
## the vault falls short of most of them.)
const EDGE_LOOKAHEAD: float = 150.0
## How close the lava may come below before the bot climbs instead.
const LAVA_WORRY: float = 280.0
## The bot starts worrying about the lava this long before its grace ends.
const LAVA_GRACE_HEADSTART: float = 2.0
## No real progress for this long and the bot vaults somewhere at random for
## WIGGLE_SEC, to get out of whatever it is stuck in.
const STUCK_SEC: float = 1.6
const STUCK_DISTANCE: float = 30.0
const WIGGLE_SEC: float = 0.8
## A pickup is worth the detour, for a bot already holding a picked-up weapon,
## when it is this fraction of the distance to the nearest player or less.
const PICKUP_DETOUR: float = 0.5
const PICKAXE_PATH: String = "res://resources/pickaxe.tres"

## Issue #176: what the ground under a point is. NONE is open air, a hazard,
## or ground about to go; UNSTABLE is ground that will not last (a crumbling
## ledge, a collapsing floor, a see-saw); PAD is a level bounce pad set in the
## bot's own floor and OTHER_PAD any other bounce pad (#1296).
const FOOT_NONE: int = 0
const FOOT_UNSTABLE: int = 1
const FOOT_SOLID: int = 2
const FOOT_PAD: int = 3
## Ground that moves under a rider (a ferry, a see-saw, a turning sail): only
## stepped onto from solid ground once desperate (#409), and not fled once on.
const FOOT_RIDE: int = 4
## A bounce pad tilted LEVEL_PAD_TILT or more, or not set in the floor the bot
## is on (#1296): it throws the bot off along its slope, or back up to the ledge
## it dropped from, so it is taken only on purpose or once desperate. PAD is a
## level one in the bot's floor, which it walks across (and still gets off).
const FOOT_OTHER_PAD: int = 5
var _own_floor_frame: int = -1
var _own_floor_value: float = NAN
## Ground this far below the body's edge counts as under its feet.
const FOOT_SLACK: float = 20.0
## The step between the points checked for ground along the way ahead.
const SCAN_STEP: float = 25.0
## A gap this wide or narrower is stepped over; a wider one is waited at.
const GAP_STEP_MAX: float = 60.0
## Issue #409: two bots on either side of a wider gap each wait at their own
## edge for the other, and a round that needs them to meet (King of the Hill,
## Stock's last two lives) never ends. Held at an edge this long with a goal on
## the far side, the bot tries a gap up to this wide.
const EDGE_PATIENCE_SEC: float = 3.0
const GAP_STEP_DESPERATE: float = 150.0
## Issue #409 (part 2): once desperate a bot also steps onto ground that moves
## (see-saws, sails, a crane), for this long after the last time it waited at an
## edge, enough to ride across and back. Spikes and saws it walks through only
## once it leaps, for as long again.
const DESPERATE_HOLD_SEC: float = 20.0
## Waiting at the same place this long in all, whatever else it tried, the bot
## stops waiting for a way across and goes over the edge for LEAP_HOLD_SEC: a
## round that needs it to move (King of the Hill, Stock) is better for the
## fall than for the stand-off. Left alone, a few stages' bots wait forever.
const LEAP_SEC: float = 12.0
const LEAP_HOLD_SEC: float = 4.0
## Issue #409: two bots at different heights, each in reach of the other's
## spot but not of the other (one on a ledge over the other), swing at nothing
## for the whole round. Attacking this long without moving, the bot drops that
## target as something to swing at for SHUN_SEC and goes to it instead.
const ATTACK_STALL_SEC: float = 8.0
const ATTACK_STALL_DISTANCE: float = 60.0
const SHUN_SEC: float = 12.0
## Holding off a rival who stands with a drop past it gives up after this long,
## and closes on it anyway for HOLDOFF_SKIP_SEC.
const HOLDOFF_MAX_SEC: float = 6.0
const HOLDOFF_SKIP_SEC: float = 10.0
## A standing breakable wall between the bot and its goal is chopped down once
## the bot has made no headway against it for this long.
const WALL_BLOCKED_SEC: float = 1.0
## Chopped from this fraction of the weapon's reach from the wall's face: close
## against it a swing has no room to build speed.
const WALL_STAND_OFF: float = 0.6
## The chop at a wall: wound up behind and above the line to it, short, then
## swept through to just past its face. Measured on Reactor's shield walls at
## Normal; `wall_chop_sec` scales both with the level like every bot timer.
const WALL_SWEEP_SEC: float = 0.2
const WALL_WIND_UP_SEC: float = 0.3
const WALL_SWEEP_BACK: float = 1.6
const WALL_SWEEP_FRONT: float = 0.0
const WALL_SWEEP_PAST: float = 40.0
const WALL_SWEEP_WIND_UP: float = 1.0
## How far the bot may drift and still be waiting "at the same place".
const WAIT_PLACE: float = 100.0
## Issue #409: a pickup on a platform the bot cannot get onto drew two bots
## round and round beneath it for the whole round. After this long on the same
## pickup the bot drops it for PICKUP_IGNORE_SEC and goes back to fighting.
const PICKUP_GIVE_UP_SEC: float = 10.0
const PICKUP_IGNORE_SEC: float = 90.0
## Issue #1296: nor does it wait out the 10 s while getting no nearer: no
## PICKUP_GAIN closer for PICKUP_STALL_SEC and the pickup is dropped too. On
## Summit, bots on a step went for the weapons on the high platforms, which
## they could not jump to, and lost a fifth of the round between them.
const PICKUP_STALL_SEC: float = 4.0
const PICKUP_GAIN: float = 40.0
## Nearer than this to an edge, with nowhere to go that way, the bot steps
## back from it.
const EDGE_KEEP: float = 75.0
## The room the bot wants behind it before it swings: a swing throws the
## body back, away from the target.
const ATTACK_EDGE_ROOM: float = 200.0
## Hazard zones count as this much bigger than they are.
const HAZARD_MARGIN: float = 50.0
## Physics ticks of a saw's last-tick motion its danger zone is grown by (#950).
const SAW_LOOKAHEAD_TICKS: float = 40.0
## Room either side of a falling rock's column, past the rock and a body.
const ROCK_MARGIN: float = 45.0
## How far either way the bot looks for solid ground to leave unstable
## ground for, and how much ground past a hazard or a rock's column it
## wants on the side it flees to.
const SOLID_SEARCH: float = 600.0
const FLEE_DISTANCE: float = 200.0
## A target this far above sends the bot to a bounce pad on its own floor,
## if there is one within PAD_SEARCH.
const PAD_CLIMB: float = 150.0
const PAD_SEARCH: float = 700.0
## A pad this close in height to the bot's own ground is on its floor.
const PAD_FLOOR_SLACK: float = 40.0
## How high over a pad's top must be clear for a launch to count as clear, and
## the step of the scan along the pad (#1294).
const PAD_CLEAR_HEIGHT: float = 220.0
const PAD_CLEAR_STEP: float = 5.0
## The scan's rays start this far above the pad's top, so they never begin inside it.
const PAD_CLEAR_LIFT: float = 2.0
## How many moving or breakable parts a fixed-terrain ray sees through.
const FIXED_RAY_TRIES: int = 4
## How high over a pad a danger zone makes the pad no footing: about a launch's height.
const PAD_DANGER_HEIGHT: float = 440.0
## A pad tilted less than this (radians, about 5 degrees) counts as level ground (#1296).
const LEVEL_PAD_TILT: float = 0.09
## A pad further below the bot than this is not fled (#1296): only one the bot
## is on or about to land on is. A body on the floor beside a pad sits about
## 16 px above the pad's middle; one bouncing on it, up to about 90.
const PAD_FLEE_HEIGHT: float = 120.0
## Off a level pad, solid ground the way the bot was going is taken over the
## nearest if it is no more than this further (#1296).
const PAD_FLEE_AHEAD: float = 120.0
## A pad is set in a floor when floor level with its top is found this far past
## each of its ends (#1296).
const PAD_FLOOR_PAST: float = 30.0
## Near the launch spot the bot vaults short (PAD_SLOW_SCALE of its push), so
## it lands on the spot instead of sailing over the pad; over it, within
## PAD_DROP and slower across than PAD_DROP_SPEED, it holds its head up so its
## body, not its head, comes down on the pad (a head planted on a pad holds the
## body off it). The launch keeps the run, and Summit's clear column is 70 px for
## a 48 px body: a launch carried 190 px/s across clipped the tower (#1294).
const PAD_SLOW: float = 110.0
const PAD_SLOW_SCALE: float = 0.5
const PAD_DROP: float = 14.0
const PAD_DROP_SPEED: float = 100.0
## A moving platform travelling further than this sideways counts as ground
## that will not last.
const SIDEWAYS_TRAVEL: float = 20.0
const LIFT_TRAVEL: float = 150.0
## Ground further than this below a point is too far to drop to on purpose:
## a step off an edge onto it is a fall.
const MAX_DROP: float = 240.0
## Issue #1309: while desperate (EDGE_PATIENCE_SEC held at an edge, then for
## DESPERATE_HOLD_SEC), ground this
## far below still counts. There is no fall damage; a bot thrown up onto a high
## ledge (the arena's right platform is 252 px up) otherwise never came down; 18 of the
## 46 stages have platform ends with such a drop. Up to this (px). Hazards in the
## fall still rule it out, and so does ground that does not run wide enough
## either side (see `_landing_reach`): a long fall carries the bot sideways
## (about 160 px off the arena's right platform), past a near edge and off the stage.
const MAX_DROP_DESPERATE: float = 420.0
## Issue #1309: ground at a deep drop's landing must run this far (px) either side
## for a MAX_DROP fall; more for a longer one (see `_landing_reach`).
const DESPERATE_LANDING: float = 200.0
## Issue #1309: ground this close (px) in height to a deep drop's landing counts
## as the same floor.
const LANDING_SAME_HEIGHT: float = 20.0
## Issue #1309: a deep drop's landing span is checked for ground every this (px).
const LANDING_SAMPLE: float = 50.0
## How far the bot's own speed carries it: the edge check looks this many
## seconds of its speed further ahead.
const MOMENTUM_SEC: float = 0.3
## Slower than this with nothing to push off, the bot is resting on an
## edge's corner; it flings its head this way (x towards the ground) to
## rock back onto it.
const PERCHED_SPEED: float = 40.0
const PERCH_FLING: Vector2 = Vector2(0.8, -0.6)
## Issue #302: a bot aiming its head down, at rest, with the head well above
## its body has the head hooked on top of a ledge and the body hanging below
## it. After HOOKED_SEC of that it sweeps the head out sideways, off the
## ledge, for UNHOOK_SEC.
## Issue #302: height above the bot beyond which a rival counts as that much
## farther away, once per pixel over it, times CLIMB_COST: a vault only lifts
## a bot so far, so a rival up on a high ledge is the last to be hunted.
const FREE_CLIMB: float = 100.0
const CLIMB_COST: float = 4.0
## A new rival takes over from the one being hunted only when this much closer.
const RETARGET_RATIO: float = 0.7
## Issue #302: faster than this sideways, with less than BRAKE_ROOM (plus what
## its speed carries) of ground ahead, an attacking bot brakes.
const BRAKE_SPEED: float = 250.0
const BRAKE_ROOM: float = 120.0
const AIM_SEC_AGGRESSIVE: float = 0.15
const PUSH_SEC_AGGRESSIVE: float = 0.22
const ENGAGE_AGGRESSIVE: float = 2.0
## Issue #302: the bot's pace with one rival left (see _aggression_now).
const FIELD_FULL: int = 4
const THINK_SEC_AGGRESSIVE: float = 0.1
const CLOSE_FRACTION_AGGRESSIVE: float = 0.0
const SWING_SEC_AGGRESSIVE: float = 0.17
const STRIKE_REACH_OFFSET: float = -25.0
## Issue #423: a swing softens only for the way the body is already moving:
## with less ground that way than EDGE_SWING_ROOM, less what that speed
## carries it, to no less than EDGE_SWING_MIN of full strength. Never when a
## strike is within reach of the target.
const EDGE_SWING_ROOM: float = 250.0
const EDGE_SWING_SPEED: float = 120.0
const EDGE_SWING_MIN: float = 0.4
## Ground the bot wants past a rival before it will close on one (issue #302).
const EDGE_BEYOND_ROOM: float = 160.0
## Closing on a rival faster than this, the bot wants its momentum's worth of
## ground past the rival as well (#476).
const OVERSHOOT_SPEED: float = 450.0
## A head this much short of the reach it was sent to, and slower than
## BLOCKED_SPEED, is pinned (issue #302).
const BLOCKED_GAP: float = 25.0
const BLOCKED_SPEED: float = 150.0
## Further than this above the ground, the bot is in the air (issue #302).
const AIRBORNE_GAP: float = 45.0
const HOOKED_SEC: float = 0.5
const UNHOOK_SEC: float = 0.6
## A goal this far below, within CLIMB_RANGE along x, with the bot's own ground
## between, sends the bot round the end of that ground (#1296), to a column
## whose ground is at least FLOOR_DOWN_STEP lower.
const FLOOR_DOWN_MIN: float = 100.0
const FLOOR_DOWN_STEP: float = 40.0
## Ground over the goal's x within this of the bot's own is the same ledge (#1296).
const FLOOR_SAME_LEVEL: float = 12.0
## How far along its ledge the bot looks for the nearer end to sweep a trapped
## head out round (#1296).
const TRAPPED_LIP_SEARCH: float = 400.0
## A head counts as caught under a ledge only with terrain this close above it (#1296).
const TRAPPED_HEAD_ROOF: float = 72.0
const HOOKED_HEAD_ABOVE: float = 40.0

## The `Player` this bot drives, and where its input goes.
var player: Node2D
var output: Callable = Callable()
## Seeds the few random choices, so a scenario can replay a bot exactly: a
## seed set before the bot enters the tree is kept (issue #165).
var rng := RandomNumberGenerator.new()

## What the bot is doing, for the scenarios: "idle", "move", "attack",
## "back" (stepping away from someone too close to swing at) or "flee"
## (getting out from under a hazard, issue #176), and the point it is
## heading for.
var mode: String = "idle"
var goal: Vector2 = Vector2.ZERO
## The last vector sent.
var last_input: Vector2 = Vector2.ZERO

var _think_left: float = 0.0
var _staggered: bool = false
## Instance id of the stage the cached stage read belongs to (#607).
var _read_stage_id: int = 0
var _target: Node2D = null
var _phase: int = 0
var _phase_left: float = 0.0
var _anchor: Vector2 = Vector2.ZERO
var _anchor_length: float = 0.1
## How far out (px) the push may send the head: INF but on a thin platform (#1296).
var _anchor_cap: float = INF
## Whether the anchor being planted is a travel one, whose push the thin-platform cap limits (#1296).
var _anchor_capped: bool = false
## True when the last anchor search found nothing to push off: the bot is in
## the air, and holds the head low and behind instead of pushing.
var _airborne: bool = true
var _progress_from: Vector2 = Vector2.ZERO
var _progress_left: float = STUCK_SEC
var _wiggle_left: float = 0.0
## True while the way to the goal is blocked by an edge or a hazard, and the
## bot waits there rather than going over.
var _held_at_edge: bool = false
## Seconds spent held at an edge this stretch (#409).
var _edge_wait: float = 0.0
## Seconds left of the desperate stretch (#409): see DESPERATE_HOLD_SEC.
var _desperate_left: float = 0.0
## Seconds held at an edge near `_wait_place`, kept through a crossing that
## fell short, and seconds left of a leap over the edge (#409).
var _wait_total: float = 0.0
var _wait_place: Vector2 = Vector2.ZERO
var _leap_left: float = 0.0
## Seconds left in which spikes and saws are walked through: from a leap on (#409).
var _soft_pass_left: float = 0.0
## The bot's own clock, the pickup it is chasing and since when, and the ones
## it gave up on (instance id -> clock when it may look again) (#409).
var _clock: float = 0.0
var _chasing: Node2D = null
var _chase_since: float = 0.0
## The nearest the bot has come to the pickup it chases, and when it last got
## PICKUP_GAIN nearer (#1296).
var _chase_closest: float = INF
var _chase_gained_at: float = 0.0
## When the bot last thought about chasing a pickup (#1296).
var _chase_seen_at: float = -INF
var _ignored_pickups: Dictionary = {}
## The side the bot is fleeing a danger to, kept while it flees so a bot
## right under a rock's middle does not dither from side to side.
var _flee_side: float = 0.0
var _lava: Area2D = null
## Whether this life has read the stage yet: its lava, hazard zones, falling
## rocks and bounce pads. The stage only changes between rounds, while the
## bot is out, so once a life is enough (#165).
var _lava_looked_up: bool = false
## How many times the tree has been searched for the lava (and, since #176,
## the rest of the stage's hazards with it), for the scenarios.
var lava_lookups: int = 0
## The stage's hazard zones (KillZone areas other than the lava), as world
## rectangles grown by HAZARD_MARGIN; its falling rocks and bounce pads.
var _hazard_rects: Array[Rect2] = []
## Spikes' rectangles: they hurt rather than kill, so a desperate bot ignores them (#409).
var _soft_rects: Array[Rect2] = []
## Breakable walls on the stage, the one being chopped, and the attack stall (#409).
var _walls: Array[Node2D] = []
var _wall_target: Node2D = null
var _attack_from: Vector2 = Vector2.ZERO
var _attack_stall: float = 0.0
var _shunned: Dictionary = {}
## Since when the bot has held off a rival with a drop past it, and until when it may not (#409).
var _holdoff_since: float = -1.0
var _holdoff_skip_until: float = 0.0
var _rocks: Array[Node2D] = []
var _pads: Array[Node2D] = []
## Issue #313: saws (their zone moves, so it is rebuilt each tick from where
## the blade is now) and stage gusts (found by duck typing, so a gust part that
## lands later is handled without Bot knowing its script).
var _saws: Array[Node2D] = []
## Each saw's position the last time its zone was built, by instance id, so
## the zone can lead the blade (#950).
var _saw_previous: Dictionary = {}
var _gusts: Array[Node2D] = []
## Off, the bot ignores spikes and saws; for scenarios that compare.
var avoid_damage_hazards: bool = true
## The hazard rectangles plus the columns under any rock now warning or
## falling: built once a physics tick.
var _danger: Array[Rect2] = []
var _danger_frame: int = -1
## True while the bot is heading for a bounce pad on purpose, so the pad
## counts as ground to walk onto.
var _pad_route: bool = false
## The pad the bot is heading for (null when none), and the one the think
## before this one was heading for (#1294).
var _pad_target: Node2D = null
var _pad_target_was: Node2D = null
## Pad instance id -> the x its launch goes up clear from, and whether any
## fixed terrain is over the pad at all (#1294).
var _pad_launch: Dictionary = {}
var _pad_tight: Dictionary = {}
## The stage's map of surfaces and links between them (#1299).
var _routes: RefCounted = BotRoutesScript.new()
## A pad throws the bot no higher than this, for route planning (#1299).
const ROUTE_LAUNCH_MAX: float = 350.0
## Within this of a link's start (along x), the bot takes the link (#1299).
const ROUTE_AT_START: float = 30.0
## How long a route's leap or drop lets the bot run off a ledge's end (#1299).
const ROUTE_LEAP_SEC: float = 0.6
## A bot with its body no more than this above standing height plans routes (#1299).
const ROUTE_STANDING: float = 16.0
## The route link the bot is on, and whether it is crossing it (#1299).
var _route_hop: Dictionary = {}
var _route_taking: bool = false
## Pad instance id -> whether floor goes on past both its ends (#1296).
var _pad_flush: Dictionary = {}
## `_round_manager()` worked out once a physics tick (#1294).
var _rm_frame: int = -1
var _rm_cached: Node = null
var _hooked_for: float = 0.0
var _aggression: float = 0.0
## The skill level (#682) this bot plays at; "" follows the room's setting.
var difficulty: String = ""
## Per level: `react` scales every think and swing/aim timer (above 1 is
## slower), `aim_error` is the most radians a vault anchor is thrown off by,
## `pickup` scales how far past a rival a pickup is still worth the detour.
## "normal" is the unscaled bot every constant above was tuned for.
const DIFFICULTY: Dictionary = {
	"easy": {"react": 1.6, "aim_error": 0.35, "pickup": 0.5},
	"normal": {"react": 1.0, "aim_error": 0.0, "pickup": 1.0},
	"hard": {"react": 0.6, "aim_error": 0.0, "pickup": 1.5},
}

## The skill level name this bot plays at.
func difficulty_level() -> String:
	return difficulty if DIFFICULTY.has(difficulty) else str(HostSettingsScript.shared().bot_difficulty)

## The multipliers row for this bot's level.
func skill() -> Dictionary:
	var level: String = difficulty if DIFFICULTY.has(difficulty) else str(HostSettingsScript.shared().bot_difficulty)
	return DIFFICULTY.get(level, DIFFICULTY["normal"])

## Seconds a think or swing/aim timer really lasts: `seconds` on Normal.
func react_sec(seconds: float) -> float:
	return seconds * float(skill()["react"])

## Seconds of the wall chop's sweep (`sweep`) or wind-up on this bot's level.
func wall_chop_sec(sweep: bool) -> float:
	return react_sec(WALL_SWEEP_SEC if sweep else WALL_WIND_UP_SEC)
var _last_head: Vector2 = Vector2.ZERO
## Physics frame `_swing` last read the head on (#1299: `_track_prop` restarts
## the reading after a gap while propped).
var _swing_frame: int = -1
var _unhook_left: float = 0.0
var _unhook_side: float = 1.0
## The input held while unhooking: sideways, or for a head trapped under the
## bot's own ledge, towards the ledge's nearer end at the head's depth (#1296).
var _unhook_dir: Vector2 = Vector2.RIGHT
## The players' bodies, which every ray ignores: gathered once a physics tick,
## not once a ray (issue #165).
var _rids: Array[RID] = []
var _rids_frame: int = -1
## `_lava_top()` for `_lava_top_frame`: the lava does not move within a tick,
## and the lookup behind it asks the tree for the round manager.
var _lava_top_frame: int = -1
var _lava_top_value: float = INF
## `_footing()` answers for `_footing_frame`, by exact point (one dictionary
## per `past_danger` and `deep`): the scans ask about the same points many times
## a tick.
var _footing_frame: int = -1
var _footing_memo: Dictionary = {}
var _footing_memo_past: Dictionary = {}
var _footing_memo_deep: Dictionary = {}

func _init() -> void:
	rng.randomize()

## Issue #1278: the ground-launch boost is for people. A bot's moves (its
## vault push lengths, #181; brake plants, #963; chops near an edge) were tuned
## on the drive without it, and with it a chop slamming the floor near-vertical
## threw a bot past a lone rival and off the stage. So the bot holds its
## player's boost at 1.0 and hands the default back when it leaves.
func _keep_tuned_drive() -> void:
	if is_instance_valid(player):
		player.set(&"ground_launch_boost", 1.0)

func _exit_tree() -> void:
	if is_instance_valid(player) and &"GROUND_LAUNCH_BOOST" in player:
		player.set(&"ground_launch_boost", player.get(&"GROUND_LAUNCH_BOOST"))

func _physics_process(delta: float) -> void:
	_keep_tuned_drive()
	var v: Vector2 = think(delta)
	last_input = v
	if output.is_valid():
		output.call(v)

## One tick of decisions: the input vector this bot sends now.
func think(delta: float) -> Vector2:
	if not _alive(player):
		mode = "idle"
		_target = null
		# The stage read (lava, hazards, walls, rocks...) is kept across
		# respawns: it is re-read only when the round's stage changes (#607).
		_wall_target = null
		_danger_frame = -1
		_footing_frame = -1
		_own_floor_frame = -1
		_lava_top_frame = -1
		_pad_route = false
		_pad_target = null
		_pad_target_was = null
		_edge_wait = 0.0
		_desperate_left = 0.0
		_wait_total = 0.0
		_leap_left = 0.0
		_soft_pass_left = 0.0
		_held_at_edge = false
		# A new life starts with no hook, wiggle, flight or pickup chase in hand.
		_unhook_left = 0.0
		_wiggle_left = 0.0
		_hooked_for = 0.0
		_hook_phase = 0
		_flee_side = 0.0
		_holdoff_since = -1.0
		_chasing = null
		_clear_propped()
		return Vector2.ZERO
	_clock += delta
	_desperate_left = maxf(_desperate_left - delta, 0.0)
	_leap_left = maxf(_leap_left - delta, 0.0)
	_soft_pass_left = maxf(_soft_pass_left - delta, 0.0)
	if not _staggered:
		# Spread the first thinks over the think period so 7 bots do not all
		# ray-cast on the same frame (#607).
		_staggered = true
		_think_left = THINK_SEC * float(_my_slot() % 8) / 8.0
	_think_left -= delta
	if _think_left <= 0.0 or (_target != null and not _alive(_target)):
		_aggression = _aggression_now()
		_think_left = react_sec(lerpf(THINK_SEC, THINK_SEC_AGGRESSIVE, _aggression))
		_choose_goal()
	_track_progress(delta)
	_track_prop(delta)
	var dodge: Vector2 = _meteor_drive(delta)
	if dodge != Vector2.INF:
		return dodge
	var sidestep: Vector2 = _bullet_drive(delta)
	if sidestep != Vector2.INF:
		return sidestep
	var hook_input: Vector2 = _hook_drive(delta)
	if hook_input != Vector2.INF:
		return hook_input
	var canopy: Vector2 = _umbrella_drive()
	if canopy != Vector2.INF:
		return canopy
	var plate: Vector2 = _shield_drive(delta)
	if plate != Vector2.INF:
		return plate
	var gun: Vector2 = _gun_drive()
	if gun != Vector2.INF:
		return gun
	var strip: Vector2 = _strip_drive()
	if strip != Vector2.INF:
		return strip
	if mode == "attack" and _alive(_target):
		_hooked_for = 0.0
		var brake: Vector2 = _brake()
		if brake != Vector2.ZERO:
			return brake
		var air: Vector2 = _hold_in_air()
		if air != Vector2.ZERO:
			return air
		return _swing(delta)
	var unhook: Vector2 = _unhook(delta)
	if unhook != Vector2.ZERO:
		return unhook
	if mode == "move" and _pad_route:
		return _pad_approach(delta)
	return _vault(delta)

## On the way to a pad's launch spot with something overhead (#1294): short
## vaults once near it, and the head held up once over it, so the body drops
## onto the clear part of the pad. Fast vaults sailed over Summit's pads and
## back, and a bot over the pad planted its head on it and stood there on it,
## never launched. An open pad is run onto as before: the launch keeps the run.
func _pad_approach(delta: float) -> Vector2:
	if not is_instance_valid(_pad_target) or not bool(_pad_tight.get(_pad_target.get_instance_id(), false)):
		return _vault(delta)
	var dx: float = absf(goal.x - player.global_position.x)
	var body := player as RigidBody2D
	var slow: bool = body == null or absf(body.linear_velocity.x) <= PAD_DROP_SPEED
	if dx <= PAD_DROP and slow and player.global_position.y < goal.y:
		return Vector2(0.0, -AIR_LENGTH)
	var drive: Vector2 = _vault(delta)
	return drive * PAD_SLOW_SCALE if dx <= PAD_SLOW else drive

# --- Mode objectives (issue #353) -------------------------------------------------

## Hot Potato: how far from "it" a bot that is not "it" tries to stay.
const KEEP_AWAY_FROM_IT: float = 700.0
## King of the Hill: inside this fraction of the hill's radius counts as holding it.
const HILL_HOLD_FRACTION: float = 0.6

## The hill (King of the Hill) this tick, or null; and the Hot Potato "it" this
## bot keeps away from, or null. Sudden Death, Stock, Classic and any mode this
## does not know leave both null: the bot plays the existing hunt.
var _hill_node: Node = null
var _hill_rival_inside: bool = false
var _keep_away_from: Node2D = null
## Soccer (#402): the mode node this tick, or null.
var _soccer_node: Node = null

## Capture the Flag (#403): the mode node this tick, or null.
var _ctf_node: Node = null

## Soccer: how far behind the ball (away from the goal it attacks) a bot lines
## up, and how far past it the bot drives.
const SOCCER_BEHIND: float = 90.0
const SOCCER_DRIVE: float = 160.0

func _read_mode() -> void:
	_soccer_node = null
	_ctf_node = null
	_hill_node = null
	_hill_rival_inside = false
	_keep_away_from = null
	var rm: Node = _round_manager()
	if rm == null or not rm.has_method("active_game_mode_id"):
		return
	var node: Node = rm.game_mode_node()
	if node == null or not is_instance_valid(node):
		return
	match rm.active_game_mode_id():
		GameModesScript.KING_OF_THE_HILL:
			_hill_node = node
			for other: Node in player.get_tree().get_nodes_in_group("players"):
				if other != player and _alive(other) and _in_hill(other as Node2D) \
						and not (player.has_method("is_teammate") and player.is_teammate(other)):
					_hill_rival_inside = true
		GameModesScript.SOCCER:
			_soccer_node = node
		GameModesScript.CAPTURE_THE_FLAG:
			_ctf_node = node
		GameModesScript.HOT_POTATO:
			var it_slot: int = int(node.it_slot)
			var me_slot: int = rm._players.find(player)
			if it_slot >= 0 and it_slot != me_slot and it_slot < rm._players.size():
				var it: Variant = rm._players[it_slot]
				if _alive(it):
					_keep_away_from = it as Node2D

func _in_hill(who: Node2D, fraction: float = 1.0) -> bool:
	return who.global_position.distance_to(_hill_node.hill_position) <= float(_hill_node.hill_radius) * fraction

## Soccer: get behind the ball on the side away from the goal this bot attacks,
## then drive through it towards that goal.
func _soccer_goal() -> Vector2:
	var rm: Node = _round_manager()
	var team: int = _soccer_node.team_of(rm._players.find(player))
	var ball_at: Vector2 = _soccer_node.ball.global_position
	var aim: Vector2 = _soccer_node.attack_point(team)
	var dir: float = signf(aim.x - ball_at.x) if aim.x != ball_at.x else 1.0
	var me: Vector2 = player.global_position
	var behind: bool = (me.x - ball_at.x) * dir < -BODY_RADIUS
	if behind:
		return Vector2(ball_at.x + dir * SOCCER_DRIVE, ball_at.y)
	return Vector2(ball_at.x - dir * SOCCER_BEHIND, ball_at.y)

## Capture the Flag: where this bot heads (#403).
## - Carrying the enemy flag: home to its own base.
## - An enemy carries ours: everyone on the team chases the carrier.
## - Our flag lies dropped: everyone not carrying runs to return it.
## - Otherwise the team's lowest slot defends (waits at its own flag) when it
##   has company, and the rest go for the enemy flag (or, if a teammate already
##   carries it, escort that teammate home).
func _ctf_goal() -> Vector2:
	var rm: Node = _round_manager()
	var slot: int = rm._players.find(player)
	var team: int = _ctf_node.team_of(slot)
	var enemy: int = 1 - team
	var me: Vector2 = player.global_position
	if _ctf_node.carried_flag_of(slot) != -1:
		return _ctf_node.base_rect(team).get_center()
	var chased: int = int(_ctf_node.carrier[team])
	if chased != -1 and chased < rm._players.size() and _alive(rm._players[chased]):
		_target = rm._players[chased] as Node2D
		return (rm._players[chased] as Node2D).global_position
	if int(_ctf_node.state[team]) == _ctf_node.DROPPED:
		return _ctf_node.flag_position[team]
	var mates: Array[int] = []
	for o in rm._players.size():
		if _ctf_node.team_of(o) == team and rm._players[o] != null and _alive(rm._players[o]):
			mates.append(o)
	mates.sort()
	if mates.size() > 1 and mates[0] == slot:
		return _ctf_node.home_position(team)
	var ours: int = int(_ctf_node.carrier[enemy])
	if ours != -1 and ours != slot and ours < rm._players.size() and _alive(rm._players[ours]):
		return _ctf_node.base_rect(team).get_center()
	return _ctf_node.flag_position[enemy]

## Not "it" in Hot Potato: step away from "it" along the ground the bot can
## trust. `goal` is where the vault heads.
func _keep_away_goal() -> Vector2:
	var me: Vector2 = player.global_position
	var it_at: Vector2 = _keep_away_from.global_position
	if me.distance_to(it_at) >= KEEP_AWAY_FROM_IT:
		return me
	var side: float = signf(me.x - it_at.x) if me.x != it_at.x else 1.0
	var away: float = _safe_side(side)
	if away == 0.0:
		away = _safe_side(-side)
		# Ground only towards "it": hold the place rather than run into it.
		if away != 0.0 and signf(away) != side:
			return me
	return Vector2(me.x + away * FLEE_DISTANCE, me.y) if away != 0.0 else me

# --- Choosing a goal -------------------------------------------------------------

func _choose_goal() -> void:
	_read_mode()
	var was_chopping: Node2D = _target if mode == "attack" and _target != null and _target.get_script() == BreakableWallScript else null
	var me: Vector2 = player.global_position
	var enemy: Node2D = _nearest_enemy()
	var enemy_distance: float = me.distance_to(enemy.global_position) if enemy != null else INF
	var pickup: Node2D = _nearest_pickup()
	var pickup_distance: float = me.distance_to(pickup.global_position) if pickup != null else INF
	# #1267: which pickup to chase. A hurt bot takes a health pack that is worth
	# the detour; otherwise the pickaxe rule looks at the nearest WEAPON, so a
	# nearer pack never switches the weapon hunt off.
	var in_detour: bool = pickup != null and pickup_distance < enemy_distance * PICKUP_DETOUR * float(skill()["pickup"])
	var chase_pickup: Node2D = null
	if pickup != null and _is_health_pack(pickup) and in_detour:
		chase_pickup = pickup
	elif _holds_pickaxe() or _holds_weak_weapon():
		chase_pickup = pickup if pickup != null and not _is_health_pack(pickup) else _nearest_pickup(true)
	elif in_detour:
		chase_pickup = pickup
	var lava_close: bool = _lava_worry()
	_pad_target_was = _pad_target if _pad_route else null
	_pad_target = null
	_pad_route = false
	# Out from under a rock, out of a hazard's margin, off ground giving way
	# or ground that will not last: before anything else (issue #176).
	var escape: Vector2 = _escape_goal()
	if escape != Vector2.INF and not lava_close:
		mode = "flee"
		_target = null
		goal = escape
		return
	if _keep_away_from != null and not lava_close:
		mode = "move"
		_target = null
		goal = _keep_away_goal()
		return
	if enemy != null and enemy_distance < _reach() * lerpf(CLOSE_FRACTION, CLOSE_FRACTION_AGGRESSIVE, _aggression) and not lava_close:
		# Too close to swing fast: a short lever moves the head slowly, and
		# a slow head does no damage. Step back out to a swinging distance,
		# unless there is no ground that way, or not enough of it.
		var away: float = _safe_side(signf(me.x - enemy.global_position.x) if me.x != enemy.global_position.x else 1.0)
		if away != 0.0 and _edge_room(away, BACK_OFF_DISTANCE + EDGE_KEEP) >= BACK_OFF_DISTANCE + EDGE_KEEP:
			mode = "back"
			_target = enemy
			goal = Vector2(me.x + away * BACK_OFF_DISTANCE, me.y)
			return
	# A swing throws the body back, away from the target: with an edge close
	# behind, the bot presses in towards the target instead (issue #176).
	var behind: float = -signf(enemy.global_position.x - me.x) if enemy != null and enemy.global_position.x != me.x else 0.0
	var room_behind: bool = behind == 0.0 or _edge_room(behind, ATTACK_EDGE_ROOM) >= ATTACK_EDGE_ROOM
	# Issue #302: nor does it close on a rival with a drop right past it: the
	# swing's throw carries the bot over the rival and off the stage. It holds
	# off until the rival comes away from the edge.
	# Carried towards the rival at speed, the bot wants that much more ground
	# past it: a rival 190 px from a drop still got the bot thrown over it (#476).
	var carried: float = 0.0
	var body := player as RigidBody2D
	if enemy != null and body != null:
		var closing: float = body.linear_velocity.x * signf(enemy.global_position.x - me.x)
		if closing > OVERSHOOT_SPEED:
			carried = closing * MOMENTUM_SEC
	var drop_beyond: bool = enemy != null and enemy.global_position.x != me.x \
			and _edge_room(signf(enemy.global_position.x - me.x), absf(enemy.global_position.x - me.x) + EDGE_BEYOND_ROOM + carried) \
			< absf(enemy.global_position.x - me.x) + EDGE_BEYOND_ROOM + carried
	var holding_off: bool = enemy != null and enemy_distance <= _reach() + BODY_RADIUS * 3.0 and drop_beyond and not lava_close and room_behind
	if not holding_off:
		_holdoff_since = -1.0
	elif _clock < _holdoff_skip_until:
		holding_off = false
	elif _holdoff_since < 0.0:
		_holdoff_since = _clock
	elif _clock - _holdoff_since > HOLDOFF_MAX_SEC:
		# A rival that never comes away from its edge (stuck on a pad, say):
		# waiting on it for good ends no round (#409).
		_holdoff_since = -1.0
		_holdoff_skip_until = _clock + HOLDOFF_SKIP_SEC
		holding_off = false
	if holding_off:
		mode = "move"
		_target = enemy
		goal = me
		return
	var shunned: bool = enemy != null and float(_shunned.get(enemy.get_instance_id(), -1.0)) > _clock
	if enemy != null and not shunned and enemy_distance <= _reach() + BODY_RADIUS * lerpf(1.0, ENGAGE_AGGRESSIVE, _aggression) and not lava_close and room_behind:
		if mode != "attack":
			_phase = 0
			_phase_left = react_sec(SWING_SEC)
		mode = "attack"
		_target = enemy
		goal = enemy.global_position
		return
	mode = "move"
	_target = null
	if _soccer_node != null and _soccer_node.ball != null and is_instance_valid(_soccer_node.ball):
		goal = _soccer_goal()
	elif _ctf_node != null:
		goal = _ctf_goal()
	elif _hill_node != null:
		if not _in_hill(player, HILL_HOLD_FRACTION):
			goal = _hill_node.hill_position
		elif enemy != null and _hill_rival_inside:
			_target = enemy
			goal = enemy.global_position
		else:
			goal = me
	elif chase_pickup != null:
		goal = chase_pickup.global_position
		var gap: float = me.distance_to(goal)
		# The stall clock only runs while the bot is actually on its way: a fight,
		# a flee, a pad route or a way round (detours that lead away from the
		# pickup at first) start it again.
		var resumed: bool = _clock - _chase_seen_at > THINK_SEC * 2.0 or is_instance_valid(_pad_target_was) \
				or _travel_side() * signf(goal.x - me.x) < 0.0
		_chase_seen_at = _clock
		if chase_pickup != _chasing:
			_chasing = chase_pickup
			_chase_since = _clock
			_chase_closest = gap
			_chase_gained_at = _clock
		else:
			if resumed:
				_chase_closest = gap
				_chase_gained_at = _clock
			if _clock - _chase_since > PICKUP_GIVE_UP_SEC or _clock - _chase_gained_at > PICKUP_STALL_SEC:
				_ignored_pickups[chase_pickup.get_instance_id()] = _clock + PICKUP_IGNORE_SEC
				_chasing = null
			elif gap < _chase_closest - PICKUP_GAIN:
				_chase_closest = gap
				_chase_gained_at = _clock
	elif enemy != null:
		_chasing = null
		_target = enemy
		goal = enemy.global_position
	else:
		goal = me
	var wall: Node2D = null if lava_close else _blocking_wall()
	if wall != null:
		var wall_side: float = signf(wall.global_position.x - me.x)
		var face: float = absf(wall.global_position.x - me.x) - (wall.get("size") as Vector2).x * 0.5
		var stand_off: float = _reach() * WALL_STAND_OFF
		if face < stand_off * 0.7 and _edge_room(-wall_side, stand_off - face + EDGE_KEEP) >= stand_off - face + EDGE_KEEP:
			mode = "back"
			_target = wall
			goal = Vector2(me.x - wall_side * (stand_off - face), me.y)
			return
		if face > stand_off * 1.25:
			mode = "move"
			_target = null
			goal = Vector2(wall.global_position.x - wall_side * ((wall.get("size") as Vector2).x * 0.5 + stand_off), me.y)
			return
		if was_chopping != wall:
			_phase = 0
			_phase_left = react_sec(SWING_SEC)
		mode = "attack"
		_target = wall
		goal = wall.global_position
	elif lava_close:
		goal = Vector2(goal.x, minf(goal.y, me.y - 300.0))
	elif _take_route():
		pass
	elif goal.y < me.y - PAD_CLIMB:
		var pad: Vector2 = _pad_towards(goal)
		if pad != Vector2.INF:
			_pad_route = true
			goal = pad

## The standing breakable wall in the way of `goal` that the bot is up against
## and cannot get past, or null (#409): same height, between the bot and the
## goal, within a weapon's reach, and the bot has stopped making headway (or is
## already chopping it).
func _blocking_wall() -> Node2D:
	var me: Vector2 = player.global_position
	var stalled: bool = _progress_left < STUCK_SEC - WALL_BLOCKED_SEC or _edge_wait >= WALL_BLOCKED_SEC
	for wall: Node2D in _walls:
		if not is_instance_valid(wall) or not wall.is_inside_tree() or not _alive(wall):
			continue
		if float(_shunned.get(wall.get_instance_id(), -1.0)) > _clock:
			continue
		var size: Vector2 = wall.get("size")
		var to_wall: float = wall.global_position.x - me.x
		if to_wall == 0.0 or signf(goal.x - wall.global_position.x) != signf(to_wall):
			continue
		if absf(to_wall) - size.x * 0.5 > _reach() or absf(wall.global_position.y - me.y) > size.y * 0.5 + BODY_RADIUS:
			continue
		if stalled or wall == _wall_target:
			_wall_target = wall
			return wall
	return null

## Issue #302: 0 with FIELD_FULL or more rivals alive, 1 with one left, and
## in between as they dwindle: the fewer rivals, the less the bot hesitates,
## the closer it fights and the faster it chops.
func _aggression_now() -> float:
	var rivals: int = 0
	for other: Node in player.get_tree().get_nodes_in_group("players"):
		if other == player or not _alive(other):
			continue
		if player.has_method("is_teammate") and player.is_teammate(other):
			continue
		rivals += 1
	if rivals == 0:
		return 0.0
	return clampf(float(FIELD_FULL - rivals) / float(FIELD_FULL - 1), 0.0, 1.0)

## The nearest player the bot can walk to (issue #176), or failing that the
## nearest at all: it waits at the edge for that one.
func _nearest_enemy() -> Node2D:
	var best: Node2D = null
	var best_cost: float = INF
	var walkable: Node2D = null
	var walkable_cost: float = INF
	var current: Node2D = null
	var current_cost: float = INF
	var current_walkable: bool = false
	for other: Node in player.get_tree().get_nodes_in_group("players"):
		if other == player or not _alive(other):
			continue
		# Issue #236: never a teammate in a Teams match.
		if player.has_method("is_teammate") and player.is_teammate(other):
			continue
		# King of the Hill: fight whoever is in the hill before anyone else.
		if _hill_rival_inside and not _in_hill(other as Node2D):
			continue
		var at: Vector2 = (other as Node2D).global_position
		var cost: float = _hunt_cost(at)
		# Only asked where the answer is used: the hunted rival, or one cheaper
		# than the best walkable so far (the walk check casts many rays).
		var reachable: bool = (other == _target or cost < walkable_cost) and _walkable_to(at.x)
		if other == _target:
			current = other as Node2D
			current_cost = cost
			current_walkable = reachable
		if cost < best_cost:
			best_cost = cost
			best = other as Node2D
		if cost < walkable_cost and reachable:
			walkable_cost = cost
			walkable = other as Node2D
	var pick: Node2D = walkable if walkable != null else best
	var pick_cost: float = walkable_cost if walkable != null else best_cost
	# Stick with the rival being hunted unless another is clearly better
	# (issue #302): swapping on every think tick is dithering.
	if current != null and current != pick and (current_walkable or walkable == null) \
			and pick_cost > current_cost * RETARGET_RATIO:
		return current
	return pick

## How costly a rival at `at` is to hunt (issue #302): the distance, plus
## extra for every pixel it is up above what a vault can reach.
func _hunt_cost(at: Vector2) -> float:
	var above: float = maxf(player.global_position.y - at.y - FREE_CLIMB, 0.0)
	return player.global_position.distance_to(at) + above * CLIMB_COST

## The nearest pickup with solid ground under it and either side of it: one
## over open air, a hazard, a pad or ground that will not last is bait.
func _nearest_pickup(skip_packs: bool = false) -> Node2D:
	var best: Node2D = null
	var best_distance: float = INF
	for pickup: Node in player.get_tree().get_nodes_in_group("pickups"):
		if not is_instance_valid(pickup) or pickup.is_queued_for_deletion() or not pickup.is_inside_tree():
			continue
		if float(_ignored_pickups.get(pickup.get_instance_id(), -1.0)) > _clock:
			continue
		if _same_weapon_as_held(pickup):
			continue # a weapon it already holds gains nothing (#1007)
		if (_holds_pickaxe() or _holds_weak_weapon()) and _is_weak_weapon(pickup):
			continue # not worth trading for (#1299)
		if _is_health_pack(pickup) and (skip_packs or float(player.get("damage")) <= 0.0):
			continue # a health pack gains an unhurt bot nothing, and `skip_packs` wants weapons only (#1267)
		var at: Vector2 = (pickup as Node2D).global_position
		var d: float = player.global_position.distance_to(at)
		if d < best_distance and _footing(at) == FOOT_SOLID and _footing(at + Vector2(EDGE_KEEP, 0.0)) == FOOT_SOLID \
				and _footing(at - Vector2(EDGE_KEEP, 0.0)) == FOOT_SOLID and _walkable_to(at.x):
			best_distance = d
			best = pickup
	return best

## Issue #1267: a health pack, which is never the weapon upgrade a bot holding
## the pickaxe is looking for.
func _is_health_pack(pickup: Node) -> bool:
	return pickup.get("is_health_pack") == true

## Issue #1299: the weapons a bot lands with. Measured over 48 Summit Stock
## rounds, the pickaxe did most of the damage, the dagger, boomstick and
## fishing rod landed well, and every other weapon (axe, sword, staff, shield,
## umbrella...) landed about a fifth as much per second. A bot trading the
## pickaxe for one took 35 to 45 s per KO instead of 30. A bot holding the
## pickaxe passes over pickups of any other weapon, and a bot holding one
## hunts a replacement as a pickaxe bot does.
const GOOD_WEAPONS: PackedStringArray = ["pickaxe", "boomstick", "dagger", "fishing_rod"]

## True when the bot itself holds one of the other weapons: it hunts a replacement as a bot
## holding the pickaxe does.
func _holds_weak_weapon() -> bool:
	var stats: Variant = player.get("weapon_stats")
	return stats is Resource and not GOOD_WEAPONS.has((stats as Resource).resource_path.get_file().get_basename())

func _is_weak_weapon(pickup: Node) -> bool:
	var offered: Variant = pickup.get("weapon_stats")
	if not (offered is Resource):
		return false
	return not GOOD_WEAPONS.has((offered as Resource).resource_path.get_file().get_basename())

## Issue #1007: true when the pickup carries the weapon the bot already holds.
func _same_weapon_as_held(pickup: Node) -> bool:
	var held: Variant = player.get("weapon_stats")
	var offered: Variant = pickup.get("weapon_stats")
	if not (held is Resource) or not (offered is Resource):
		return false
	var path: String = (held as Resource).resource_path
	return path != "" and path == (offered as Resource).resource_path

func _alive(node: Variant) -> bool:
	if node == null or not is_instance_valid(node):
		return false
	var n: Node = node as Node
	if n.get_script() == BreakableWallScript:
		return n.is_inside_tree() and bool(n.call("is_solid"))
	return n.is_inside_tree() and bool(n.get("alive"))

func _holds_shield() -> bool:
	var stats: Variant = player.get("weapon_stats")
	return stats is Resource and (stats as Resource).get("special") == &"shield"

func _holds_pickaxe() -> bool:
	var stats: Variant = player.get("weapon_stats")
	return not (stats is Resource) or (stats as Resource).resource_path == PICKAXE_PATH

func _stat(key: String, fallback: float) -> float:
	var stats: Variant = player.get("weapon_stats")
	if stats is Resource:
		var value: Variant = (stats as Resource).get(key)
		if value != null:
			return float(value)
	return fallback

func _reach() -> float:
	return _stat("max_reach", 150.0)

func _min_reach() -> float:
	return _stat("min_reach", 20.0)

## The input length that asks for `reach` pixels (Player maps 0..1 onto
## min_reach..max_reach).
func _length_for(reach: float) -> float:
	var span: float = maxf(_reach() - _min_reach(), 1.0)
	return clampf((reach - _min_reach()) / span, 0.05, 1.0)

# --- Hooks (issue #632) ----------------------------------------------------------

## A bot holding the fishing rod or the grapple fires the hook on purpose, the
## way a phone does: a flick (the drag let go for a few ticks, then straight
## out to full length), then the drag held while the hook is out so it reels
## (rod) or zips (grapple).
const HOOK_ARM_TICKS: int = 3
const HOOK_FLICK_TICKS: int = 2
## Ticks a stuck or reeling hook is held before the bot may let it go (#1296).
const HOOK_LET_GO_TICKS: int = 12
## Ticks a stuck or reeling hook is held at most before the bot lets it go (#1296).
const HOOK_MAX_HOLD_TICKS: int = 120
## A platform with open space this far under its top is thin (#1296): a push
## planted on it sends the head no more than THIN_PUSH_DEPTH past its top.
const THIN_PROBE: float = 30.0
const THIN_PUSH_DEPTH: float = 16.0
## Half the width the thin test checks under the planted head (#1296).
const THIN_FOOTPRINT: float = 10.0
## The rod casts at a rival within this fraction of its launch range.
const ROD_RANGE_FRACTION: float = 0.8
## The grapple fires at a rival or a wall within this fraction of its range.
const GRAPPLE_RANGE_FRACTION: float = 0.9
## Nearer than this a rival is left to the weapon.
const ROD_MIN_RANGE: float = 100.0
## Past melee reach plus this a rival is worth zipping to.
const ZIP_MELEE_MARGIN: float = 60.0
## A rival (or wall) steeper than this (rise over run) is not cast at.
const HOOK_MAX_SLOPE: float = 0.6
## Seconds between casts, so bots do not spam them.
const ROD_COOLDOWN_SEC: float = 3.0
const GRAPPLE_COOLDOWN_SEC: float = 2.5
## A goal this far above the bot is a climb for the grapple.
const GRAPPLE_CLIMB_MIN: float = 150.0
## The drag is let go once the hook is this close past melee reach.
const HOOK_RELEASE_MARGIN: float = 30.0

var _hook_cd: float = 0.0
var _hook_phase: int = 0
var _hook_ticks: int = 0
var _hook_aim: Vector2 = Vector2.RIGHT
## Ticks the live hook has been stuck or reeling, and whether the bot let it go (#1296).
var _hook_held_ticks: int = 0
var _hook_let_go: bool = false

## The input for this tick while the bot works a hook, or Vector2.INF when
## it has no say and the usual behaviour runs.
func _hook_drive(delta: float) -> Vector2:
	_hook_cd = maxf(_hook_cd - delta, 0.0)
	var stats: Variant = player.get("weapon_stats")
	var special: Variant = (stats as Resource).get("special") if stats is Resource else null
	var throws: bool = special == &"boomerang"
	if not (special == &"grapple" or throws) or not player.has_method("launched_hook"):
		_hook_phase = 0
		return Vector2.INF
	var hook: Node2D = player.launched_hook()
	if hook != null and not throws:
		_hook_phase = 2
		# Hold the drag only while the hook flies or is doing its job (stuck
		# or reeling); let go (no input) once the zip or reel has closed in, or
		# has hauled for HOOK_MAX_HOLD_TICKS without, and rest until the hook is
		# home (#1296). A hook coming home that the bot did not let go of leaves
		# it to swing and move as usual.
		if hook.is_going_home():
			# Let go on purpose, the bot rests until the hook is home (#1296): a
			# vault's aim-then-push right after reads as a flick, which recalls
			# the homing hook and casts a new one past the bot's cooldown.
			return Vector2.ZERO if _hook_let_go else Vector2.INF
		if hook.is_stuck() or hook.is_reeling():
			_hook_held_ticks += 1
			# Also once a stuck hook's haul has had HOOK_MAX_HOLD_TICKS and not
			# brought the bot in (#1296): a hook stuck past Summit's tower lip held
			# a bot on the tower, input pinned to the cast, for over a minute. Not a
			# reel (the fishing rod's), which may take longer to bring a rival in.
			if (_hook_held_ticks >= HOOK_LET_GO_TICKS \
					and player.global_position.distance_to(hook.global_position) <= _reach() + HOOK_RELEASE_MARGIN) \
					or (hook.is_stuck() and _hook_held_ticks >= HOOK_MAX_HOLD_TICKS):
				# Let go with no input (#1296): any other input holds the drag,
				# and a bot that went straight back to vaulting stayed tied to a
				# hook stuck in the floor beside it for the rest of the round. Not
				# on the tick it sticks: one just past reach still zips first.
				_hook_let_go = true
				return Vector2.ZERO
		return _hook_aim
	_hook_let_go = false
	_hook_held_ticks = 0
	if _hook_phase == 2:
		_hook_phase = 0
	if _hook_phase == 1:
		_hook_ticks += 1
		if _hook_ticks <= HOOK_ARM_TICKS:
			return Vector2.ZERO
		if _hook_ticks <= HOOK_ARM_TICKS + HOOK_FLICK_TICKS:
			return _hook_aim
		_hook_phase = 0
		return Vector2.INF
	if _hook_cd > 0.0 or not player.special_ready():
		return Vector2.INF
	var aim: Vector2 = _boomerang_aim_now() if throws else _hook_aim_now()
	if aim == Vector2.INF:
		return Vector2.INF
	_hook_aim = aim
	_hook_phase = 1
	_hook_ticks = 0
	var reels: bool = bool((stats as Resource).get("hook_reels_players"))
	_hook_cd = hook_cooldown_sec(reels)
	return Vector2.ZERO

## Seconds between hook casts on this bot's level: the rod's or the grapple's.
func hook_cooldown_sec(reels: bool) -> float:
	return react_sec(ROD_COOLDOWN_SEC if reels else GRAPPLE_COOLDOWN_SEC)

## Issue #932: the boomerang's flick aim at the current target, or Vector2.INF.
## A living rival (never a teammate) within BOOMERANG_RANGE_FRACTION of the
## launch range and past melee reach, in a gentle line of sight; no drop
## correction, it flies straight.
const BOOMERANG_RANGE_FRACTION: float = 0.8
func _boomerang_aim_now() -> Vector2:
	if not (_alive(_target) and _target.is_in_group("players")):
		return Vector2.INF
	if player.has_method("is_teammate") and player.is_teammate(_target):
		return Vector2.INF
	var me: Vector2 = player.global_position
	var to: Vector2 = _target.global_position - me
	var dist: float = to.length()
	if dist > _stat("launch_range", 0.0) * BOOMERANG_RANGE_FRACTION or dist <= _reach() + ZIP_MELEE_MARGIN:
		return Vector2.INF
	if absf(to.y) > HOOK_MAX_SLOPE * absf(to.x) + 40.0 or _ray_hits(me, _target.global_position):
		return Vector2.INF
	return to.normalized()

## Where to flick, as a unit vector (aimed a little high for the hook's arc),
## or Vector2.INF when nothing is worth a cast now.
func _hook_aim_now() -> Vector2:
	var reels: bool = bool((player.get("weapon_stats") as Resource).get("hook_reels_players"))
	var launch_range: float = _stat("launch_range", 0.0)
	var me: Vector2 = player.global_position
	if _alive(_target) and _target.is_in_group("players"):
		var to: Vector2 = _target.global_position - me
		var dist: float = to.length()
		var in_range: bool
		if reels:
			in_range = dist <= launch_range * ROD_RANGE_FRACTION and dist >= ROD_MIN_RANGE
		else:
			in_range = dist <= launch_range * GRAPPLE_RANGE_FRACTION and dist > _reach() + ZIP_MELEE_MARGIN
		if in_range and absf(to.y) <= HOOK_MAX_SLOPE * absf(to.x) + 40.0 \
				and not _ray_hits(me, _target.global_position):
			var speed: float = maxf(_stat("projectile_speed", 1000.0), 1.0)
			var t: float = dist / speed
			var drop: float = 0.5 * _stat("projectile_gravity", 0.0) * t * t
			return (to + Vector2(0.0, -drop)).normalized()
	if not reels and mode != "attack" and goal != Vector2.INF \
			and goal.y < me.y - GRAPPLE_CLIMB_MIN and me.distance_to(goal) <= launch_range * GRAPPLE_RANGE_FRACTION:
		# A goal above and out of reach: zip to the wall face the way to it meets.
		var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
		var query := PhysicsRayQueryParameters2D.create(me, goal, LAYER_WORLD, _player_rids())
		var hit: Dictionary = space.intersect_ray(query)
		if not hit.is_empty() and absf((hit["normal"] as Vector2).x) > 0.7 \
				and (hit["position"] as Vector2).y < me.y - 60.0:
			return ((hit["position"] as Vector2) - me).normalized()
	return Vector2.INF

# --- Fighting ------------------------------------------------------------------

## Chop down through the target from above, swing back up, repeat. The
## wind-up side is whichever side of the line to the target is up.
func _swing(delta: float) -> Vector2:
	var to_target: Vector2 = _target.global_position - player.global_position
	# A wall has no body to chop through: an overhead sweep from behind and above
	# to the wall's face brings the head into it fast and across it (#409).
	if _target.get_script() == BreakableWallScript:
		var wall_up: float = -1.0 if to_target.x >= 0.0 else 1.0
		_phase_left -= delta
		if _phase_left <= 0.0:
			_phase = 1 - _phase
			_phase_left = wall_chop_sec(_phase == 1)
		var sweep: float = WALL_SWEEP_BACK if _phase == 0 else WALL_SWEEP_FRONT
		var face_reach: float = absf(to_target.x) - (_target.get("size") as Vector2).x * 0.5 + WALL_SWEEP_PAST
		return Vector2.RIGHT.rotated(to_target.angle() + wall_up * sweep) * (_length_for(face_reach) if _phase == 1 else WALL_SWEEP_WIND_UP)
	var base: float = to_target.angle()
	# Screen y points down, so "up" is towards negative angles on the right
	# and towards positive ones on the left.
	var up_side: float = -1.0 if to_target.x >= 0.0 else 1.0
	# Issue #302: with a drop just past the rival, a hard chop that plants the
	# head throws the bot over it and off the stage: a short, gentle one.
	var gentle: bool = to_target.x != 0.0 \
			and _edge_room(signf(to_target.x), absf(to_target.x) + GENTLE_EDGE_ROOM) < absf(to_target.x) + GENTLE_EDGE_ROOM
	var above: float = SWING_ABOVE_GENTLE if gentle else SWING_ABOVE
	var below: float = SWING_BELOW_GENTLE if gentle else SWING_BELOW
	_phase_left -= delta
	if _phase_left <= 0.0:
		_phase = 1 - _phase
		_phase_left = react_sec(SWING_SEC_GENTLE if gentle else lerpf(SWING_SEC, SWING_SEC_AGGRESSIVE, _aggression))
	var angle: float = base + up_side * above if _phase == 0 else base - up_side * below
	var wanted: float = to_target.length() + STRIKE_REACH_OFFSET
	# Issue #302: a head pinned against the rival or the floor and pushed on
	# vaults the body over it. Once it is held short of where it was sent
	# (not just lagging in a swing), ease off to where it is.
	if player.has_method("weapon_head_position") and delta > 0.0:
		var head: Vector2 = player.weapon_head_position()
		var speed: float = head.distance_to(_last_head) / delta
		_last_head = head
		_swing_frame = Engine.get_physics_frames()
		var actual: float = player.global_position.distance_to(head)
		if actual < wanted - BLOCKED_GAP and speed < BLOCKED_SPEED:
			wanted = maxf(actual, _min_reach())
	var length: float = _length_for(wanted)
	return Vector2.RIGHT.rotated(angle) * length * _edge_swing_scale(to_target.length())

## Issue #423: a swing's head-plant throws the bot 500 px/s or more, and a bot
## already carried towards a drop is thrown over it. Softer the nearer that
## edge is (less what its speed carries it); 1.0 with EDGE_SWING_ROOM to spare, or the target in strike reach.
func _edge_swing_scale(target_distance: float) -> float:
	var body := player as RigidBody2D
	if body == null or target_distance + STRIKE_REACH_OFFSET <= _reach():
		return 1.0
	if absf(body.linear_velocity.x) <= EDGE_SWING_SPEED:
		return 1.0
	var side: float = signf(body.linear_velocity.x)
	var carry: float = absf(body.linear_velocity.x) * MOMENTUM_SEC
	# Issue #1309: an edge a desperate bot may drop off (see `_safe_way_off`) is
	# no cliff to soften the swing for.
	var room: float = _edge_room(side, EDGE_SWING_ROOM + carry, false, _desperate()) - carry
	return clampf(room / EDGE_SWING_ROOM, EDGE_SWING_MIN, 1.0)

## Issue #302: a swing's head-plant can throw the bot over its rival and on
## towards an edge. Carried towards one faster than it can stop, it plants the
## head ahead of itself, down and forward, and pushes: the throw goes back.
func _brake() -> Vector2:
	var body := player as RigidBody2D
	if body == null:
		return Vector2.ZERO
	var side: float = signf(body.linear_velocity.x)
	if side == 0.0 or absf(body.linear_velocity.x) < BRAKE_SPEED:
		return Vector2.ZERO
	var ahead: float = BRAKE_ROOM + absf(body.linear_velocity.x) * MOMENTUM_SEC
	# Carried over the rival's head is as bad as carried over an edge.
	var to_rival: float = (_target.global_position.x - player.global_position.x) * side
	var overshooting: bool = to_rival > -BODY_RADIUS and to_rival < absf(body.linear_velocity.x) * MOMENTUM_SEC \
			and absf(body.linear_velocity.x) > BRAKE_SPEED
	# Issue #1309: nor brake for an edge a desperate bot may drop off.
	if not overshooting and _edge_room(side, ahead, false, _desperate()) >= ahead:
		return Vector2.ZERO
	var dir := Vector2(side * 0.5, 0.87).normalized()
	if not _floor_hit(player.global_position, player.global_position + dir * (_reach() + ANCHOR_SLACK)):
		return dir * AIR_LENGTH
	return dir * (PICKAXE_PUSH_LENGTH if _holds_pickaxe() else 1.0)

## Issue #1299: a bot held nearly still off the ground, its own weapon head
## resting on terrain, is propped on that head, not thrown: a heavy head (the
## axe, the staff's long pole) holds the body up past the AIRBORNE_GAP ray.
## Under this speed (px/s)...
const PROPPED_SPEED: float = 60.0
## ...for this long (s), the bot counts as propped and swings.
const PROPPED_SEC: float = 0.25
## Over this speed (px/s) a propped bot is thrown again: its own swing jolts the
## body less than that, and a #302 head-plant throw is 500 px/s or more.
const THROWN_SPEED: float = 300.0
## Radius (px) round the weapon head point within which terrain counts as the
## head resting on it. The point is the haft's anchor; the axe's blade reaches
## about 25 px past it, so a blade hooked over a ledge's corner still counts.
const PLANT_RADIUS: float = 30.0
## How far the contact's surface must face up for the head to rest on it: the
## normal's upward part at least this (0.5: within 60 degrees of straight up).
## Floors, ledge tops and corners count; a wall beside the head does not.
const PLANT_FACING_UP: float = 0.5
## A propped bot that moves this far (px) from where it was propped has been
## knocked off its prop, however slowly, and holds again (#302).
const PROP_DRIFT: float = 48.0
## On the ground this long in a row (s), a bot is no longer propped: a chop that
## dips the body into the ground ray for a tick or two keeps the latch, a landing
## does not (#1299 review).
const PROP_GROUNDED_SEC: float = 0.15
## Slack (px) past two body radii for a fighter under the bot to count as one it
## is perched on, not one it is merely propped above. Under means its centre at
## least a body radius lower: one touching from the side is not under.
const PERCH_SLACK: float = 6.0
## Seconds the bot has been nearly still with its head planted, towards PROPPED_SEC.
var _prop_wait_sec: float = 0.0
## Seconds a propped bot has been on the ground, towards PROP_GROUNDED_SEC.
var _prop_grounded_sec: float = 0.0
## True from PROPPED_SEC still on a planted head until the bot drifts PROP_DRIFT
## from `_prop_at`, is thrown, ends up perched on a fighter, stays grounded,
## stops attacking or dies (#1299). Kept by `_track_prop`. A new target does not
## end it: the prop is the bot's own body on its head, whoever it fights.
var _propped: bool = false
## Where the bot was when it latched `_propped`.
var _prop_at: Vector2 = Vector2.ZERO
## The PLANT_RADIUS circle `_head_planted` queries with, made once.
var _plant_shape: CircleShape2D = null

## Issue #1299: keeps the propped latch every tick, before any drive in `think`
## can return early, so a landing or a throw is never missed while
## the shield, brake or a dodge takes a tick. Only a planted head props a bot: a
## body hanging still in an updraft, or perched on a rival, is not propped. Once
## propped, the bot's own swing lifting the head does not end it; leaving the
## place it was propped does.
func _track_prop(delta: float) -> void:
	var body := player as RigidBody2D
	if mode != "attack" or not _alive(_target) or body == null:
		_clear_propped()
		return
	var me: Vector2 = player.global_position
	if _ray_hits(me, me + Vector2(0.0, BODY_RADIUS + AIRBORNE_GAP)):
		_prop_wait_sec = 0.0
		if _propped:
			_prop_grounded_sec += delta
			if _prop_grounded_sec >= PROP_GROUNDED_SEC:
				_clear_propped()
		return
	_prop_grounded_sec = 0.0
	var speed: float = body.linear_velocity.length()
	if _propped:
		if speed > THROWN_SPEED or me.distance_to(_prop_at) > PROP_DRIFT or _perched_on_fighter():
			_clear_propped()
	elif speed < PROPPED_SPEED and _head_planted() and not _perched_on_fighter():
		_prop_wait_sec += delta
		if _prop_wait_sec >= PROPPED_SEC:
			_propped = true
			_prop_at = me
	else:
		_prop_wait_sec = 0.0
	# The swing reads head speed from _last_head. When it did not run last tick
	# (the latch was just set, or another drive took the tick), start the reading
	# from here, so the first push on the planted head is eased off, not a
	# full-length vault on it (#302, #1299 review).
	if _propped and _swing_frame != Engine.get_physics_frames() - 1 and player.has_method("weapon_head_position"):
		_last_head = player.weapon_head_position()

## Issue #302: a bot thrown off the ground mid-fight, by its own swing or a
## vault over the rival's head, stops swinging: every push it makes in the air
## only speeds it on its way over the rival. It holds the head short and low
## behind, ready to plant on landing. Issue #1299: unless it is propped (see
## `_track_prop`): holding short and low kept a propped bot propped, and it
## never swung again.
func _hold_in_air() -> Vector2:
	var me: Vector2 = player.global_position
	if _propped or _ray_hits(me, me + Vector2(0.0, BODY_RADIUS + AIRBORNE_GAP)):
		return Vector2.ZERO
	var side: float = signf(_target.global_position.x - me.x)
	return Vector2(-side * 0.5, 1.0).normalized() * AIR_LENGTH

## Issue #1299: whether the bot's weapon head rests on terrain: within
## PLANT_RADIUS of the head point there is terrain whose surface there faces up
## (PLANT_FACING_UP), the head no higher than the body. A rigid body in the way
## (the ball, a falling rock) is skipped, and the terrain behind it is looked at.
func _head_planted() -> bool:
	if not player.has_method("weapon_head_position"):
		return false
	var head: Vector2 = player.weapon_head_position()
	# Mid weapon swap the head point is the body's own centre: no head to plant.
	if head.y < player.global_position.y or head.is_equal_approx(player.global_position):
		return false
	if _plant_shape == null:
		_plant_shape = CircleShape2D.new()
		_plant_shape.radius = PLANT_RADIUS
	var query := PhysicsShapeQueryParameters2D.new()
	query.shape = _plant_shape
	query.transform = Transform2D(0.0, head)
	query.collision_mask = LAYER_WORLD
	var exclude: Array[RID] = _player_rids().duplicate()
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	for _try in 3:
		query.exclude = exclude
		var info: Dictionary = space.get_rest_info(query)
		if info.is_empty():
			return false
		if instance_from_id(int(info.get("collider_id", 0))) is RigidBody2D:
			exclude.append(info.get("rid"))
			continue
		return (info.get("normal", Vector2.ZERO) as Vector2).y <= -PLANT_FACING_UP
	return false

## Issue #1299: whether another living fighter is right under the bot, touching
## it: a bot perched there is not propped (a chop down from it vaults it over, #302).
func _perched_on_fighter() -> bool:
	var me: Vector2 = player.global_position
	for other: Node in player.get_tree().get_nodes_in_group("players"):
		if other == player or not (other is Node2D) or not _alive(other):
			continue
		var at: Vector2 = (other as Node2D).global_position - me
		if at.y >= BODY_RADIUS and at.length() < BODY_RADIUS * 2.0 + PERCH_SLACK:
			return true
	return false

func _clear_propped() -> void:
	_prop_wait_sec = 0.0
	_prop_grounded_sec = 0.0
	_propped = false

## Issue #915: a bot holding the umbrella, airborne with no ground in the
## AIRBORNE_GAP ray and falling faster than the open canopy allows, aims the
## head up (canopy open) and leans it towards its goal so it drifts that way.
## Vector2.INF when it has no say: any other weapon, on the ground, or not
## falling that fast.
const CANOPY_FALL_FROM: float = 60.0
var _canopy_up: bool = false
func _umbrella_drive() -> Vector2:
	if not _holds_umbrella():
		return Vector2.INF
	# Latched: once the canopy is up it stays up until the fall ends, so the
	# bot's own swing does not close it as the speed drops under the cap.
	var vy: float = player.linear_velocity.y
	if vy <= (0.0 if _canopy_up else CANOPY_FALL_FROM):
		_canopy_up = false
		return _canopy_block_drive()
	var me: Vector2 = player.global_position
	if _ray_hits(me, me + Vector2(0.0, BODY_RADIUS + AIRBORNE_GAP)):
		_canopy_up = false
		return _canopy_block_drive()
	_canopy_up = true
	var lean: float = clampf((goal.x - me.x) / 400.0, -0.6, 0.6)
	return Vector2(lean, -1.0).normalized()

## Issue #1014: a Normal or Hard bot holding the umbrella, not falling, with a
## hostile bullet, hook or boomerang heading at it within CANOPY_SHOT_RANGE px,
## aims the head so the open canopy faces that shot: straight at it when it
## comes from overhead, else tilted CANOPY_TILT_DEG off vertical towards it
## (the canopy only counts as open within about 45 degrees of straight up).
## It faces the threat and does not dodge it (the bullet sidestep, #997, stands
## down for the umbrella). Vector2.INF when it has no say: another weapon,
## Easy, no threat, or a threat from below the canopy's reach. Host-side input
## only, so online joiners see it through normal player and projectile state.
const CANOPY_SHOT_RANGE: float = 500.0
const CANOPY_TILT_DEG: float = 40.0
const CANOPY_AIM_COS: float = 0.35
func _canopy_block_drive() -> Vector2:
	if difficulty_level() == "easy" or not player.is_inside_tree():
		return Vector2.INF
	var shots: Array[Dictionary] = _incoming_shots([&"projectiles", &"grapple_hooks", &"boomerangs"], CANOPY_SHOT_RANGE)
	if shots.is_empty():
		return Vector2.INF
	var nearest: Dictionary = shots[0]
	for shot: Dictionary in shots:
		if float(shot["ahead"]) < float(nearest["ahead"]):
			nearest = shot
	var to_shot: Vector2 = ((nearest["node"] as Node2D).global_position - player.global_position).normalized()
	var aim: Vector2 = to_shot
	if aim.y > -cos(deg_to_rad(CANOPY_TILT_DEG)):
		var side: float = signf(to_shot.x) if absf(to_shot.x) > 0.01 else 1.0
		aim = Vector2(side * sin(deg_to_rad(CANOPY_TILT_DEG)), -cos(deg_to_rad(CANOPY_TILT_DEG)))
	if aim.dot(to_shot) < CANOPY_AIM_COS:
		return Vector2.INF
	return aim

func _holds_umbrella() -> bool:
	var stats: Variant = player.get("weapon_stats")
	return stats is Resource and (stats as Resource).get("special") == &"umbrella"

## Issue #963: a bot standing on an ice patch or a conveyor with a drop within
## STRIP_DROP_ROOM px in the way it slips or is carried treats the strip as a
## mild hazard. On a belt it plants the head ahead (down, towards the drop) and
## pushes, which walks the body against the belt; on ice it brakes when sliding
## at the drop and otherwise holds still instead of running at it. Vector2.INF
## when it has no say: Easy, off the ground, on any other floor, or no drop near.
const STRIP_DROP_ROOM: float = 200.0
const STRIP_SLIP_SPEED: float = 40.0
func _strip_drive() -> Vector2:
	if difficulty_level() == "easy":
		return Vector2.INF
	var body := player as RigidBody2D
	if body == null:
		return Vector2.INF
	var me: Vector2 = player.global_position
	var query := PhysicsRayQueryParameters2D.create(me, me + Vector2(0.0, BODY_RADIUS + 10.0), LAYER_WORLD, _player_rids())
	query.hit_from_inside = true
	var hit: Dictionary = player.get_world_2d().direct_space_state.intersect_ray(query)
	if hit.is_empty() or hit["collider"] == null:
		return Vector2.INF
	var script: Script = (hit["collider"] as Object).get_script()
	var side: float = 0.0
	var belt: bool = script == ConveyorScript
	if belt:
		var carry: Vector2 = (hit["collider"] as Node2D).call("carry_direction")
		side = signf(carry.x * float((hit["collider"] as Node2D).get("belt_speed")))
	elif script == IcePatchScript:
		side = signf(body.linear_velocity.x) if absf(body.linear_velocity.x) > STRIP_SLIP_SPEED else signf(goal.x - me.x)
	if side == 0.0 or _edge_room(side, STRIP_DROP_ROOM) >= STRIP_DROP_ROOM:
		return Vector2.INF
	if not belt and absf(body.linear_velocity.x) <= STRIP_SLIP_SPEED:
		return Vector2.ZERO
	var dir := Vector2(side * 0.5, 0.87).normalized()
	return dir * (PICKAXE_PUSH_LENGTH if _holds_pickaxe() else 1.0)

## Issue #985: a Meteor shower meteor flies a straight line at a fixed
## velocity, so the bot can tell from where it is whether it will pass
## within the meteor's radius plus its own body within METEOR_LOOKAHEAD_SEC.
## If so it runs sideways, away from where the meteor will cross its height,
## at full input, never off an edge (the same `_safe_side` check the rock
## dodge uses); with no safe side it stays. Vector2.INF when it has no say:
## Easy, or no meteor on a line to it. Host-side only: it is ordinary input,
## so online joiners see it through normal player state.
const METEOR_LOOKAHEAD_SEC: float = 0.8
const METEOR_MARGIN: float = 14.0
## The side the bot is dodging to, and for how much longer (0 = not dodging).
var _dodge_side: float = 0.0
var _dodge_left: float = 0.0
func _meteor_drive(delta: float) -> Vector2:
	if difficulty_level() == "easy" or not player.is_inside_tree():
		return Vector2.INF
	_dodge_left = maxf(_dodge_left - delta, 0.0)
	if _dodge_left > 0.0:
		# Keep running the same way until the meteor has gone by.
		return _vault(delta)
	var me: Vector2 = player.global_position
	var threat_x: float = NAN
	var soonest: float = INF
	for node: Node in player.get_tree().get_nodes_in_group(&"meteors"):
		var meteor := node as Node2D
		if meteor == null or not is_instance_valid(meteor) or meteor.is_queued_for_deletion():
			continue
		var vel: Vector2 = meteor.get("velocity")
		var rad: float = float(meteor.get("radius"))
		if vel.y <= 1.0:
			continue
		var t: float = (me.y - meteor.global_position.y) / vel.y
		if t < -0.05 or t > METEOR_LOOKAHEAD_SEC:
			continue
		var cross_x: float = meteor.global_position.x + vel.x * t
		if absf(cross_x - me.x) > rad + BODY_RADIUS + METEOR_MARGIN:
			continue
		# Stage between them: the meteor is gone before it arrives.
		if _ray_hits(meteor.global_position, Vector2(cross_x, me.y - BODY_RADIUS)):
			continue
		if t < soonest:
			soonest = t
			threat_x = cross_x
	if is_nan(threat_x):
		return Vector2.INF
	var away: float = signf(me.x - threat_x)
	if away == 0.0:
		away = 1.0 if _edge_room(1.0, EDGE_KEEP) >= _edge_room(-1.0, EDGE_KEEP) else -1.0
	var side: float = _safe_side(away)
	if side == 0.0:
		side = _safe_side(-away)
		if side == 0.0:
			return Vector2.ZERO
	# The run throws the head out behind and the body can recoil that way: with
	# an edge close behind, the bot carries on as usual (which keeps it on the
	# floor) rather than risk the ledge.
	if _edge_room(-side, EDGE_KEEP) < EDGE_KEEP:
		return Vector2.INF
	# Start running at once: plant the head and push, skipping the aim phase.
	_dodge_side = side
	_dodge_left = METEOR_LOOKAHEAD_SEC
	_phase = 0
	_pick_anchor()
	_phase = 1
	_phase_left = react_sec(PUSH_SEC)
	return _vault(delta)

## Issue #997: every hostile (not the bot's own, not a teammate's) shot in
## `groups` whose straight line will pass within SHIELD_SHOT_MISS of the bot
## within `max_ahead` px and is closing on it. Each entry is {node, ahead, along,
## to_me}: how far along its line the bot is, the unit direction, and the
## vector from the shot to the bot. Shared by the shield (#977) and the
## bullet sidestep.
func _incoming_shots(groups: Array, max_ahead: float) -> Array[Dictionary]:
	var found: Array[Dictionary] = []
	var me: Vector2 = player.global_position
	for group: StringName in groups:
		for shot: Node in get_tree().get_nodes_in_group(group):
			if not (shot is Node2D) or shot.get("shooter") == player:
				continue
			var owner_node: Variant = shot.get("shooter")
			if owner_node is Node and player.has_method("is_teammate") and player.is_teammate(owner_node):
				continue
			var vel_dir: Variant = shot.get("velocity") if group == &"boomerangs" else shot.get("direction")
			if not (vel_dir is Vector2) or (vel_dir as Vector2).length() < 0.1:
				continue
			var to_me: Vector2 = me - (shot as Node2D).global_position
			var along: Vector2 = (vel_dir as Vector2).normalized()
			var ahead: float = to_me.dot(along)
			if ahead <= 0.0 or ahead > max_ahead or absf(to_me.cross(along)) > SHIELD_SHOT_MISS:
				continue
			found.append({"node": shot, "ahead": ahead, "along": along, "to_me": to_me})
	return found

## Issue #997: a bot not holding a shield sidesteps a hostile bullet closing
## on it: Hard from BULLET_DODGE_RANGE_HARD px, Normal from
## BULLET_DODGE_RANGE_NORMAL, Easy never (#682). A rival's thrown boomerang or
## flying grapple or fishing-rod hook counts the same (#1094; a hook already
## stuck, reeling or going home is not a line to leave). It leaves the bullet's line
## perpendicular to it at full input and keeps going until the bullet is no
## longer on a collision course. A bullet along the floor has only up and down
## as perpendicular, so the bot hops (head planted straight down). Never off a
## ledge (the meteor dodge's `_safe_side` and edge-room checks); a bot that is
## hooked or mid-leap does not dodge. Vector2.INF when it has no say. Host-side
## input only, so online joiners see it through normal player state.
const BULLET_DODGE_RANGE_HARD: float = 600.0
const BULLET_DODGE_RANGE_NORMAL: float = 400.0
const BULLET_DODGE_HOLD_SEC: float = 0.35
var _bullet_dodge_left: float = 0.0
func _bullet_drive(delta: float) -> Vector2:
	var level: String = difficulty_level()
	if level == "easy" or not player.is_inside_tree() or _holds_shield() or _holds_umbrella():
		return Vector2.INF
	_bullet_dodge_left = maxf(_bullet_dodge_left - delta, 0.0)
	var range_px: float = BULLET_DODGE_RANGE_HARD if level == "hard" else BULLET_DODGE_RANGE_NORMAL
	var shots: Array[Dictionary] = []
	for shot: Dictionary in _incoming_shots([&"projectiles", &"grapple_hooks", &"boomerangs"], range_px):
		var node: Node = shot["node"]
		if node.has_method("is_flying") and not node.is_flying():
			continue
		shots.append(shot)
	if shots.is_empty():
		_bullet_dodge_left = 0.0
		return Vector2.INF
	if _hooked_for > 0.0 or _leap_left > 0.0:
		return Vector2.INF
	var nearest: Dictionary = shots[0]
	for shot: Dictionary in shots:
		if float(shot["ahead"]) < float(nearest["ahead"]):
			nearest = shot
	var along: Vector2 = nearest["along"]
	var perp := Vector2(-along.y, along.x)
	var off: float = (nearest["to_me"] as Vector2).dot(perp)
	if off < 0.0:
		perp = -perp
	elif off == 0.0 and _edge_room(1.0, EDGE_KEEP) < _edge_room(-1.0, EDGE_KEEP):
		perp = -perp
	var hop: bool = absf(perp.x) < 0.5
	if hop:
		_dodge_left = 0.0
		_bullet_dodge_left = BULLET_DODGE_HOLD_SEC
		return Vector2.DOWN * (PICKAXE_PUSH_LENGTH if _holds_pickaxe() else 1.0)
	var side: float = _safe_side(signf(perp.x))
	if side == 0.0:
		side = _safe_side(-signf(perp.x))
		if side == 0.0:
			return Vector2.INF
	if _edge_room(-side, EDGE_KEEP) < EDGE_KEEP:
		return Vector2.INF
	_dodge_side = side
	_dodge_left = BULLET_DODGE_HOLD_SEC
	_bullet_dodge_left = BULLET_DODGE_HOLD_SEC
	_phase = 0
	_pick_anchor()
	_phase = 1
	_phase_left = react_sec(PUSH_SEC)
	return _vault(delta)

## Issue #977: a bot holding the shield turns its face to the nearest incoming
## threat instead of its melee target: a rival within SHIELD_RIVAL_RANGE whose
## weapon head is moving at it, or a hostile bullet, hook or boomerang heading
## for it. Normal and Hard only. Vector2.INF when it has no say: another
## weapon, the Easy level, or no threat (then it plays as today).
const SHIELD_RIVAL_RANGE: float = 250.0
const SHIELD_HEAD_SPEED: float = 150.0
const SHIELD_SHOT_RANGE: float = 1400.0
const SHIELD_SHOT_MISS: float = 90.0
const SHIELD_REACH_FRACTION: float = 0.6
var _rival_heads: Dictionary = {}
func _shield_drive(delta: float) -> Vector2:
	var stats: Variant = player.get("weapon_stats")
	if not (stats is Resource) or (stats as Resource).get("special") != &"shield":
		return Vector2.INF
	var me: Vector2 = player.global_position
	var threat: Vector2 = Vector2.INF
	var best: float = INF
	for rival: Node in get_tree().get_nodes_in_group("players"):
		if rival == player or not _alive(rival) or not rival.has_method("weapon_head_position"):
			continue
		var head: Vector2 = rival.weapon_head_position()
		var key: int = rival.get_instance_id()
		var last: Variant = _rival_heads.get(key)
		_rival_heads[key] = head
		if delta <= 0.0 or not (last is Vector2):
			continue
		if difficulty_level() == "easy" or (player.has_method("is_teammate") and player.is_teammate(rival)):
			continue
		var gap: float = ((rival as Node2D).global_position - me).length()
		var vel: Vector2 = (head - (last as Vector2)) / delta
		if gap <= SHIELD_RIVAL_RANGE and vel.length() >= SHIELD_HEAD_SPEED and vel.dot(me - head) > 0.0 and gap < best:
			best = gap
			threat = (head - me).normalized()
	if difficulty_level() == "easy":
		return Vector2.INF
	for shot: Dictionary in _incoming_shots([&"projectiles", &"grapple_hooks", &"boomerangs"], SHIELD_SHOT_RANGE):
		if float(shot["ahead"]) < best:
			best = float(shot["ahead"])
			threat = ((shot["node"] as Node2D).global_position - me).normalized()
	if threat == Vector2.INF:
		return Vector2.INF
	return threat * _length_for(_min_reach() + (_reach() - _min_reach()) * SHIELD_REACH_FRACTION)

## Issue #952: a bot holding a weapon that fires on its own (the boomstick),
## within GUN_AIM_WINDOW_SEC of its shot, points the head along the line to its
## target when that is within GUN_RANGE and in clear line of sight. Easy never
## aims. Vector2.INF when it has no say: any other weapon, shot not near, no
## clear line, or the Easy level.
const GUN_AIM_WINDOW_SEC: float = 0.4
const GUN_RANGE: float = 1200.0
func _gun_drive() -> Vector2:
	if not player.has_method("fire_ready_in") or player.fire_ready_in() > GUN_AIM_WINDOW_SEC:
		return Vector2.INF
	if difficulty_level() == "easy":
		return Vector2.INF
	if not _alive(_target) or not _target.is_in_group("players"):
		return Vector2.INF
	if player.has_method("is_teammate") and player.is_teammate(_target):
		return Vector2.INF
	var me: Vector2 = player.global_position
	var to: Vector2 = _target.global_position - me
	if to.length() > GUN_RANGE or to.length() < 1.0 or _ray_hits(me, _target.global_position):
		return Vector2.INF
	return to.normalized()

# --- Moving --------------------------------------------------------------------

## Issue #302: the head hooked over a ledge's top with the body dangling
## beneath it holds the bot there for good, because every anchor it plants
## is downwards, into the ledge the head is already resting on. Sweep the
## head out sideways, towards the goal, to slide it off.
## Issue #1296: the head can also be caught under the ledge the bot stands on,
## curled round its lip (Summit's tower): every anchor it plants is on the top,
## which the head cannot reach through the ledge. Then the head is swept, at
## its own depth, towards the ledge's nearer end, to come out from under it.
func _unhook(delta: float) -> Vector2:
	if _unhook_left > 0.0:
		_unhook_left -= delta
		return _unhook_dir
	var body := player as RigidBody2D
	if body == null or not player.has_method("weapon_head_position"):
		return Vector2.ZERO
	var head: Vector2 = player.weapon_head_position()
	var me: Vector2 = player.global_position
	var slow: bool = body.linear_velocity.length() < PERCHED_SPEED and last_input.y > 0.0
	var hooked: bool = slow and head.y < me.y - HOOKED_HEAD_ABOVE
	# Caught under the lip, not just planted on lower ground past a corner: the
	# ledge is over the head too.
	var trapped: bool = slow and head.y > me.y + BODY_RADIUS and _ray_hits(me, head) \
			and _ray_hits(head, head + Vector2(0.0, -TRAPPED_HEAD_ROOF))
	if not hooked and not trapped:
		_hooked_for = 0.0
		return Vector2.ZERO
	_hooked_for += delta
	if _hooked_for < HOOKED_SEC:
		return Vector2.ZERO
	_hooked_for = 0.0
	_unhook_left = UNHOOK_SEC
	if trapped:
		# Out from under round the nearer end of the bot's own ledge, at the
		# head's depth: the head cannot come up through the ledge, and swept
		# towards its own side it only went further under (Summit's steps are
		# 24 px thick, and a shallow vault's head went through one).
		var right: float = _ledge_end(1.0)
		var left: float = _ledge_end(-1.0)
		_unhook_side = 1.0 if right <= left else -1.0
		var lip := Vector2(me.x + _unhook_side * (minf(right, left) + BODY_RADIUS * 2.0), head.y)
		_unhook_dir = (lip - me).normalized()
		return _unhook_dir
	var side: float = signf(goal.x - me.x)
	_unhook_side = side if side != 0.0 else (-1.0 if rng.randf() < 0.5 else 1.0)
	_unhook_dir = Vector2(_unhook_side, 0.0)
	return _unhook_dir

## How far along `side` the ledge under the bot runs before it ends (#1296):
## the first column whose ground is not at the bot's own floor, up to
## TRAPPED_LIP_SEARCH. `_edge_room` will not do: it counts a drop to the floor
## below as ground, so from Summit's tower neither of its ends showed up.
func _ledge_end(side: float) -> float:
	var me: Vector2 = player.global_position
	var floor_y: float = _own_floor_y()
	if is_nan(floor_y):
		return 0.0
	var d: float = SCAN_STEP
	while d <= TRAPPED_LIP_SEARCH:
		var ground: float = _ground_below(me + Vector2(side * d, 0.0))
		if is_nan(ground) or absf(ground - floor_y) > FLOOR_SAME_LEVEL:
			return d - SCAN_STEP
		d += SCAN_STEP
	return TRAPPED_LIP_SEARCH

## Vault towards `goal`: aim short at an anchor, then push out through it.
func _vault(delta: float) -> Vector2:
	_phase_left -= delta
	if _phase_left <= 0.0:
		_phase = 1 - _phase
		if _phase == 0:
			_phase_left = react_sec(lerpf(AIM_SEC, AIM_SEC_AGGRESSIVE, _aggression))
			_pick_anchor()
		else:
			_phase_left = react_sec(lerpf(PUSH_SEC, PUSH_SEC_AGGRESSIVE, _aggression))
	if _phase == 0 or _airborne:
		return _anchor * _anchor_length
	var push: float = PICKAXE_PUSH_LENGTH if _holds_pickaxe() else 1.0
	if _anchor_cap < INF:
		push = minf(push, _length_for(_anchor_cap))
	return _anchor * push

## Issue #1296: how far out (px) a travel push through `dir` may send the head
## when the ground it plants on is a thin platform, or INF on thick ground. A push
## asks for the head well past the surface, which on solid ground only presses
## it harder; through a 24 px platform (Summit's steps and tower) it drove the
## head out underneath, where it stuck under the lip and the bot stood still.
func _thin_anchor_cap(from: Vector2, dir: Vector2) -> float:
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var query := PhysicsRayQueryParameters2D.create(from, from + dir * (_reach() + ANCHOR_SLACK), LAYER_WORLD, _player_rids())
	var hit: Dictionary = space.intersect_ray(query)
	if hit.is_empty():
		return INF
	var surface: Vector2 = hit["position"]
	# Thin only with open space under the head's whole width: a hit near a thick
	# floor's corner is not a thin platform.
	var probe := PhysicsPointQueryParameters2D.new()
	probe.collision_mask = LAYER_WORLD
	probe.exclude = _player_rids()
	for dx: float in [-THIN_FOOTPRINT, THIN_FOOTPRINT]:
		probe.position = surface + Vector2(dx, THIN_PROBE)
		if not space.intersect_point(probe, 1).is_empty():
			return INF
	return from.distance_to(surface) + THIN_PUSH_DEPTH

## Where the head plants for the next vault. Pushing the head out through
## the anchor throws the body the opposite way, so the anchor is below and
## behind the way the bot wants to go: shallow for travel along the ground,
## steep for height, straight down for a pogo. Measured on Flatlands with the
## pickaxe, the shallow vault covers ground fastest and the steep one lifts
## the body highest while still drifting forward.
func _pick_anchor() -> void:
	_plan_anchor()
	var error: float = float(skill()["aim_error"])
	if error > 0.0:
		_anchor = _anchor.rotated(rng.randf_range(-error, error)) # a weaker bot plants its head off line (#682)
	# Travel only (#1296): a climb or pogo off a thin ledge keeps its full push.
	_anchor_cap = _thin_anchor_cap(player.global_position, _anchor) if _anchor_capped else INF

func _plan_anchor() -> void:
	var me: Vector2 = player.global_position
	var side: float = _travel_side()
	# Height only once near the goal: from far off, cover the ground first.
	var rising: bool = (goal.y < me.y - CLIMB_THRESHOLD and absf(goal.x - me.x) < CLIMB_RANGE) or _lava_worry()
	if _wiggle_left > 0.0:
		side = _safe_side(-1.0 if rng.randf() < 0.5 else 1.0)
		rising = rng.randf() < 0.5
	var candidates: Array[Vector2] = []
	if side == 0.0:
		if rising:
			candidates.append(Vector2.DOWN)
	elif rising:
		candidates.append(Vector2(-side * 0.38, 0.92))
		candidates.append(Vector2.DOWN)
	else:
		# Shallow only: from any higher, the bot falls back to the ground
		# first, rather than vaulting steeply and staying up in the air.
		candidates.append(Vector2(-side * 0.92, 0.38))
		# Standing at an edge and heading away from it, the shallow anchor
		# is over the drop: plant steeply instead, just behind the feet
		# (issue #176). So too when the bot rests up on its own head, too
		# high for the shallow one to reach the ground.
		var body := player as RigidBody2D
		var resting: bool = body != null and body.linear_velocity.length() < PERCHED_SPEED
		if resting or _ray_hits(me, me + Vector2(0.0, BODY_RADIUS + FOOT_SLACK)):
			candidates.append(Vector2(-side * 0.38, 0.92))
			# Right at the edge even that is over the drop: all but
			# straight down, a hop that drifts the bot back from it.
			candidates.append(Vector2(-side * 0.15, 0.99).normalized())
	# The first one with ground to plant on. Where none has, the bot is in
	# the air: it holds the head short and low, ready to plant on landing,
	# without pogoing on it.
	_airborne = true
	_anchor_capped = false
	for dir: Vector2 in candidates:
		if _floor_hit(me, me + dir * (_reach() + ANCHOR_SLACK)):
			_anchor = dir
			_anchor_length = AIM_LENGTH
			_airborne = false
			# A travel vault: a climb or pogo keeps its full push (#1296).
			_anchor_capped = not rising
			return
	# Perched on an edge's corner, the body's middle over the drop and no
	# ground behind to push off: fling the head up and in over the ground,
	# and the swing of it rocks the body back onto it (issue #176).
	var body := player as RigidBody2D
	if side != 0.0 and body != null and body.linear_velocity.length() < PERCHED_SPEED and _standing_on() == FOOT_NONE:
		var foot: Vector2 = me + Vector2(side * BODY_RADIUS, 0.0)
		if _ray_hits(foot, foot + Vector2(0.0, BODY_RADIUS + FOOT_SLACK)):
			_anchor = PERCH_FLING * Vector2(side, 1.0)
			_anchor_length = AIM_LENGTH
			_airborne = false
			return
	_anchor = Vector2(-side * 0.5, 1.0).normalized()
	_anchor_length = AIR_LENGTH

## Which way along x the bot heads: towards the goal, unless that is open air
## with nothing to land on, or the goal is up on something directly overhead,
## in which case it heads for the nearer way round it.
func _travel_side() -> float:
	if _dodge_left > 0.0:
		return _dodge_side
	var me: Vector2 = player.global_position
	var to_goal: Vector2 = goal - me
	var side: float = 0.0
	if absf(to_goal.x) > ARRIVED_X:
		side = signf(to_goal.x)
	if to_goal.y < -CLIMB_THRESHOLD and _ray_hits(me, me + Vector2(0.0, -CEILING_PROBE)):
		side = _way_round_ceiling(side)
	elif to_goal.y > FLOOR_DOWN_MIN and absf(to_goal.x) < CLIMB_RANGE:
		# Only when the bot's own ground runs on over the goal: a goal just past
		# the ledge's near end is reached by walking on, as before.
		var under: float = _ground_below(me)
		var over_goal: float = _ground_below(Vector2(goal.x, me.y))
		if not is_nan(under) and under < goal.y - BODY_RADIUS \
				and not is_nan(over_goal) and absf(over_goal - under) <= FLOOR_SAME_LEVEL:
			side = _way_round_floor(side, under)
	# Getting off ground that is going, or over none: straight for the
	# solid ground, the way there checked already (issue #176).
	# Out from under a danger over solid ground, the ground's own edges
	# still hold: a flee's throw is no reason to run off the far side.
	if mode == "flee" and _standing_on() != FOOT_SOLID:
		if side != 0.0 and _footing(me, true) == FOOT_SOLID:
			var ahead: float = EDGE_LOOKAHEAD + _momentum(side)
			if _edge_room(side, ahead, true) < ahead:
				return 0.0
		return side
	# Upwind of a gust that is warning or blowing (issue #313).
	var gust: float = _gust_side()
	if gust != 0.0:
		side = gust
	# Issue #1309: only travel to the goal may take a desperate deep drop; a
	# gust's upwind side or a flee keeps MAX_DROP (a gust in a long fall carries
	# the bot past the landing that was checked).
	var safe: float = _safe_side(side) if gust != 0.0 or mode == "flee" else _safe_way_off(side)
	_held_at_edge = side != 0.0 and safe == 0.0
	if safe == 0.0:
		# Stopped by an edge or a hazard (issue #176): not right at it,
		# where a knock or its own swing puts the bot over.
		safe = _step_back_from_edges()
	return safe

## `side`, or 0 where the way ahead is no ground the bot can trust: open
## air, a hazard, a pad other than a level one in its own floor (#1296), or
## ground that will not last when the bot is on
## solid ground (issue #176). A gap of up to GAP_STEP_MAX is stepped over.
func _safe_side(side: float) -> float:
	if side == 0.0:
		return 0.0
	if _leap_left > 0.0:
		return side
	var ahead: float = EDGE_LOOKAHEAD + _momentum(side)
	return side if _edge_room(side, ahead) >= ahead else 0.0

## Issue #1309: `_safe_side` for the way the bot travels to its goal: once
## desperate it may also take a drop past MAX_DROP onto wide ground (see
## MAX_DROP_DESPERATE). Dodges, keep-away and the wiggle use `_safe_side`.
func _safe_way_off(side: float) -> float:
	if side == 0.0 or not _desperate() or _leap_left > 0.0:
		return _safe_side(side)
	var ahead: float = EDGE_LOOKAHEAD + _momentum(side)
	return side if _edge_room(side, ahead, false, true) >= ahead else 0.0

## How far the body's speed along `side` carries it on its own.
func _momentum(side: float) -> float:
	var body := player as RigidBody2D
	if body == null:
		return 0.0
	return maxf(body.linear_velocity.x * side, 0.0) * MOMENTUM_SEC

## The side away from an edge nearer than EDGE_KEEP, or 0 where neither is.
func _step_back_from_edges() -> float:
	var keep_right: float = EDGE_KEEP + _momentum(1.0)
	var keep_left: float = EDGE_KEEP + _momentum(-1.0)
	var right: float = _edge_room(1.0, keep_right)
	var left: float = _edge_room(-1.0, keep_left)
	if right < keep_right and left >= EDGE_KEEP:
		return -1.0
	if left < keep_left and right >= EDGE_KEEP:
		return 1.0
	return 0.0

## How far the bot can go along `side` on ground it trusts, up to `limit`,
## stepping over any gap of up to GAP_STEP_MAX.
## `deep` (Issue #1309): count ground down to MAX_DROP_DESPERATE (see `_footing`).
## Only `_safe_way_off`, choosing a desperate bot's way to its goal, asks for it:
## the swing, brake, hold-off, dodge and keep-away checks keep MAX_DROP.
func _edge_room(side: float, limit: float, past_danger: bool = false, deep: bool = false) -> float:
	var me: Vector2 = player.global_position
	var from: int = _standing_on()
	var d: float = SCAN_STEP
	while d <= limit:
		if not _can_step(_footing(me + Vector2(side * d, 0.0), past_danger, deep), from):
			var gap_end: float = d + SCAN_STEP
			var crossed: bool = false
			while gap_end <= d + _gap_limit():
				if _can_step(_footing(me + Vector2(side * gap_end, 0.0), past_danger, deep), from):
					crossed = true
					break
				gap_end += SCAN_STEP
			if not crossed:
				return d - SCAN_STEP
			d = gap_end
		d += SCAN_STEP
	return limit

## The widest gap the bot steps over now: wider once it has waited at an edge
## for the way across (#409).
func _gap_limit() -> float:
	return GAP_STEP_DESPERATE if _desperate() else GAP_STEP_MAX

## Whether the bot has waited at an edge long enough to try what it would not
## at first: ground that moves, spikes and saws, wider gaps (#409).
func _desperate() -> bool:
	return _edge_wait >= EDGE_PATIENCE_SEC or _desperate_left > 0.0

## Issue #1309: how far (px) a deep drop's landing ground must run either side:
## DESPERATE_LANDING for a MAX_DROP fall, growing with the fall's time (the
## square root of its height), since that is how long the bot drifts sideways.
func _landing_reach(drop: float) -> float:
	return DESPERATE_LANDING * sqrt(maxf(drop, MAX_DROP) / MAX_DROP)

## Issue #1309: whether a deep drop from `point` onto `ground_y` lands safely:
## above any lava; no hazard in the fall's drift envelope (from below the bot's
## own ledge down to the landing, `_landing_reach` either side); and ground at
## about the same height, above the lava, every LANDING_SAMPLE out to
## `_landing_reach` either side, counting out from the landing. A sample that
## starts inside terrain is a wall or a tower beside the landing, which stops the
## drift that way: the samples past it are not needed.
func _wide_landing(point: Vector2, ground_y: float) -> bool:
	var lava: float = _lava_top()
	if ground_y >= lava:
		return false
	var reach: float = _landing_reach(ground_y - point.y)
	# Below the bot's own ledge (the point is at the bot's height), so a hazard
	# on the ledge it is leaving does not count.
	var top: float = point.y + BODY_RADIUS * 3.0
	var envelope := Rect2(point.x - reach, top, reach * 2.0, maxf(ground_y + BODY_RADIUS - top, 0.0))
	for rect: Rect2 in _danger_rects():
		if rect.intersects(envelope):
			return false
	var from_y: float = ground_y - BODY_RADIUS
	for way: float in [-1.0, 1.0]:
		var dx: float = 0.0
		while true:
			var there: float = _ground_below(Vector2(point.x + way * dx, from_y))
			if not is_nan(there) and there <= from_y + 1.0:
				break
			if is_nan(there) or there >= lava or absf(there - ground_y) > LANDING_SAME_HEIGHT:
				return false
			if dx >= reach:
				break
			dx = minf(dx + LANDING_SAMPLE, reach)
	return true

## Whether the bot could walk to `x` on ground it trusts, at its own
## height, stepping over narrow gaps only (issue #176). Checked coarsely:
## this is for choosing what to go for, not for placing a foot.
func _walkable_to(x: float) -> bool:
	var me: Vector2 = player.global_position
	var span: float = absf(x - me.x)
	var side: float = signf(x - me.x)
	if span <= SCAN_STEP * 2.0:
		return true
	var from: int = _standing_on()
	var step: float = GAP_STEP_MAX * 0.5
	var d: float = step
	var bad_run: float = 0.0
	while d < span:
		if _can_step(_footing(me + Vector2(side * d, 0.0)), from):
			bad_run = 0.0
		else:
			bad_run += step
			if bad_run > _gap_limit():
				return false
		d += step
	return true

## Whether ground of kind `kind` is somewhere to step, for a bot now on
## ground of kind `from`.
func _can_step(kind: int, from: int) -> bool:
	# A pad is fixed ground to step from (#1294): from it, ground that gives way
	# or moves is no more a way on than from the floor.
	if _is_pad(from):
		from = FOOT_SOLID
	match kind:
		FOOT_SOLID:
			return true
		FOOT_UNSTABLE:
			return from != FOOT_SOLID
		FOOT_RIDE:
			return from != FOOT_SOLID or _desperate()
		FOOT_PAD:
			# A level pad is walked across (#1296): it throws the bot straight up,
			# keeping its run, and it comes down about where it was. Summit's two
			# floor pads read as edges cut its floor in three, and the last two
			# bots of a Stock round sat either side of one.
			return true
		FOOT_OTHER_PAD:
			# Waited out at an edge, a pad is a way on (#1294).
			return _pad_route or _desperate()
	return false

## Whether `kind` is a bounce pad of either kind.
func _is_pad(kind: int) -> bool:
	return kind == FOOT_PAD or kind == FOOT_OTHER_PAD

## What the bot is standing on, or over, now.
func _standing_on() -> int:
	return _footing(player.global_position)

## What the ground under `point` is (FOOT_*): the first terrain straight
## below it, above the lava, with no hazard (or falling rock's column) in
## between. A point inside terrain counts as that terrain.
## `deep` (Issue #1309): a desperate bot's way to its goal, where ground down to
## MAX_DROP_DESPERATE counts if `_wide_landing` (with no danger past, so one memo).
## Only `_safe_way_off`'s edge scan asks for it.
func _footing(point: Vector2, past_danger: bool = false, deep: bool = false) -> int:
	var frame: int = Engine.get_physics_frames()
	if frame != _footing_frame:
		_footing_frame = frame
		_footing_memo.clear()
		_footing_memo_past.clear()
		_footing_memo_deep.clear()
	var memo: Dictionary
	if deep:
		memo = _footing_memo_deep
	else:
		memo = _footing_memo_past if past_danger else _footing_memo
	if memo.has(point):
		return memo[point]
	var kind: int = _footing_uncached(point, past_danger, deep)
	# The lookup inside may have re-read the stage, which resets the memo.
	if _footing_frame == frame:
		memo[point] = kind
	return kind

func _footing_uncached(point: Vector2, past_danger: bool, deep: bool = false) -> int:
	var bottom: float = minf(point.y + GROUND_PROBE, _lava_top())
	if bottom <= point.y:
		return FOOT_NONE
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var query := PhysicsRayQueryParameters2D.create(point, Vector2(point.x, bottom), LAYER_WORLD, _player_rids())
	query.hit_from_inside = true
	var hit: Dictionary = space.intersect_ray(query)
	if hit.is_empty():
		return FOOT_NONE
	var ground_y: float = (hit["position"] as Vector2).y
	var drop: float = ground_y - point.y
	if drop > MAX_DROP:
		if not deep or drop > MAX_DROP_DESPERATE or not _wide_landing(point, ground_y):
			return FOOT_NONE
	for rect: Rect2 in ([] as Array[Rect2]) if past_danger else _danger_rects():
		if point.x >= rect.position.x and point.x <= rect.end.x \
				and rect.position.y <= ground_y + BODY_RADIUS and rect.end.y >= point.y:
			return FOOT_NONE
	return _ground_kind(hit["collider"], past_danger)

## Whether there is floor level with `pad`'s top (at `top`) just past both its
## ends (#1296). Worked out once a stage read: pads and floors do not move.
func _pad_in_floor(pad: Node2D, top: float) -> bool:
	var id: int = pad.get_instance_id()
	if _pad_flush.has(id):
		return _pad_flush[id]
	var size: Variant = pad.get("size")
	var half: float = ((size as Vector2).x * absf(pad.global_scale.x) * 0.5) if size is Vector2 else BODY_RADIUS
	var flush: bool = true
	for side: float in [-1.0, 1.0]:
		var past := Vector2(pad.global_position.x + side * (half + PAD_FLOOR_PAST), top - BODY_RADIUS)
		var ground: float = _ground_below(past)
		if is_nan(ground) or absf(ground - top) > PAD_FLOOR_SLACK:
			flush = false
	_pad_flush[id] = flush
	return flush

## The y of the ground straight under the bot, worked out once a physics tick
## (#1296), or NAN over none.
func _own_floor_y() -> float:
	var frame: int = Engine.get_physics_frames()
	if frame != _own_floor_frame:
		_own_floor_frame = frame
		_own_floor_value = _ground_below(player.global_position)
	return _own_floor_value

## FOOT_* for a piece of terrain. A pad with a danger over it is no footing
## (#1294), unless `past_danger`. A pad is FOOT_PAD when level and set in the
## bot's own floor, else FOOT_OTHER_PAD (#1296).
func _ground_kind(collider: Object, past_danger: bool = false) -> int:
	if collider == null:
		return FOOT_NONE
	var script: Script = collider.get_script()
	if script == CrumblingLedgeScript:
		return FOOT_UNSTABLE if collider.call("is_solid") else FOOT_NONE
	if script == CollapsingFloorScript:
		return FOOT_UNSTABLE if collider.call("state_name") == "solid" else FOOT_NONE
	if script == RotatingPlatformScript:
		return FOOT_RIDE
	if script == BouncePadScript:
		var pad := collider as Node2D
		if not past_danger and _pad_under_danger(pad):
			return FOOT_NONE
		if absf(angle_difference(pad.global_rotation, 0.0)) >= LEVEL_PAD_TILT:
			return FOOT_OTHER_PAD
		# Level, and set in the floor the bot is on: walked across. One below a
		# ledge (or past a drop) still bounces a bot back up to where it was.
		var size: Variant = pad.get("size")
		var top: float = pad.global_position.y - ((size as Vector2).y * absf(pad.global_scale.y) * 0.5 if size is Vector2 else 0.0)
		var floor_y: float = _own_floor_y()
		if is_nan(floor_y) or absf(top - floor_y) > PAD_FLOOR_SLACK:
			return FOOT_OTHER_PAD
		# And with the floor going on past both its ends: a pad at the end of a
		# floor (Treadmill's) throws a bot walking out on to it off the stage.
		return FOOT_PAD if _pad_in_floor(pad, top) else FOOT_OTHER_PAD
	# A platform moving sideways (a ferry's barge) is gone from under a
	# step a moment later, and a lift a long way up or down is soon far from
	# where it was stepped on; a piston's short stroke is ground enough.
	if script == MovingPlatformScript:
		var travel: Vector2 = collider.get("travel")
		if absf(travel.x) > SIDEWAYS_TRAVEL or absf(travel.y) > LIFT_TRAVEL:
			return FOOT_RIDE
	return FOOT_SOLID

## The side of the nearest clear column above the bot, preferring `side` on
## a tie; `side` itself if the whole scan is covered.
func _way_round_ceiling(side: float) -> float:
	var me: Vector2 = player.global_position
	var first: float = side if side != 0.0 else 1.0
	var step: float = CEILING_SCAN_STEP
	while step <= CEILING_SCAN_MAX:
		for s: float in [first, -first]:
			var x: Vector2 = me + Vector2(s * step, 0.0)
			if not _ray_hits(x, x + Vector2(0.0, -CEILING_PROBE)) and _footing(x) != FOOT_NONE:
				return s
		step += CEILING_SCAN_STEP
	return side

## Issue #1296: the mirror of `_way_round_ceiling`. With the goal well below and
## the bot's own ground (top at `under`) in the way, the side of the nearest
## column where the ground below is lower by FLOOR_DOWN_STEP and still ground
## the bot would step down to; `side` itself if the scan finds none. A bot on
## Summit's tower right above its last rival had "arrived" along x and stayed
## there, the rival under the tower likewise, for the rest of the round.
func _way_round_floor(side: float, under: float) -> float:
	var me: Vector2 = player.global_position
	var first: float = side if side != 0.0 else 1.0
	var step: float = CEILING_SCAN_STEP
	while step <= CEILING_SCAN_MAX:
		for s: float in [first, -first]:
			var column: Vector2 = me + Vector2(s * step, 0.0)
			var ground: float = _ground_below(column)
			if not is_nan(ground) and ground > under + FLOOR_DOWN_STEP and _can_step(_footing(column), _standing_on()):
				return s
		step += CEILING_SCAN_STEP
	return side

## The y of the first terrain straight below `point` (within GROUND_PROBE), or NAN.
## A point inside terrain gives its own y: a column inside a wall is no way down.
func _ground_below(point: Vector2) -> float:
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var query := PhysicsRayQueryParameters2D.create(point, point + Vector2(0.0, GROUND_PROBE), LAYER_WORLD, _player_rids())
	query.hit_from_inside = true
	var hit: Dictionary = space.intersect_ray(query)
	return NAN if hit.is_empty() else (hit["position"] as Vector2).y

## Whether the ray from `from` to `to` meets ground facing up, to plant a
## head on (issue #176): the side of a ledge below its edge is no anchor,
## and a push into it throws the bot out over the drop.
func _floor_hit(from: Vector2, to: Vector2) -> bool:
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var query := PhysicsRayQueryParameters2D.create(from, to, LAYER_WORLD, _player_rids())
	var hit: Dictionary = space.intersect_ray(query)
	return not hit.is_empty() and (hit["normal"] as Vector2).y < -0.5

func _ray_hits(from: Vector2, to: Vector2) -> bool:
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var query := PhysicsRayQueryParameters2D.create(from, to, LAYER_WORLD, _player_rids())
	return not space.intersect_ray(query).is_empty()

## Whether the lava is rising and close below. Not during the grace before
## it sets off: `is_rising()` is true from the round's start, and a bot on a
## low stage that worried all through the grace climbed instead of getting
## off ground giving way under it (issue #176).
func _lava_worry() -> bool:
	var top: float = _lava_top()
	if _lava == null or not bool(_lava.call("is_rising")):
		return false
	if float(_lava.get("_grace_left")) > LAVA_GRACE_HEADSTART:
		return false
	return top - player.global_position.y < LAVA_WORRY

func _player_rids() -> Array[RID]:
	var frame: int = Engine.get_physics_frames()
	if frame != _rids_frame:
		_rids_frame = frame
		_rids.clear()
		for other: Node in player.get_tree().get_nodes_in_group("players"):
			if other is CollisionObject2D:
				_rids.append((other as CollisionObject2D).get_rid())
	return _rids

## The hazard rectangles, plus the column under every falling rock that is
## warning or falling (issue #176). Built once a physics tick.
func _danger_rects() -> Array[Rect2]:
	var frame: int = Engine.get_physics_frames()
	if frame == _danger_frame:
		return _danger
	_danger_frame = frame
	_lava_top()
	_danger.clear()
	_danger.append_array(_hazard_rects)
	if _soft_pass_left <= 0.0:
		_danger.append_array(_soft_rects)
	for saw: Node2D in ([] as Array[Node2D]) if _soft_pass_left > 0.0 else _saws:
		if is_instance_valid(saw) and saw.is_inside_tree():
			var reach: float = float(saw.get("radius")) + BODY_RADIUS + HAZARD_MARGIN
			var zone := Rect2(saw.global_position.x - reach, saw.global_position.y - reach, reach * 2.0, reach * 2.0)
			# A patrolling saw is where it is going as much as where it is
			# (#950): a bot hopping about inside the margin of a saw's turn
			# was hit as the blade came on, on one runner image and not
			# another, because the zone only ever covered the blade's
			# current spot and the bot's jerky hops (300 px/s bursts) cover
			# more ground than the blade did in the tick it was shown. The
			# zone is grown ahead of the blade's last tick's motion, so the
			# flee starts a lookahead earlier.
			var id: int = saw.get_instance_id()
			if _saw_previous.has(id):
				# Capped: the zone is not rebuilt while a soft pass is on, and
				# a stale position would otherwise throw it across the stage.
				var step: Vector2 = (saw.global_position - Vector2(_saw_previous[id])).limit_length(4.0)
				var lead: Vector2 = step * SAW_LOOKAHEAD_TICKS
				zone = zone.merge(Rect2(zone.position + lead, zone.size))
			_saw_previous[id] = saw.global_position
			_danger.append(zone)
	# The stage's rocks first, then any not in the stage read: rocks spawned
	# mid-round (the overtime rain, #611). Same order as before, no copy.
	for rock: Node2D in _rocks:
		_add_rock_danger(rock)
	if is_inside_tree():
		for node: Node in get_tree().get_nodes_in_group(&"falling_rocks"):
			if node is Node2D and not _rocks.has(node):
				_add_rock_danger(node as Node2D)
	return _danger

## Adds the column under `rock` to `_danger` while it is warning or falling.
func _add_rock_danger(rock: Node2D) -> void:
	if not is_instance_valid(rock) or not rock.is_inside_tree():
		return
	var state: String = rock.call("state_name")
	if state != "warning" and state != "falling":
		return
	var half: float = float(rock.get("rock_radius")) + BODY_RADIUS + ROCK_MARGIN
	var top: float = (rock.call("rock_position") as Vector2).y
	var landing: Vector2 = rock.call("landing_point")
	var bottom: float = landing.y + BODY_RADIUS * 2.0 if not is_nan(landing.y) else top + GROUND_PROBE * 3.0
	_danger.append(Rect2(rock.global_position.x - half, top, half * 2.0, maxf(bottom - top, 1.0)))

## Where to go to get out of trouble (issue #176), or Vector2.INF when the
## bot is in none: from under a falling rock's warning, out of a hazard's
## margin, off ground that is giving way (or over none), or off unstable
## ground to the nearest solid ground.
func _escape_goal() -> Vector2:
	var me: Vector2 = player.global_position
	for rect: Rect2 in _danger_rects():
		if rect.has_point(me) or (me.x >= rect.position.x and me.x <= rect.end.x and me.y <= rect.end.y and me.y >= rect.position.y - BODY_RADIUS):
			# Out the nearer side, unless the other has more ground past
			# the danger to stand on: fleeing a rock towards an edge is
			# fleeing off the stage.
			var away: float = signf(me.x - rect.get_center().x)
			if away == 0.0:
				away = 1.0
			if mode == "flee" and _flee_side != 0.0:
				away = _flee_side
			var out: float = rect.end.x - me.x if away > 0.0 else me.x - rect.position.x
			if not (mode == "flee" and _flee_side != 0.0):
				var out_other: float = rect.size.x - out
				var room: float = _edge_room(away, out + FLEE_DISTANCE, true) - out
				var room_other: float = _edge_room(-away, out_other + FLEE_DISTANCE, true) - out_other
				if room < FLEE_DISTANCE and room_other > room:
					away = -away
					out = out_other
			_flee_side = away
			return Vector2(me.x + away * (out + EDGE_KEEP), me.y)
	_flee_side = 0.0
	var kind: int = _standing_on()
	if kind == FOOT_SOLID:
		return Vector2.INF
	# Ground made to be ridden is not fled once the bot is on it (#409).
	if kind == FOOT_RIDE:
		return Vector2.INF
	# Nor is the pad the bot was making for, or any pad once it has waited at an
	# edge to take one (#1294): fleeing it turned a bot back at the pad it had
	# walked to, and put one back on the step it had waited on. `_pad_target_was`,
	# not `_pad_target`: this runs inside _choose_goal after the route is reset.
	if _is_pad(kind) and (_desperate() or (is_instance_valid(_pad_target_was) and _pad_below() == _pad_target_was)):
		return Vector2.INF
	# Nor a pad far below (#1296): a bot hooked on Summit's tower lip over a pad
	# fled for good towards ground it could not reach; dropping onto the pad is
	# its way back up.
	if kind == FOOT_PAD:
		var pad: Node2D = _pad_below()
		if pad != null and pad.global_position.y - player.global_position.y > PAD_FLEE_HEIGHT:
			return Vector2.INF
	# Over nothing (or ground giving way), or on ground that will not last:
	# to the nearest solid ground either way, if there is any near enough. Off a
	# level pad, on the way the bot was going if there is ground that way (#1296):
	# the nearest side, just after stepping on, sent it back where it came from.
	var best: float = INF
	var ahead_side: float = signf(goal.x - me.x) if kind == FOOT_PAD else 0.0
	var ahead: float = INF
	for side: float in [1.0, -1.0]:
		var d: float = SCAN_STEP
		while d <= SOLID_SEARCH:
			if _footing(me + Vector2(side * d, 0.0)) == FOOT_SOLID:
				if d < absf(best):
					best = side * d
				if side == ahead_side:
					ahead = side * d
				break
			d += SCAN_STEP
	if best == INF:
		return Vector2.INF
	# The way it was going wins only when that ground is about as near: not
	# across a pit past a pad at its edge.
	if ahead != INF and absf(ahead) <= absf(best) + PAD_FLEE_AHEAD:
		best = ahead
	# Up on to a ledge when the solid ground is higher than the bot: a bot
	# fleeing level with its own height, wedged below a lip, never climbs (#409).
	var goal_x: float = me.x + best + signf(best) * EDGE_KEEP
	# Ground at or below the bot's own height there is walked out onto (#1296):
	# a bot over Summit's pad, beside the floor under the step, was sent up on
	# to the step's top instead, which it could not climb to from the gap.
	# Off a pad only: from ground giving way beside a ledge, climbing on to it
	# is still the way (#409).
	if kind == FOOT_PAD:
		var level: float = _ground_below(Vector2(goal_x, me.y))
		if not is_nan(level) and level > me.y:
			return Vector2(goal_x, me.y)
	var top: float = _floor_top(goal_x, me.y)
	return Vector2(goal_x, minf(me.y, top - BODY_RADIUS * 2.0) if not is_nan(top) else me.y)

## The y of the first ground below `above_y - SOLID_SEARCH * 0.5` at x, or NAN.
func _floor_top(x: float, above_y: float) -> float:
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var from := Vector2(x, above_y - SOLID_SEARCH * 0.5)
	var query := PhysicsRayQueryParameters2D.create(from, from + Vector2(0.0, SOLID_SEARCH), LAYER_WORLD, _player_rids())
	var hit: Dictionary = space.intersect_ray(query)
	return NAN if hit.is_empty() else (hit["position"] as Vector2).y

## The bounce pad on the bot's own floor that it can walk to and that is the
## shortest way to the target along x (the walk to the pad, then the pad to the
## target), when the target is high above (issue #176): the pad is the way up.
## The bot runs onto it and the launch keeps its run. Not just the nearest pad
## (#1294): on Summit that sent a bot under the tower up the far side's gap,
## away from a goal on the other wing. Vector2.INF when there is none.
func _pad_towards(high: Vector2) -> Vector2:
	# From over the pad itself too (#1294): dropping the route there walked the
	# bot back off the pad it had come for.
	var on: int = _standing_on()
	if _pads.is_empty() or (on != FOOT_SOLID and not _is_pad(on)):
		return Vector2.INF
	var me: Vector2 = player.global_position
	var floor_y: float = _ground_below(me)
	if is_nan(floor_y):
		return Vector2.INF
	var best: Vector2 = Vector2.INF
	var best_pad: Node2D = null
	# Shortest trip first; between pads on the way (the same trip), the nearer one.
	var trip := func(x: float) -> Vector2: return Vector2(absf(x - me.x) + absf(high.x - x), absf(x - me.x))
	for pad: Node2D in _pads:
		if not is_instance_valid(pad) or not pad.is_inside_tree():
			continue
		var at := Vector2(_pad_launch_x(pad), pad.global_position.y)
		if absf(at.y - floor_y) > PAD_FLOOR_SLACK or absf(at.x - me.x) > PAD_SEARCH:
			continue
		if best != Vector2.INF and not ((trip.call(at.x) as Vector2) < (trip.call(best.x) as Vector2)):
			continue
		_pad_route = true
		var reachable: bool = _walkable_to(at.x)
		_pad_route = false
		if reachable:
			best = at
			best_pad = pad
	_pad_target = best_pad
	return best

## Where on `pad` a launch goes up clear (#1294): the middle of the widest run of
## the pad's top with nothing overhead for PAD_CLEAR_HEIGHT, or the pad's middle
## when no run is a body wide. Summit's pads reach under the step on one side
## and the tower on the other, and a launch from either end hit the underside.
## Only fixed terrain counts as overhead (`_fixed_ray_hits`): a platform that
## moves or a wall that breaks is not there for good. Worked out once a stage
## read, with whether anything is overhead at all (`_pad_tight`).
func _pad_launch_x(pad: Node2D) -> float:
	var id: int = pad.get_instance_id()
	if _pad_launch.has(id):
		return _pad_launch[id]
	var middle: float = pad.global_position.x
	_pad_launch[id] = middle
	_pad_tight[id] = false
	var size: Variant = pad.get("size")
	if not size is Vector2 or not is_zero_approx(pad.global_rotation):
		return middle
	var half: Vector2 = (size as Vector2) * pad.global_scale.abs() * 0.5
	var top: float = pad.global_position.y - half.y - PAD_CLEAR_LIFT
	var run_from: float = NAN
	var best_from: float = NAN
	var best_width: float = 0.0
	var x: float = pad.global_position.x - half.x
	while x <= pad.global_position.x + half.x + 0.01:
		if _fixed_ray_hits(Vector2(x, top), Vector2(x, top - PAD_CLEAR_HEIGHT)):
			run_from = NAN
			_pad_tight[id] = true
		else:
			if is_nan(run_from):
				run_from = x
			if x - run_from > best_width:
				best_width = x - run_from
				best_from = run_from
		x += PAD_CLEAR_STEP
	if best_width >= BODY_RADIUS * 2.0:
		_pad_launch[id] = best_from + best_width * 0.5
	return _pad_launch[id]

## The bounce pad straight under the bot (within GROUND_PROBE), or null.
func _pad_below() -> Node2D:
	var me: Vector2 = player.global_position
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var query := PhysicsRayQueryParameters2D.create(me, me + Vector2(0.0, GROUND_PROBE), LAYER_WORLD, _player_rids())
	query.hit_from_inside = true
	var hit: Dictionary = space.intersect_ray(query)
	if hit.is_empty() or hit["collider"] == null or (hit["collider"] as Object).get_script() != BouncePadScript:
		return null
	return hit["collider"] as Node2D

## Like `_ray_hits`, but only fixed terrain counts: platforms that move, walls
## that break and falling rocks are seen through (#1294).
func _fixed_ray_hits(from: Vector2, to: Vector2) -> bool:
	var space: PhysicsDirectSpaceState2D = player.get_world_2d().direct_space_state
	var skip: Array[RID] = _player_rids().duplicate()
	for i in FIXED_RAY_TRIES:
		var query := PhysicsRayQueryParameters2D.create(from, to, LAYER_WORLD, skip)
		var hit: Dictionary = space.intersect_ray(query)
		if hit.is_empty():
			return false
		var collider: Object = hit["collider"]
		var script: Script = collider.get_script() if collider != null else null
		if script not in [MovingPlatformScript, RotatingPlatformScript, BreakableWallScript, FallingRockScript]:
			return true
		skip.append(hit["rid"])
	return true

## Whether a danger zone (hazard, saw, rock column) lies over `pad`'s launch
## column (#1294): such a pad is no footing, even for a bot that has waited at an
## edge, and no way up.
func _pad_under_danger(pad: Node2D) -> bool:
	var size: Variant = pad.get("size")
	var half: Vector2 = ((size as Vector2) * pad.global_scale.abs() * 0.5) if size is Vector2 else Vector2(BODY_RADIUS, 0.0)
	var column := Rect2(pad.global_position.x - half.x, pad.global_position.y - half.y - PAD_DANGER_HEIGHT, half.x * 2.0, PAD_DANGER_HEIGHT)
	for rect: Rect2 in _danger_rects():
		if rect.intersects(column):
			return true
	return false

## No real progress towards the goal for STUCK_SEC and the bot wiggles.
func _track_progress(delta: float) -> void:
	if mode == "attack" and _target != null:
		if player.global_position.distance_to(_attack_from) > ATTACK_STALL_DISTANCE:
			_attack_from = player.global_position
			_attack_stall = 0.0
		else:
			_attack_stall += delta
		if _attack_stall >= ATTACK_STALL_SEC and _target.get_script() != BreakableWallScript:
			_attack_stall = 0.0
			_shunned[_target.get_instance_id()] = _clock + SHUN_SEC
			_think_left = 0.0
	else:
		_attack_stall = 0.0
		_attack_from = player.global_position
	if _wiggle_left > 0.0:
		_wiggle_left -= delta
		return
	# Waiting at an edge on purpose is not being stuck: a wiggle there is
	# how a bot used to hop off it (issue #176).
	if mode == "move" and _held_at_edge:
		_edge_wait += delta
		if _edge_wait >= EDGE_PATIENCE_SEC:
			_desperate_left = DESPERATE_HOLD_SEC
		if player.global_position.distance_to(_wait_place) > WAIT_PLACE:
			_wait_place = player.global_position
			_wait_total = 0.0
		_wait_total += delta
		if _wait_total >= LEAP_SEC:
			_wait_total = 0.0
			_leap_left = LEAP_HOLD_SEC
			_soft_pass_left = DESPERATE_HOLD_SEC
	else:
		_edge_wait = 0.0
	# Resting on the goal (holding the hill, keeping away, defending a flag)
	# is not being stuck (#607).
	if (mode != "move" and mode != "flee") or _held_at_edge or _resting_on_goal():
		_progress_from = player.global_position
		_progress_left = STUCK_SEC
		return
	_progress_left -= delta
	if player.global_position.distance_to(_progress_from) > STUCK_DISTANCE:
		_progress_from = player.global_position
		_progress_left = STUCK_SEC
	elif _progress_left <= 0.0:
		_wiggle_left = WIGGLE_SEC
		_progress_left = STUCK_SEC

## Within ARRIVED_X of the goal along x and no climb away from it, with no
## rival being chased or held off (that wiggle is wanted, #302) (#607).
func _resting_on_goal() -> bool:
	var to_goal: Vector2 = goal - player.global_position
	return _target == null and absf(to_goal.x) <= ARRIVED_X and to_goal.y >= -CLIMB_THRESHOLD

## The round manager's current stage, or 0 with none: the key the cached
## stage read is valid for (#607).
func _stage_instance_id() -> int:
	var stage: Node = _current_stage_node()
	return stage.get_instance_id() if stage != null else 0

## The round manager running this bot's player: the one whose roster holds it,
## else the first in the group, or null. A manager on its way out (a round torn
## down this frame, as the scenario suite does between rounds) can still be
## first in the group, and its stage is gone (#1294). Worked out once a physics
## tick: the lava lookup asks every tick.
func _round_manager() -> Node:
	var frame: int = Engine.get_physics_frames()
	if frame != _rm_frame or (_rm_cached != null and not is_instance_valid(_rm_cached)):
		_rm_frame = frame
		_rm_cached = _round_manager_uncached()
	return _rm_cached

func _round_manager_uncached() -> Node:
	var first: Node = null
	for rm: Node in player.get_tree().get_nodes_in_group("round_manager"):
		if rm.is_queued_for_deletion():
			continue
		if first == null:
			first = rm
		var players: Variant = rm.get("_players")
		if players is Array and (players as Array).has(player):
			return rm
	return first

## The round manager's current stage, or null with no round manager or stage.
func _current_stage_node() -> Node:
	var rm: Node = _round_manager()
	if rm == null:
		return null
	var stage: Variant = rm.get("_current_stage")
	if stage == null or not is_instance_valid(stage):
		return null
	return stage as Node

## This bot's roster slot, or 0 with no round manager.
func _my_slot() -> int:
	var rm: Node = _round_manager()
	if rm == null:
		return 0
	var players: Variant = rm.get("_players")
	if players == null:
		return 0
	return maxi((players as Array).find(player), 0)

## The top of the stage's floor kill zone, or INF where there is none.
func _lava_top() -> float:
	var frame: int = Engine.get_physics_frames()
	# A lava freed or taken out mid-tick is let go of at once, as before.
	if frame != _lava_top_frame or (_lava != null and (not is_instance_valid(_lava) or not _lava.is_inside_tree())):
		_lava_top_value = _lava_top_uncached()
		_lava_top_frame = frame
	return _lava_top_value

func _lava_top_uncached() -> float:
	if _lava != null and (not is_instance_valid(_lava) or not _lava.is_inside_tree()):
		_lava = null
	var stage_id: int = _stage_instance_id()
	if _lava_looked_up and stage_id != _read_stage_id:
		_lava = null
		_lava_looked_up = false
	if _lava == null and not _lava_looked_up:
		_lava_looked_up = true
		_read_stage_id = stage_id
		lava_lookups += 1
		# The round's own stage first (#1294): a KillZone elsewhere in the tree (the
		# scenario suite's Arena fixture, say) is another stage's, and reading that one
		# left the bot blind to this stage's bounce pads, walls and hazards.
		var stage: Node = _current_stage_node()
		for root: Node in ([stage] if stage != null else []) + [player.get_tree().root]:
			for node: Node in root.find_children("KillZone", "Area2D", true, false):
				if node.has_method("is_rising"):
					_lava = node as Area2D
					break
			if _lava != null:
				break
		_read_stage()
	if _lava == null:
		return INF
	return _lava.global_position.y + _lava_top_offset()

## The stage's other hazards, read with the lava once a life (issue #176):
## its hazard zones (KillZone areas other than the lava), falling rocks and
## bounce pads. The stage is the lava's parent; with no lava there is no
## stage to read.
func _read_stage() -> void:
	# Shuns and ignored pickups that have run out: their ids would only pile up.
	for table: Dictionary in [_shunned, _ignored_pickups]:
		for id: int in table.keys():
			if float(table[id]) <= _clock:
				table.erase(id)
	_hazard_rects.clear()
	_soft_rects.clear()
	_walls.clear()
	_rocks.clear()
	_pads.clear()
	_routes.clear()
	_pad_launch.clear()
	_pad_tight.clear()
	_pad_flush.clear()
	_saws.clear()
	_gusts.clear()
	_danger_frame = -1
	_footing_frame = -1
	_own_floor_frame = -1
	if _lava == null or _lava.get_parent() == null:
		return
	for node: Node in _lava.get_parent().find_children("*", "", true, false):
		var script: Script = node.get_script()
		if script == KillZoneScript and node != _lava:
			var rect: Rect2 = _zone_rect(node as Area2D)
			if rect.has_area():
				_hazard_rects.append(rect.grow(HAZARD_MARGIN))
		elif script == FallingRockScript:
			_rocks.append(node as Node2D)
		elif script == BouncePadScript:
			_pads.append(node as Node2D)
		elif script == BreakableWallScript:
			_walls.append(node as Node2D)
		elif avoid_damage_hazards and script == SpikesScript:
			var spikes := node as Node2D
			var size: Vector2 = (spikes.get("size") as Vector2) * spikes.global_scale.abs()
			_soft_rects.append(Rect2(spikes.global_position - size * 0.5, size).grow(HAZARD_MARGIN + BODY_RADIUS))
		elif avoid_damage_hazards and script == SawScript:
			_saws.append(node as Node2D)
		elif node is Node2D and node.has_method("is_warning") and node.has_method("gust_direction"):
			_gusts.append(node as Node2D)
	# The stage's map for getting between its levels (#1299).
	_routes.build(_lava.get_parent(), player.get_world_2d().direct_space_state, _player_rids(), _pads,
			_pad_launch_x, _pad_launch_height, MAX_DROP)

## How high (px) `pad` may throw the bot, for route planning (#1299): the ideal
## height for its launch speed under the body's gravity, capped at
## ROUTE_LAUNCH_MAX. The cap is what counts for every pad the stages have now
## (the ideal height of a 2000 px/s pad is about 2000 px; drag and the swing of
## the rig bring the real one down to about 330), so only a weak pad is cut lower.
func _pad_launch_height(pad: Node2D) -> float:
	var speed: float = float(pad.get("launch_speed")) if pad.get("launch_speed") != null else 0.0
	var body := player as RigidBody2D
	var gravity: float = float(ProjectSettings.get_setting("physics/2d/default_gravity", 980.0)) * (body.gravity_scale if body != null else 1.0)
	return minf(speed * speed / (2.0 * maxf(gravity, 1.0)), ROUTE_LAUNCH_MAX)

## Issue #1299: when the goal stands on another of the stage's surfaces, head
## for the first link of the route there (`BotRoutes`): to the link's start,
## then across it (off an end, a leap, a climb, or a pad's launch). True when
## the route set the goal; false leaves the bot to its own rules.
func _take_route() -> bool:
	var me: Vector2 = player.global_position
	var floor_y: float = _own_floor_y()
	# Planned only from ground the bot stands on: in the air (mid-leap over a
	# pad's gap, mid-launch) the ground below is not where it is going, and a plan
	# from there turned it back. Until it lands it keeps to the hop it took.
	if is_nan(floor_y) or floor_y - me.y > BODY_RADIUS + ROUTE_STANDING:
		if not _route_hop.is_empty() and _route_taking:
			goal = _route_hop["land"]
			return true
		return false
	var goal_ground: float = _ground_below(goal)
	if is_nan(goal_ground):
		return _route_none()
	var from: int = _routes.surface_at(me.x, floor_y)
	var to: int = _routes.surface_at(goal.x, goal_ground)
	var hop: Dictionary = _routes.next_hop(from, me.x, to, goal.x)
	if hop.is_empty():
		return _route_none()
	# A leap over a hazard, or on to ground in one, is no way to go.
	if hop["kind"] == BotRoutesScript.LEAP and not _leap_clear(hop["start"], hop["land"]):
		return _route_none()
	_route_hop = hop
	var start: Vector2 = hop["start"]
	if hop["kind"] == BotRoutesScript.PAD:
		# The pad's own height (below the body), so the #1294 drop on to it works.
		_pad_route = true
		_pad_target = hop["pad"]
		goal = start
		_route_taking = false
		return true
	# At the start, or held at an edge on the way to it (the edge checks stop a
	# bot short of an end it cannot step past): take the link.
	var side: float = signf(start.x - me.x)
	var at_start: bool = absf(start.x - me.x) <= ROUTE_AT_START or (_held_at_edge and side == signf(hop["land"].x - me.x))
	if not at_start:
		goal = start
		_route_taking = false
		return true
	goal = hop["land"]
	_route_taking = true
	if hop["kind"] == BotRoutesScript.LEAP or hop["kind"] == BotRoutesScript.DROP:
		# Off the end on purpose: the edge checks would hold it there.
		_leap_left = maxf(_leap_left, ROUTE_LEAP_SEC)
	return true

## No route this think: forget the last hop (#1299).
func _route_none() -> bool:
	_route_hop = {}
	_route_taking = false
	return false

## Whether a leap from `start` to `land` crosses or lands in no danger (#1299):
## a leap overrides the edge and hazard checks while it lasts.
func _leap_clear(start: Vector2, land: Vector2) -> bool:
	var span := Rect2(minf(start.x, land.x), minf(start.y, land.y) - BODY_RADIUS, absf(land.x - start.x), absf(land.y - start.y) + MAX_DROP)
	for rect: Rect2 in _danger_rects():
		if rect.intersects(span):
			return false
	return true

## A zone's rectangle shape in world space (unrotated, as stages place them).
func _zone_rect(zone: Area2D) -> Rect2:
	for child: Node in zone.get_children():
		if child is CollisionShape2D and (child as CollisionShape2D).shape is RectangleShape2D:
			var shape := child as CollisionShape2D
			var size: Vector2 = (shape.shape as RectangleShape2D).size * zone.global_scale.abs()
			return Rect2(shape.global_position - size * 0.5, size)
	return Rect2()

## The zone's surface relative to its node, the way KillZone draws it.
func _lava_top_offset() -> float:
	for child: Node in _lava.get_children():
		if child is CollisionShape2D and (child as CollisionShape2D).shape is RectangleShape2D:
			var shape := child as CollisionShape2D
			return shape.position.y - (shape.shape as RectangleShape2D).size.y * 0.5
	return -20.0

## Issue #313: the side that is upwind of a stage gust now warning or blowing,
## or 0. A gust part is found by duck typing: `is_warning()` and
## `gust_direction()` (a Vector2 or a float along x), and, where it has one,
## `is_active()`. A bot already fleeing a danger keeps to that.
func _gust_side() -> float:
	for gust: Node2D in _gusts:
		if not is_instance_valid(gust) or not gust.is_inside_tree():
			continue
		var live: bool = bool(gust.call("is_warning"))
		if not live and gust.has_method("is_active"):
			live = bool(gust.call("is_active"))
		if not live:
			continue
		var dir: Variant = gust.call("gust_direction")
		var x: float = (dir as Vector2).x if dir is Vector2 else float(dir)
		if absf(x) > 0.01:
			return -signf(x)
	return 0.0
