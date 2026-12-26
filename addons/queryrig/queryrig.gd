extends Node

# QueryRig analytics SDK for Godot 4 — the reference implementation of the
# QueryRig engine SDK spec (docs/sdk-spec.md in the queryrig repo).
#
# Design contract, in order:
#  1. Telemetry behavior is a runtime decision — config file, env var, or the
#     remote gate. Never a rebuild.
#  2. Persist batches before sending; preserve identity for retries.
#     Caps, crashes before persistence, and disk failures can lose events.
#  3. Main-thread tracking validates and serializes; delivery I/O uses a worker.
#
# Usage (autoload "QueryRig", added by the editor plugin):
#   QueryRig.track("level_complete", {"level": 3, "duration_s": 82.5})

const SDK_VERSION := "0.2.3"

# Spec limits (server-enforced; we stay inside them when building batches).
const MAX_BATCH_EVENTS := 500
const FLUSH_MAX_BYTES := 200_000  # headroom under the 256 KB payload cap
const MEMORY_QUEUE_MAX := 10_000
const EARLY_EVENTS_MAX := 1_000
const SESSION_GAP_MS := 30 * 60 * 1000
const GATE_POLL_S := 300.0
const BACKOFF_BASE_MS := 5_000
const BACKOFF_CAP_MS := 5 * 60 * 1000
const REJECTED_FILE_MAX_BYTES := 262_144

const _DEFAULTS := {
	"api_key": "",
	"endpoint": "",
	"enabled": "remote",  # true | false | "remote"
	"flush_interval_s": 5.0,
	"flush_max_events": 100,
	"disk_queue_max_bytes": 8 * 1024 * 1024,
	"sample_rate": 1.0,
	"gate_poll_interval_s": GATE_POLL_S,
}

var _DATA_DIR := "user://queryrig"
var _QUEUE_DIR := "user://queryrig/queue"

var _config: Dictionary = {}
var _booted := false
var _inert := true  # no api_key or hard-off: track() is a no-op, zero network
var _ended := false  # shut down: calls are ignored, not held for the next start

# Events tracked before the first start, by scripts that run before this one
# (main thread only). init() queues them, or drops them if the SDK stays off.
var _early: Array[Dictionary] = []
var _early_since_ms := 0
var _early_dropped := 0

# Session state (main thread only).
var _session_id := ""
var _session_start_ms := 0
var _last_event_ms := 0
var _sampled_in := true
var _player_id := ""
var _game_player_id := ""  # from set_player_id(); wins over the device id

# Memory queue (shared with worker thread; guard with _queue_mutex).
var _queue: Array = []
var _queue_mutex := Mutex.new()
var _dropped_overflow := 0

# Worker thread and its job box.
var _thread: Thread
var _jobs: Array = []
var _jobs_mutex := Mutex.new()
var _jobs_sem := Semaphore.new()
var _quitting := false

# Delivery state (worker thread writes, main thread reads; guarded).
var _state_mutex := Mutex.new()
var _gate_enabled := true  # last known remote-gate answer
var _dormant := false  # 401 or gate-off: drop new events, keep disk queue
# Set by the first 401 and cleared once the key is accepted again, so a
# refused key is reported once per dormant spell, not on every gate poll.
var _key_refused := false
# 403 from the edge (plain HTTP, wrong path): a misconfigured endpoint that no
# retry can fix. Delivery stops until restart; queued batches are kept.
var _edge_blocked := false
var _consecutive_failures := 0
var _next_drain_ms := 0

# Event uploads must outlast the Worker's 15s ClickHouse timeout plus R2 fallback.
const EVENT_HTTP_TIMEOUT_MS := 30_000
const CONFIG_HTTP_TIMEOUT_MS := 5_000
var _flush_timer: Timer
var _gate_timer: Timer
var _crypto := Crypto.new()
var _crypto_mutex := Mutex.new()


# ---------------------------------------------------------------- lifecycle

func _ready() -> void:
	if not _booted:
		init()


