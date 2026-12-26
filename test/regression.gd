extends SceneTree

# Local deterministic tests: no network, and a unique disposable queue directory.
var failures := 0

func check(condition: bool, label: String) -> void:
	if condition:
		print("PASS " + label)
	else:
		failures += 1
		printerr("FAIL " + label)

func _initialize() -> void:
	var rig = load("res://addons/queryrig/queryrig.gd").new()
	rig._booted = true  # do not auto-initialize real telemetry
	rig._inert = false
	rig._config = rig._DEFAULTS.duplicate()
	rig._config["enabled"] = true
	rig._config["flush_max_events"] = 99999
	rig._config["sample_rate"] = 0.0
	rig._session_id = "old"
	rig._last_event_ms = rig._now_ms() - 31 * 60 * 1000
	rig._sampled_in = false
	root.add_child(rig)
	rig.track("idle-rollover")
	check(rig._session_id != "old" and rig._queue.is_empty(), "sampled-out sessions roll over without a leaked event")
	rig._sampled_in = true
	var nested := {"score": 1}
	rig.track_fields({"nested": nested})
	nested["score"] = 99
	check(JSON.parse_string(rig._queue[0])["nested"]["score"] == 1, "queued properties are immutable")
	var before: int = rig._queue.size()
	rig.track_fields({"number": NAN})
	check(rig._queue.size() == before, "invalid number does not discard neighbouring events")
	var cycle := {}
	cycle["cycle"] = cycle
	check(not rig._valid_json(cycle), "cyclic properties are rejected without recursion overflow")
	cycle.clear()
	var deep := {}
	var current := deep
	for i in range(7):
		var child := {}
		current["child"] = child
		current = child
	current["scalar"] = 1
	check(rig._valid_json(deep), "eight container levels accepted")
	current["child"] = {}
	check(not rig._valid_json(deep), "ninth empty container rejected")
	check(rig._endpoint_problem("https://3fa91c0e.qrig.net/v1/events").is_empty(), "https endpoint accepted")
	check(rig._endpoint_problem("http://127.0.0.1:8788/v1/events").is_empty(), "loopback http endpoint accepted")
	check(not rig._endpoint_problem("").is_empty(), "missing endpoint refused")
	check(not rig._endpoint_problem("http://3fa91c0e.qrig.net/v1/events").is_empty(), "plain http off loopback refused")
	check(not rig._endpoint_problem("3fa91c0e.qrig.net/v1/events").is_empty(), "endpoint without a scheme refused")
	var a: String = rig._pseudonymous_player_id("device-1", "https://3fa91c0e.qrig.net/v1/events")
	check(a.length() == 32 and a == rig._pseudonymous_player_id("device-1", "https://3FA91C0E.qrig.net/v1/events"), "player id hash is stable per project host")
	check(a != rig._pseudonymous_player_id("device-1", "https://0b7e44d2.qrig.net/v1/events") and not a.contains("device-1"), "player id differs across projects and hides the device id")
	var lines: Array[String] = []
	for i in range(500):
		lines.append(JSON.stringify({"text": "中".repeat(300)}))
	var batches: Array = rig._split_batches(lines)
	var count := 0
	for batch in batches:
		count += batch.size()
		check(("[" + ",".join(batch) + "]").to_utf8_buffer().size() <= rig.FLUSH_MAX_BYTES, "batch fits UTF-8 wire budget")
	check(count == lines.size(), "batch splitting preserves all events")
	check(rig._note_key_refused("https://3fa91c0e.qrig.net/v1/events"), "first 401 warns")
	check(not rig._note_key_refused("https://3fa91c0e.qrig.net/v1/config"), "later 401s in the same dormant spell stay quiet")
	rig._note_success()
	check(rig._note_key_refused("https://3fa91c0e.qrig.net/v1/events"), "a 401 after the key works again warns again")
	rig._key_refused = false
	rig._DATA_DIR = "user://queryrig/regression-" + rig._uuid4()
	rig._QUEUE_DIR = rig._DATA_DIR + "/queue"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(rig._QUEUE_DIR))
	rig._config["enabled"] = "remote"
	rig._gate_enabled = false
	rig._dormant = true
	rig._thread = Thread.new()
	rig._thread.start(rig._worker_loop)
	rig.shutdown()
	var files: PackedStringArray = rig._queue_files()
	check(files.size() == 1 and rig._queue.is_empty(), "dormant shutdown persists pending events")
	for file in files:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(rig._QUEUE_DIR + "/" + file))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(rig._QUEUE_DIR))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(rig._DATA_DIR))
	rig.free()
	_test_control_characters()
	_test_calls_before_start()
	_test_settings_files()
	quit(0 if failures == 0 else 1)


