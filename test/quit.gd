extends SceneTree

# Helper process for the quit checks in conformance.gd: closes the window the
# way the engine does, with the real autoload configured from the environment.
#
# User args: "accept" leaves auto_accept_quit on, so the request ends the game;
# "ask" turns it off, carries on after the request, and quits a moment later.

func _initialize() -> void:
	_run()


func _run() -> void:
	auto_accept_quit = "accept" in OS.get_cmdline_user_args()
	create_timer(10.0).timeout.connect(func() -> void: quit(3))
	await process_frame
	var rig := root.get_node("QueryRig")
	rig.track("quit_before_request")
	root.propagate_notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	root.close_requested.emit()
	rig.track("quit_after_request")
	if not auto_accept_quit:
		await create_timer(0.5).timeout
		rig.track("quit_carried_on")
		quit()