## Resolve config and start the SDK. Called automatically as an autoload;
## call directly with overrides for tests or manual setup. Safe to re-call.
func init(overrides: Dictionary = {}) -> void:
	if not _on_main_thread():
		push_error("QueryRig: init must run on the main thread")
		return
	if _booted:
		shutdown()
	if not _queue.is_empty():
		push_error("QueryRig: cannot reconfigure while old events could not be persisted")
		return
	_config = _resolve_config(overrides)
	_booted = true
	_ended = false

	# NOTE: `enabled` is bool OR the String "remote"; GDScript errors on
	# String == bool comparisons, so always type-check before comparing.
	var enabled: Variant = _config["enabled"]
	if (enabled is bool and not enabled) or String(_config["api_key"]).is_empty():
		# Hard-off (or unconfigured): zero network calls, verifiable with a
		# packet capture. track() drops immediately.
		_inert = true
		_drop_early()
		return
	# A key needs its own project's endpoint, over HTTPS (spec §2.2). Without
	# one the SDK is just as inert, so a bad config never spins on retries.
	var problem := _endpoint_problem(String(_config["endpoint"]))
	if not problem.is_empty():
		push_error("QueryRig: %s; telemetry is off for this run" % problem)
		_inert = true
		_drop_early()
		return
	_inert = false
	_quitting = false
	_jobs.clear()
	_jobs_sem = Semaphore.new()
	_next_drain_ms = 0
	_consecutive_failures = 0
	_edge_blocked = false
	_key_refused = false
	# Never transfer a legacy/unrelated queue to a newly configured project.
	var identity := (String(_config["endpoint"]).trim_suffix("/") + "\n" + String(_config["api_key"])).sha256_text()
	_DATA_DIR = "user://queryrig/" + identity
	_QUEUE_DIR = _DATA_DIR + "/queue"

	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_QUEUE_DIR))
	_player_id = _default_player_id() if _game_player_id.is_empty() else _game_player_id
	_gate_enabled = _load_cached_gate() if enabled is String else true
	_dormant = not _gate_enabled

	_thread = Thread.new()
	_thread.start(_worker_loop)

	_flush_timer = Timer.new()
	_flush_timer.wait_time = maxf(0.1, float(_config["flush_interval_s"]))
	_flush_timer.autostart = true  # start() before the tree processes errors
	_flush_timer.timeout.connect(_on_flush_timer)
	add_child(_flush_timer)

	# Hard-on must still recover after a temporary authentication failure.
	_gate_timer = Timer.new()
	_gate_timer.wait_time = maxf(1.0, float(_config["gate_poll_interval_s"]))
	_gate_timer.autostart = true
	_gate_timer.timeout.connect(func() -> void: _post_job("gate"))
	add_child(_gate_timer)
	if enabled is String:
		_post_job("gate")

	# The session began when the game first tracked something.
	_start_session(_now_ms() if _early.is_empty() else _early_since_ms)
	if _sampled_in and _collecting():
		for ev in _early:
			_enqueue(_stamp(ev))
		if _early_dropped > 0:
			push_warning("QueryRig: more than %d events before the start; dropped %d oldest events" % [EARLY_EVENTS_MAX, _early_dropped])
	_drop_early()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_APPLICATION_PAUSED, NOTIFICATION_APPLICATION_FOCUS_OUT:
			if not _inert:
				_post_job("flush")
		NOTIFICATION_WM_CLOSE_REQUEST:
			# Only a request: the game may ask the player and carry on. Save now,
			# in case it ends badly; the real end is _exit_tree.
			if not _inert:
				_persist_queue()


func _exit_tree() -> void:
	shutdown()


## Interrupt HTTP, persist pending events, and join the worker thread.
## Blocking local disk operations can still take time or fail.
func shutdown() -> void:
	if not _on_main_thread():
		push_error("QueryRig: shutdown must run on the main thread")
		return
	_ended = true
	_drop_early()
	if _inert or not _booted or _quitting:
		_booted = false
		return
	_quitting = true
	_end_session()
	# Prioritize local persistence, not a backlog of network jobs.
	_jobs_mutex.lock()
	_jobs.clear()
	_jobs.append("quit")
	_jobs_mutex.unlock()
	_jobs_sem.post()
	if _thread and _thread.is_started():
		_thread.wait_to_finish()
	_thread = null
	for t in [_flush_timer, _gate_timer]:
		if t:
			t.queue_free()
	_flush_timer = null
	_gate_timer = null
	_booted = false
	_inert = true
	if not _queue.is_empty():
		push_warning("QueryRig: shutdown persistence failed; events remain memory-only")


# ---------------------------------------------------------------- public API

## Queue an event under a name on the main thread; no delivery I/O here.
##
## The name is sent as the `event_name` field, which is what the dashboard's
## query templates look for by default — it is a convention, not a requirement.
func track(event_name: String, props: Dictionary = {}) -> void:
	if not _on_main_thread():
		push_error("QueryRig: tracking must run on the main thread")
		return
	var fields := props.duplicate()
	fields["event_name"] = event_name
	track_fields(fields)