# A rig that collects into memory only: started by hand, so no worker thread,
# no timers, and no network.
func _collecting_rig() -> Node:
	var rig = load("res://addons/queryrig/queryrig.gd").new()
	rig._booted = true
	rig._inert = false
	rig._config = rig._DEFAULTS.duplicate()
	rig._config["enabled"] = true
	rig._config["flush_max_events"] = 99999
	rig._session_id = "session"
	rig._last_event_ms = rig._now_ms()
	return rig


func _test_control_characters() -> void:
	var rig := _collecting_rig()
	var every := ""
	var escaped := ""
	for code in range(1, 0x20):
		every += char(code)
		escaped += {8: "\\b", 9: "\\t", 10: "\\n", 12: "\\f", 13: "\\r"}.get(code, "\\u%04x" % code)
	rig.track_fields({"text": every})
	check(rig._queue[0].contains('"text":"%s"' % escaped), "every control character is written as a JSON escape")
	rig.track_fields({"outer": {"k" + char(1): ["v" + char(11), "\\v", "\\" + char(11)]}})
	check(rig._queue[1].contains('{"k\\u0001":["v\\u000b","\\\\v","\\\\\\u000b"]}'),
		"nested keys and values are escaped, and a backslash before a v is left alone")
	rig.free()


# Settings for a real start that never touches the network: nothing is flushed
# before shutdown(), and shutdown() only writes to disk.
func _offline_config(changes: Dictionary = {}) -> Dictionary:
	var config := {"api_key": "regression", "endpoint": "http://127.0.0.1:9/v1/events", "enabled": true,
		"flush_interval_s": 999, "gate_poll_interval_s": 999, "flush_max_events": 99999}
	config.merge(changes, true)
	return config


# Stop a started rig and delete everything it wrote.
func _discard(rig: Node) -> void:
	rig.shutdown()
	if rig._DATA_DIR != "user://queryrig":
		for file in DirAccess.get_files_at(rig._QUEUE_DIR):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(rig._QUEUE_DIR + "/" + file))
		DirAccess.remove_absolute(ProjectSettings.globalize_path(rig._QUEUE_DIR))
		DirAccess.remove_absolute(ProjectSettings.globalize_path(rig._DATA_DIR))
	rig.free()


func _names(rig: Node) -> Array:
	return rig._queue.map(func(line): return JSON.parse_string(line).get("event_name", ""))


