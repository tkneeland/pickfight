extends RefCounted

## The moonlit rim round a platform on a night stage (#1366): a closed `Line2D`
## child of the platform's `Polygon2D`, tracing its outline, so it moves and
## hides with it. Under the night tint a dark platform is about 1:1 with the
## sky and hills; the rim (`Palette.NIGHT["platform_rim"]`) stands out at least
## 3:1, so the platform's shape reads while its fill stays dark (players keep
## their contrast with it). Both `Stage._tint_bodies` (plain bodies) and
## `Platform.set_platform_rim` (the platform part) draw it here, on the host and
## the Online client alike. Preloaded by path, never by `class_name` (CLAUDE.md).

const NODE_NAME: String = "NightRim"
const WIDTH: float = 3.0

## Gives `visual` a rim in `rim`, or recolours the one it has.
static func outline(visual: Polygon2D, rim: Color) -> void:
	if visual == null:
		return
	var line: Line2D = visual.get_node_or_null(NODE_NAME)
	if line == null:
		line = Line2D.new()
		line.name = NODE_NAME
		line.width = WIDTH
		line.closed = true
		line.joint_mode = Line2D.LINE_JOINT_SHARP
		visual.add_child(line)
	line.default_color = rim
	refit(visual)

## Keeps an existing rim on `visual`'s outline after its polygon changed.
static func refit(visual: Polygon2D) -> void:
	if visual == null:
		return
	var line: Line2D = visual.get_node_or_null(NODE_NAME)
	if line != null:
		line.points = visual.polygon