## Queue an event with no name — the fields are entirely yours.
##
## Nothing is reserved server-side: an event is any set of fields, and the only
## rule is that it carries at least one. Use this when the game already has its
## own vocabulary (`{"kind": "boss_defeated", ...}`) and point the dashboard's
## templates at that field instead of `event_name`.
func track_fields(props: Dictionary) -> void:
	if not _on_main_thread():
		push_error("QueryRig: tracking must run on the main thread")
		return
	if not _booted and not _ended:
		_hold_early(props)
		return
	if _inert or _quitting or not _collecting():
		return
	_maybe_rollover_session()
	_last_event_ms = _now_ms()
	if _sampled_in:
		if _valid_json(props):
			_enqueue(_stamp(props))
		else:
			push_warning("QueryRig: invalid event properties discarded")


## Override the default (device-derived) player id. Can be called before the SDK
## has started, for example from an autoload listed above it.
func set_player_id(id: String) -> void:
	if not _on_main_thread():
		push_error("QueryRig: set_player_id must run on the main thread")
		return
	_player_id = id
	_game_player_id = id


## Force an immediate flush (asynchronous — returns at once).
func flush() -> void:
	if not _inert:
		_post_job("flush")


## Re-check the remote gate now instead of waiting for the next poll
## (asynchronous). Useful after a connectivity change or from a debug menu.
func refresh_gate() -> void:
	if not _inert:
		_post_job("gate")


## Effective state, for game-side debug UI.
func is_enabled() -> bool:
	if _inert:
		return false
	_state_mutex.lock()
	var on := not _dormant and not _edge_blocked
	_state_mutex.unlock()
	return on


# ---------------------------------------------------------------- config

# Precedence (spec §2.1): built-in defaults < res://queryrig.json
# < queryrig.json beside an exported desktop game < user://queryrig.json
# < environment / command line.
func _resolve_config(overrides: Dictionary) -> Dictionary:
	var cfg := _DEFAULTS.duplicate()
	var beside := OS.has_feature("template") and OS.has_feature("pc")  # exported, and desktop
	for path in _config_paths(beside, OS.get_executable_path(), OS.get_name()):
		_apply_config_file(cfg, path)
	for pair in [["QUERYRIG_API_KEY", "api_key"], ["QUERYRIG_ENDPOINT", "endpoint"], ["QUERYRIG_ENABLED", "enabled"]]:
		if OS.has_environment(pair[0]):
			cfg[pair[1]] = OS.get_environment(pair[0])
	for arg in OS.get_cmdline_user_args():
		for pair in [["--queryrig-api-key=", "api_key"], ["--queryrig-endpoint=", "endpoint"], ["--queryrig-enabled=", "enabled"]]:
			if arg.begins_with(pair[0]):
				cfg[pair[1]] = arg.substr(pair[0].length())
	for k in overrides:
		cfg[k] = overrides[k]
	cfg["enabled"] = _parse_enabled(cfg["enabled"])
	return cfg


static func _config_paths(beside: bool, executable: String, os_name: String) -> Array[String]:
	var paths: Array[String] = ["res://queryrig.json"]
	if beside:
		var dir := executable.get_base_dir()
		if os_name == "macOS" and dir.ends_with(".app/Contents/MacOS"):
			dir = dir.get_base_dir().get_base_dir().get_base_dir()  # what holds the .app
		paths.append(dir.path_join("queryrig.json"))
	paths.append("user://queryrig.json")
	return paths


# Merge one settings file into cfg. The key and endpoint are one setting: a file
# that names either replaces both, so two files can never be mixed into the
# address of a project neither meant. A file that cannot be understood may have
# named another project, so it clears them as well.
static func _apply_config_file(cfg: Dictionary, path: String) -> void:
	if not FileAccess.file_exists(path):
		return
	var bytes := FileAccess.get_file_as_bytes(path)
	# Windows editors can save UTF-16, always with a byte order mark.
	var utf16 := bytes.slice(0, 2) in [PackedByteArray([0xFF, 0xFE]), PackedByteArray([0xFE, 0xFF])]
	var json := JSON.new()
	var error := json.parse(bytes.get_string_from_utf16() if utf16 else bytes.get_string_from_utf8())
	if error != OK or not json.data is Dictionary:
		var reason := "line %d: %s" % [json.get_error_line() + 1, json.get_error_message()] if error != OK else "not an object"
		push_error("QueryRig: %s is not valid JSON (%s); telemetry is off unless a later source sets both api_key and endpoint" % [path, reason])
		cfg["api_key"] = ""
		cfg["endpoint"] = ""
		return
	var parsed: Dictionary = json.data
	if parsed.has("api_key") or parsed.has("endpoint"):
		if not parsed.has_all(["api_key", "endpoint"]) and not (str(cfg["api_key"]) + str(cfg["endpoint"])).is_empty():
			push_warning("QueryRig: %s sets only one of api_key and endpoint; they belong together, so the other is not taken from an earlier settings file" % path)
		cfg["api_key"] = ""
		cfg["endpoint"] = ""
	for k in parsed:
		if cfg.has(k):  # unknown fields ignored (forward compat)
			cfg[k] = parsed[k]