func _test_calls_before_start() -> void:
	var script = load("res://addons/queryrig/queryrig.gd")
	var rig = script.new()
	var nested := {"score": 1}
	rig.track("early_first", {"nested": nested})
	nested["score"] = 99
	rig.track("early_invalid", {"number": NAN})
	rig.set_player_id("studio-42")
	rig.track("early_second")
	OS.delay_msec(50)
	var started: int = rig._now_ms()
	rig.init(_offline_config())
	rig.track("after_start")
	check(_names(rig) == ["session_start", "early_first", "early_second", "after_start"],
		"events tracked before the start are sent after session_start, in order")
	var events: Array = rig._queue.map(func(line): return JSON.parse_string(line))
	check(events.all(func(ev): return ev["player_id"] == "studio-42"), "a player id set before the start is on every event, session_start included")
	check(events.all(func(ev): return ev["session_id"] == rig._session_id), "early events belong to the first session")
	check(events.size() == 4 and events[1]["timestamp"] <= started - 50 and events[0]["timestamp"] <= events[1]["timestamp"]
		and events[1]["nested"]["score"] == 1, "early events keep the time and the values they were tracked with")

	rig.shutdown()
	rig.track("after_shutdown")
	rig.init(_offline_config())
	check(_names(rig) == ["session_start"], "events tracked after shutdown are ignored, not saved up")
	check(rig._player_id == "studio-42", "a player id set by the game survives a restart of the SDK")
	_discard(rig)

	rig = script.new()
	rig.set_player_id("")
	rig.init(_offline_config())
	check(rig._player_id == rig._default_player_id(), "an empty early player id leaves the default")
	_discard(rig)

	for off in [{"enabled": false}, {"api_key": ""}, {"endpoint": ""}]:
		rig = script.new()
		rig.track("early")
		rig.init(_offline_config(off))
		check(rig._inert and rig._queue.is_empty() and rig._DATA_DIR == "user://queryrig", "early events are dropped without disk use when off: %s" % off)
		rig.init(_offline_config())
		check(_names(rig) == ["session_start"], "early events dropped by an off start do not come back: %s" % off)
		_discard(rig)

	rig = script.new()
	rig.track("early")
	rig.init(_offline_config({"sample_rate": 0.0}))
	check(rig._queue.is_empty(), "early events follow the session's sampling decision")
	_discard(rig)

	rig = script.new()
	for i in range(1005):
		rig.track("early_%d" % i)
	rig.init(_offline_config())
	var names := _names(rig)
	check(names.size() == 1001 and names[0] == "session_start" and names[1] == "early_5" and names[-1] == "early_1004",
		"early events are capped, dropping the oldest")
	_discard(rig)


func _test_settings_files() -> void:
	var script = load("res://addons/queryrig/queryrig.gd")
	check(script._config_paths(false, "C:/Games/Game/Game.exe", "Windows") == ["res://queryrig.json", "user://queryrig.json"],
		"no file beside the executable in the editor, or off desktop")
	for case in [
		["C:/Games/Game/Game.exe", "Windows", "C:/Games/Game/queryrig.json"],
		["/opt/game/game.x86_64", "Linux", "/opt/game/queryrig.json"],
		["/Applications/My Game.app/Contents/MacOS/My Game", "macOS", "/Applications/queryrig.json"],
		["/opt/game/game", "macOS", "/opt/game/queryrig.json"],
	]:
		check(script._config_paths(true, case[0], case[1]) == ["res://queryrig.json", case[2], "user://queryrig.json"],
			"exported on %s: the file beside the game comes between the other two" % case[1])

	var base := {"api_key": "k1", "endpoint": "https://one.example/v1/events", "enabled": "remote"}
	var full := '{"api_key": "k2", "endpoint": "https://two.example/v1/events", "note": "é"}'
	var bom8 := PackedByteArray([0xEF, 0xBB, 0xBF])
	var bom16 := PackedByteArray([0xFF, 0xFE])
	for case in [
		["plain file", full.to_utf8_buffer(), "k2", "https://two.example/v1/events", "remote"],
		["UTF-8 with a byte order mark", bom8 + full.to_utf8_buffer(), "k2", "https://two.example/v1/events", "remote"],
		["UTF-16 with a byte order mark", bom16 + full.to_utf16_buffer(), "k2", "https://two.example/v1/events", "remote"],
		["only a switch", '{"enabled": false}'.to_utf8_buffer(), "k1", "https://one.example/v1/events", false],
		["a key without an endpoint", '{"api_key": "k2"}'.to_utf8_buffer(), "k2", "", "remote"],
		["an endpoint without a key", '{"endpoint": "https://two.example/v1/events"}'.to_utf8_buffer(), "", "https://two.example/v1/events", "remote"],
		["broken JSON", (full.trim_suffix("}") + ",").to_utf8_buffer(), "", "", "remote"],
		["not an object", "[]".to_utf8_buffer(), "", "", "remote"],
		["empty file", PackedByteArray(), "", "", "remote"],
	]:
		var path := "user://regression-queryrig.json"
		var f := FileAccess.open(path, FileAccess.WRITE)
		f.store_buffer(case[1])
		f.close()
		var cfg := base.duplicate()
		script._apply_config_file(cfg, path)
		check(cfg == {"api_key": case[2], "endpoint": case[3], "enabled": case[4]}, "settings file, %s" % case[0])
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	var untouched := base.duplicate()
	script._apply_config_file(untouched, "user://regression-queryrig.json")
	check(untouched == base, "settings file, missing")