## Why `url` cannot be an ingest endpoint, or "" if it can: HTTPS to any host,
## or plain HTTP to a loopback address for local development.
static func _endpoint_problem(url: String) -> String:
	if url.strip_edges().is_empty():
		return "no endpoint configured (copy it from the project's Keys tab)"
	var u := _parse_url(url)
	if u.is_empty() or not (url.begins_with("https://") or url.begins_with("http://")):
		return "endpoint %s is not a URL" % url
	if u["scheme"] == "http" and not (String(u["host"]).to_lower() in ["127.0.0.1", "localhost", "[::1]", "::1"]):
		return "endpoint %s must use https://" % url
	return ""


static func _parse_enabled(v) -> Variant:
	if v is bool:
		return v
	var s := String(v).to_lower()
	if s in ["true", "1", "on", "yes"]:
		return true
	if s in ["false", "0", "off", "no"]:
		return false
	return "remote"


# ---------------------------------------------------------------- sessions

func _start_session(at_ms: int) -> void:
	_session_id = _uuid4()
	_session_start_ms = at_ms
	_last_event_ms = _now_ms()
	# Per-session sampling (spec §3.8): decide once so sampled-in sessions
	# are complete and funnels stay coherent.
	var rate := clampf(float(_config["sample_rate"]), 0.0, 1.0)
	_sampled_in = (hash(_session_id) & 0x7fffffff) % 10_000 < int(rate * 10_000)
	if _sampled_in and _collecting():
		_enqueue(_stamp({"event_name": "session_start", "timestamp": at_ms}))


func _end_session() -> void:
	if _session_id.is_empty() or not _sampled_in or not _collecting():
		return
	var duration := (_now_ms() - _session_start_ms) / 1000.0
	_enqueue(_stamp({"event_name": "session_end", "duration_s": duration}))


func _maybe_rollover_session() -> void:
	if _last_event_ms > 0 and _now_ms() - _last_event_ms > SESSION_GAP_MS:
		_start_session(_now_ms())


# ---------------------------------------------------------------- queueing

# Before the start there is no config, session, or device id yet. Keep a snapshot
# with what is known now; init() stamps the rest.
func _hold_early(props: Dictionary) -> void:
	if not _valid_json(props):
		push_warning("QueryRig: invalid event properties discarded")
		return
	var ev := props.duplicate(true)
	if _early.is_empty():
		_early_since_ms = _now_ms()
	if not ev.has("timestamp"):
		ev["timestamp"] = _now_ms()
	if not ev.has("player_id") and not _game_player_id.is_empty():
		ev["player_id"] = _game_player_id
	_early.append(ev)
	if _early.size() > EARLY_EVENTS_MAX:
		_early.pop_front()
		_early_dropped += 1


func _drop_early() -> void:
	_early.clear()
	_early_dropped = 0


# Stamp everything at enqueue time (spec §3.3) so retries can't change the
# event. Explicit values in props win over SDK defaults.
#
# Values are sent as their natural JSON types; the server coerces every scalar
# to a string so each field has one predictable type to query. Never
# pre-stringify here — that would lose the distinction between "not sent" and
# "sent empty".
func _stamp(props: Dictionary) -> Dictionary:
	var ev := props.duplicate(true)
	if not ev.has("event_id"):
		ev["event_id"] = _uuid4()
	if not ev.has("timestamp"):
		ev["timestamp"] = _now_ms()
	if not ev.has("session_id"):
		ev["session_id"] = _session_id
	if not ev.has("player_id"):
		ev["player_id"] = _player_id
	if not ev.has("platform"):
		ev["platform"] = OS.get_name().to_lower()
	if not ev.has("build_version"):
		ev["build_version"] = str(ProjectSettings.get_setting("application/config/version", ""))
	return ev


func _enqueue(ev: Dictionary) -> void:
	if not _valid_json(ev):
		push_warning("QueryRig: invalid event discarded")
		return
	var line := _escape_controls(JSON.stringify(ev))
	if line.to_utf8_buffer().size() + 2 > FLUSH_MAX_BYTES:
		push_warning("QueryRig: oversized event discarded")
		return
	var request_flush := false
	_queue_mutex.lock()
	_queue.append(line)  # immutable snapshot; no caller-owned nested objects
	while _queue.size() > MEMORY_QUEUE_MAX:  # drop OLDEST on overflow
		_queue.pop_front()
		_dropped_overflow += 1
	request_flush = _queue.size() >= int(_config["flush_max_events"])
	_queue_mutex.unlock()
	if request_flush:
		_post_job("flush")


func _on_flush_timer() -> void:
	_queue_mutex.lock()
	var pending := _queue.size()
	_queue_mutex.unlock()
	if pending > 0:
		_post_job("flush")
	else:
		_post_job("drain")  # idle intervals still trickle the disk queue


func _collecting() -> bool:
	var enabled: Variant = _config["enabled"]
	if enabled is bool:
		return enabled
	# Remote mode drops new events while dormant (spec §3.2), including after
	# an upload 401 the gate has not confirmed yet: a disabled key stops
	# collection at once, not at the next gate poll.
	_state_mutex.lock()
	var on := _gate_enabled and not _dormant
	_state_mutex.unlock()
	return on


# ---------------------------------------------------------------- worker

func _post_job(job: String) -> void:
	_jobs_mutex.lock()
	if _quitting or _jobs.has(job):
		_jobs_mutex.unlock()
		return
	_jobs.append(job)
	_jobs_mutex.unlock()
	_jobs_sem.post()


func _worker_loop() -> void:
	while true:
		_jobs_sem.wait()
		_jobs_mutex.lock()
		var job = _jobs.pop_front() if not _jobs.is_empty() else null
		_jobs_mutex.unlock()
		match job:
			"quit":
				_do_flush()  # persist only; network is disabled while quitting
				break
			"flush":
				_do_flush()
			"drain":
				_drain_disk_one()
			"gate":
				_do_gate_check()


func _do_flush() -> void:
	_persist_queue()
	if not _quitting:
		_drain_disk_one()


# Persist immutable events in spec-sized batches before any send attempt.
# Configured queue caps and storage failures remain limits on durability.
# Runs on the worker, and on the main thread when the window is asked to close.
func _persist_queue() -> void:
	_queue_mutex.lock()
	var events: Array = _queue
	_queue = []
	var dropped := _dropped_overflow
	_dropped_overflow = 0
	_queue_mutex.unlock()
	if dropped > 0:
		push_warning("QueryRig: memory queue overflowed; dropped %d oldest events" % dropped)
	var lines: Array[String] = []
	for line in events:
		lines.append(line)

	for batch in _split_batches(lines):
		if not _spill_to_disk(batch):
			_queue_mutex.lock()
			_queue = batch + _queue
			while _queue.size() > MEMORY_QUEUE_MAX:
				_queue.pop_front()
				_dropped_overflow += 1
			_queue_mutex.unlock()


static func _split_batches(lines: Array[String]) -> Array:
	var batches := []
	var current: Array[String] = []
	var bytes := 2
	for line in lines:
		var n := line.to_utf8_buffer().size() + 1
		if current.size() >= MAX_BATCH_EVENTS or (bytes + n > FLUSH_MAX_BYTES and not current.is_empty()):
			batches.append(current)
			current = []
			bytes = 2
		current.append(line)
		bytes += n
	if not current.is_empty():
		batches.append(current)
	return batches


# One batch -> one POST. Pure delivery attempt — the CALLER decides what to
# do with the lines, so a disk-drained batch is never re-spilled into a
# duplicate file. Returns "delivered" | "rejected" | "retryable" | "dormant".
func _send_batch(lines: Array[String]) -> String:
	_state_mutex.lock()
	var blocked := _dormant or _edge_blocked or _now_ms() < _next_drain_ms
	_state_mutex.unlock()
	if _quitting or blocked:
		return "retryable"
	var body := "[" + ",".join(lines) + "]"
	var res := _http(HTTPClient.METHOD_POST, String(_config["endpoint"]), body, EVENT_HTTP_TIMEOUT_MS)

	if res["ok"] and res["code"] == 200:
		var parsed = JSON.parse_string(String(res["body"]))
		if not parsed is Dictionary or not parsed.get("accepted") is float or not parsed.get("rejected") is float:
			_note_failure()
			return "retryable"
		if parsed["accepted"] < 0 or parsed["rejected"] < 0 or parsed["accepted"] + parsed["rejected"] != lines.size():
			_note_failure()
			return "retryable"
		_note_success()
		if parsed is Dictionary and int(parsed.get("rejected", 0)) > 0:
			push_warning("QueryRig: server rejected %d event(s): %s" % [
				int(parsed["rejected"]), JSON.stringify(parsed.get("results", []))])
		return "delivered"

	if res["ok"] and res["code"] == 401:
		# Key unknown/disabled: go dormant, keep events on disk, let the gate
		# poll decide when to wake up (spec §1 responses).
		_state_mutex.lock()
		_dormant = true
		_state_mutex.unlock()
		_note_key_refused(String(_config["endpoint"]))
		return "dormant"

	if res["ok"] and res["code"] == 403:
		# The edge refused the request before QueryRig saw it (spec §1): plain
		# HTTP or a path outside the ingest API. Resending cannot succeed, and
		# the events are valid, so keep them and stop until restart.
		_state_mutex.lock()
		var first := not _edge_blocked
		_edge_blocked = true
		_state_mutex.unlock()
		if first:
			push_error("QueryRig: %s refused the upload at the edge (HTTP 403). Check the endpoint on the project's Keys tab; queued events are kept and delivery is stopped until restart." % _config["endpoint"])
		return "dormant"

	if res["ok"] and (res["code"] == 400 or res["code"] == 413):
		# Non-retryable: integration bug. The caller keeps a capped record.
		push_warning("QueryRig: batch rejected with HTTP %d — dropped (see %s/rejected.ndjson)" % [res["code"], _DATA_DIR])
		return "rejected"

	# Network error (an unresolvable, DNS-blocked host included), timeout,
	# 5xx: retryable with backoff.
	_note_failure()
	return "retryable"


# ---------------------------------------------------------------- disk queue

func _spill_to_disk(lines: Array[String]) -> bool:
	var name := "%s/%d_%s.ndjson" % [_QUEUE_DIR, _now_ms(), _uuid4()]
	var f := FileAccess.open(name + ".tmp", FileAccess.WRITE)
	if not f:
		push_warning("QueryRig: cannot persist %d events; retaining in memory" % lines.size())
		return false
	f.store_string("\n".join(lines))
	f.flush()
	var error := f.get_error()
	f.close()
	if error != OK:
		return false
	if DirAccess.rename_absolute(ProjectSettings.globalize_path(name + ".tmp"), ProjectSettings.globalize_path(name)) != OK:
		return false
	_enforce_disk_cap()
	return true


func _queue_files() -> PackedStringArray:
	var dir := DirAccess.open(_QUEUE_DIR)
	if not dir:
		return PackedStringArray()
	var files := PackedStringArray()
	for file in dir.get_files():
		if file.ends_with(".ndjson"):
			files.append(file)
	files.sort()  # timestamp-named => oldest first
	return files


func _enforce_disk_cap() -> void:
	var cap := int(_config["disk_queue_max_bytes"])
	var files := _queue_files()
	var total := 0
	var sizes := {}
	for file in files:
		var f := FileAccess.open(_QUEUE_DIR + "/" + file, FileAccess.READ)
		var sz := f.get_length() if f else 0
		if f:
			f.close()
		sizes[file] = sz
		total += sz
	var i := 0
	while total > cap and i < files.size():  # drop OLDEST first
		DirAccess.remove_absolute(ProjectSettings.globalize_path(_QUEUE_DIR + "/" + files[i]))
		push_warning("QueryRig: disk cap evicted an oldest batch")
		total -= sizes[files[i]]
		i += 1


# Send at most one disk batch (spec §3.6: a trickle, not a burst), honoring
# the failure backoff. Original event_ids/timestamps ride along unchanged.
func _drain_disk_one() -> void:
	if _quitting:
		return
	_state_mutex.lock()
	var blocked := _dormant or _edge_blocked or _now_ms() < _next_drain_ms
	_state_mutex.unlock()
	if blocked:
		return
	var files := _queue_files()
	if files.is_empty():
		return
	var path := _QUEUE_DIR + "/" + files[0]
	var stored := FileAccess.open(path, FileAccess.READ)
	if not stored:
		return  # a read error is not an empty, acknowledged file
	var text := stored.get_as_text()
	if stored.get_error() not in [OK, ERR_FILE_EOF]:
		return
	stored.close()
	var lines: Array[String] = []
	for line in text.split("\n"):
		if not line.strip_edges().is_empty():
			lines.append(_escape_controls(line))  # 0.2.2 and earlier saved them raw
	if lines.is_empty():
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
		return
	var parts := _split_batches(lines)
	if parts.size() > 1:
		# Escaping made a saved batch too long for one request: save it again in
		# parts. A crash in between only resends, as below.
		for part in parts:
			if not _spill_to_disk(part):
				return
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
		return
	match _send_batch(lines):
		"delivered":
			# Delete only after success — a crash in between resends, and the
			# server dedupes on event_id (same contract as the server's own
			# R2 replay).
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
		"rejected":
			_append_rejected(lines)
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
		_:  # retryable (backoff set) or dormant: leave the file for later
			pass


func _append_rejected(lines: Array[String]) -> void:
	var path := _DATA_DIR + "/rejected.ndjson"
	if FileAccess.file_exists(path) and FileAccess.get_file_as_bytes(path).size() > REJECTED_FILE_MAX_BYTES:
		return  # capped, best-effort
	var f := FileAccess.open(path, FileAccess.READ_WRITE if FileAccess.file_exists(path) else FileAccess.WRITE)
	if f:
		f.seek_end()
		f.store_string("\n".join(lines) + "\n")
		f.close()


func _note_success() -> void:
	_state_mutex.lock()
	_consecutive_failures = 0
	_next_drain_ms = 0
	_key_refused = false
	_state_mutex.unlock()


# Warns on the first 401 of a dormant spell; true when it did.
func _note_key_refused(url: String) -> bool:
	_state_mutex.lock()
	var first := not _key_refused
	_key_refused = true
	_state_mutex.unlock()
	if first:
		push_warning("QueryRig: %s refused the ingest key (HTTP 401). It may be disabled, rotated, or from another project; check the Keys tab. Events stay queued and sending resumes when the key is enabled." % url)
	return first


func _note_failure() -> void:
	_state_mutex.lock()
	_consecutive_failures += 1
	var backoff: int = min(BACKOFF_BASE_MS * (1 << min(_consecutive_failures - 1, 10)), BACKOFF_CAP_MS)
	backoff += int(backoff * randf_range(-0.2, 0.2))  # jitter
	_next_drain_ms = _now_ms() + backoff
	_state_mutex.unlock()


# ---------------------------------------------------------------- remote gate

func _do_gate_check() -> void:
	_state_mutex.lock()
	var edge_blocked := _edge_blocked
	_state_mutex.unlock()
	if _quitting or edge_blocked:
		return
	var url := _origin(String(_config["endpoint"])) + "/v1/config"
	var res := _http(HTTPClient.METHOD_GET, url, "", CONFIG_HTTP_TIMEOUT_MS)
	var enabled: Variant = null
	if res["ok"] and res["code"] == 200:
		var parsed = JSON.parse_string(String(res["body"]))
		if parsed is Dictionary and parsed.has("enabled"):
			enabled = bool(parsed["enabled"])
	elif res["ok"] and res["code"] == 401:
		enabled = false
		_note_key_refused(url)
	# On fetch failure (offline, unresolvable host, 5xx, an edge 403) keep the
	# cached answer (spec §3.2): losing data over a flaky config fetch is worse
	# than sending. An edge 403 on events is what stops delivery.
	if enabled == null:
		return
	_save_cached_gate(enabled)
	_state_mutex.lock()
	_gate_enabled = enabled
	_dormant = not enabled
	if enabled:
		_key_refused = false
	_state_mutex.unlock()


func _load_cached_gate() -> bool:
	var f := FileAccess.open(_DATA_DIR + "/gate.json", FileAccess.READ)
	if f:
		var parsed = JSON.parse_string(f.get_as_text())
		if parsed is Dictionary and parsed.has("enabled"):
			return bool(parsed["enabled"])
	return true  # first run: default enabled


func _save_cached_gate(enabled: bool) -> void:
	var f := FileAccess.open(_DATA_DIR + "/gate.json", FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify({"enabled": enabled}))
		f.close()


# ---------------------------------------------------------------- HTTP

# Blocking request on the worker thread via HTTPClient (spec §3.9: no
# per-request HTTPRequest nodes, no main-thread I/O).
func _http(method: int, url: String, body: String, timeout_ms: int) -> Dictionary:
	var u := _parse_url(url)
	if u.is_empty():
		return {"ok": false, "code": 0, "body": ""}
	var client := HTTPClient.new()
	var tls: TLSOptions = TLSOptions.client() if u["scheme"] == "https" else null
	if client.connect_to_host(u["host"], u["port"], tls) != OK:
		return {"ok": false, "code": 0, "body": ""}
	var deadline := Time.get_ticks_msec() + timeout_ms

	while client.get_status() in [HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_RESOLVING]:
		client.poll()
		if _quitting or Time.get_ticks_msec() > deadline:
			return {"ok": false, "code": 0, "body": ""}
		OS.delay_msec(5)
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		return {"ok": false, "code": 0, "body": ""}

	var headers := [
		"Content-Type: application/json",
		"Authorization: Bearer " + String(_config["api_key"]),
		"User-Agent: queryrig-godot/" + SDK_VERSION,
	]
	if client.request(method, u["path"], headers, body) != OK:
		return {"ok": false, "code": 0, "body": ""}
	while client.get_status() == HTTPClient.STATUS_REQUESTING:
		client.poll()
		if _quitting or Time.get_ticks_msec() > deadline:
			return {"ok": false, "code": 0, "body": ""}
		OS.delay_msec(5)
	if not client.has_response():
		return {"ok": false, "code": 0, "body": ""}

	var code := client.get_response_code()
	var buf := PackedByteArray()
	while client.get_status() == HTTPClient.STATUS_BODY:
		if _quitting or Time.get_ticks_msec() > deadline:
			return {"ok": false, "code": 0, "body": ""}
		client.poll()
		var chunk := client.read_response_body_chunk()
		if chunk.size() > 0:
			buf.append_array(chunk)
		elif Time.get_ticks_msec() > deadline:
			return {"ok": false, "code": 0, "body": ""}
		else:
			OS.delay_msec(2)
	client.close()
	return {"ok": true, "code": code, "body": buf.get_string_from_utf8()}


static func _parse_url(url: String) -> Dictionary:
	var scheme := "http"
	var rest := url
	if url.begins_with("https://"):
		scheme = "https"
		rest = url.substr(8)
	elif url.begins_with("http://"):
		rest = url.substr(7)
	elif url.is_empty():
		return {}
	var slash := rest.find("/")
	var hostport := rest if slash == -1 else rest.substr(0, slash)
	var path := "/" if slash == -1 else rest.substr(slash)
	var host := hostport
	var port := 443 if scheme == "https" else 80
	var colon := hostport.rfind(":")
	if colon != -1:
		host = hostport.substr(0, colon)
		port = int(hostport.substr(colon + 1))
	if host.is_empty():
		return {}
	return {"scheme": scheme, "host": host, "port": port, "path": path}


static func _origin(url: String) -> String:
	var u := _parse_url(url)
	if u.is_empty():
		return ""
	var default_port: int = 443 if u["scheme"] == "https" else 80
	var port_part: String = "" if u["port"] == default_port else ":%d" % u["port"]
	return "%s://%s%s" % [u["scheme"], u["host"], port_part]


# ---------------------------------------------------------------- utils

# The default player id is pseudonymous: a hash of the device id scoped to the
# project's ingest host, so the raw hardware id never leaves the device and two
# games on one machine cannot be linked by it. The host (not the key) is the
# scope, so rotating the key keeps every player's id.
func _default_player_id() -> String:
	var raw := OS.get_unique_id()
	if raw.is_empty():
		# Some platforms return "": persist a random device id instead. It lives
		# outside the endpoint/key namespace so a key rotation keeps it.
		var path := "user://queryrig/device_id"
		if FileAccess.file_exists(path):
			raw = FileAccess.get_file_as_string(path).strip_edges()
		if raw.is_empty():
			raw = _uuid4()
			DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("user://queryrig"))
			var f := FileAccess.open(path, FileAccess.WRITE)
			if f:
				f.store_string(raw)
				f.close()
	return _pseudonymous_player_id(raw, String(_config["endpoint"]))


static func _pseudonymous_player_id(raw: String, endpoint: String) -> String:
	var host := String(_parse_url(endpoint).get("host", "")).to_lower()
	return ("queryrig-player\n" + host + "\n" + raw).sha256_text().substr(0, 32)


func _uuid4() -> String:
	_crypto_mutex.lock()
	var b := _crypto.generate_random_bytes(16)
	_crypto_mutex.unlock()
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	var hex := b.hex_encode()
	return "%s-%s-%s-%s-%s" % [hex.substr(0, 8), hex.substr(8, 4), hex.substr(12, 4), hex.substr(16, 4), hex.substr(20, 12)]


static func _now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


# JSON.stringify leaves most control characters raw and writes U+000B as "\v".
# Neither is valid JSON, and the server refuses the whole batch over one of them.
# This works on serialized text, so it also repairs lines already on disk.
static func _escape_controls(line: String) -> String:
	if line.strip_escapes().length() != line.length():  # rare, so checked first
		for code in range(1, 0x20):  # a String cannot hold U+0000
			line = line.replace(char(code), "\\u%04x" % code)
	if not line.contains("\\v"):
		return line
	# Step over whole escapes, so the "v" after an escaped backslash stays.
	var out := ""
	var from := 0
	var at := line.find("\\")
	while at != -1:
		if line.substr(at + 1, 1) == "v":
			out += line.substr(from, at - from) + "\\u000b"
			from = at + 2
		at = line.find("\\", at + 2)
	return out + line.substr(from)


static func _valid_json(value: Variant, depth: int = 0) -> bool:
	if depth >= 8 and (value is Dictionary or value is Array):
		return false  # also bounds cyclic containers
	if value is Dictionary:
		for key in value:
			if not key is String or not _valid_json(value[key], depth + 1):
				return false
		return true
	if value is Array:
		for item in value:
			if not _valid_json(item, depth + 1):
				return false
		return true
	if value is float:
		return is_finite(value)
	return value == null or value is String or value is bool or value is int


static func _on_main_thread() -> bool:
	return OS.get_thread_caller_id() == OS.get_main_thread_id()
