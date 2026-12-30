extends Control

const URL := "https://api.groq.com/openai/v1/audio/translations"
const KEY_FILE := "user://key.txt"
const END_SILENCE := 0.7   # sentence end
const FLUSH_SILENCE := 4.0 # play last sentence after this
const MAX_LEN := 12.0
const OUT_RATE := 16000

var capture: AudioEffectCapture
var mic: AudioStreamPlayer
var http: HTTPRequest
var key_edit: LineEdit
var speaker_mode: CheckButton
var level: ProgressBar
var threshold: HSlider
var log_box: RichTextLabel
var status: Label
var ping: HTTPRequest
var button: Button

var running := false
var busy := false
var segment := PackedVector2Array()
var voiced := 0.0
var silence := 0.0
var idle := 0.0
var captured := 0
var to_translate: Array = []  # {id, wav}
var to_speak: Array = []      # {id, text}

func _ready() -> void:
	_build_ui()
	AudioServer.add_bus()
	var bus := AudioServer.bus_count - 1
	AudioServer.set_bus_name(bus, "Rec")
	AudioServer.set_bus_mute(bus, true)
	capture = AudioEffectCapture.new()
	AudioServer.add_bus_effect(bus, capture)
	mic = AudioStreamPlayer.new()
	mic.stream = AudioStreamMicrophone.new()
	mic.bus = "Rec"
	add_child(mic)
	http = HTTPRequest.new()
	http.timeout = 60
	http.use_threads = true
	http.request_completed.connect(_on_done)
	add_child(http)
	ping = HTTPRequest.new()
	ping.timeout = 20
	ping.use_threads = true
	ping.request_completed.connect(_on_ping)
	add_child(ping)
	if FileAccess.file_exists(KEY_FILE):
		key_edit.text = FileAccess.get_file_as_string(KEY_FILE)
	OS.request_permission("android.permission.RECORD_AUDIO")

func _build_ui() -> void:
	var t := Theme.new()
	t.default_font_size = 28
	theme = t
	var box := VBoxContainer.new()
	box.set_anchors_and_offsets_preset(PRESET_FULL_RECT, PRESET_MODE_MINSIZE, 32)
	box.offset_top = 80
	add_child(box)
	key_edit = LineEdit.new()
	key_edit.placeholder_text = "Groq API key"
	key_edit.secret = true
	box.add_child(key_edit)
	speaker_mode = CheckButton.new()
	speaker_mode.text = "Speaker mode (no earphone)"
	box.add_child(speaker_mode)
	var l := Label.new()
	l.text = "Mic level / noise threshold"
	box.add_child(l)
	level = ProgressBar.new()
	level.max_value = 0.2
	level.step = 0.001
	level.show_percentage = false
	level.custom_minimum_size.y = 24
	box.add_child(level)
	threshold = HSlider.new()
	threshold.min_value = 0.003
	threshold.max_value = 0.2
	threshold.step = 0.001
	threshold.value = 0.02
	threshold.custom_minimum_size.y = 56
	box.add_child(threshold)
	button = Button.new()
	button.text = "START"
	button.custom_minimum_size.y = 110
	button.pressed.connect(_toggle)
	box.add_child(button)
	var test := Button.new()
	test.text = "TEST VOICE"
	test.custom_minimum_size.y = 80
	test.pressed.connect(func(): _speak("Hello. The voice is working."))
	box.add_child(test)
	status = Label.new()
	status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(status)
	var panel := PanelContainer.new()
	panel.size_flags_vertical = SIZE_EXPAND_FILL
	box.add_child(panel)
	log_box = RichTextLabel.new()
	log_box.scroll_following = true
	log_box.add_theme_font_size_override("normal_font_size", 40)
	panel.add_child(log_box)

func _log(s: String) -> void:
	status.text = s

func _speak(text: String) -> void:
	var voices := DisplayServer.tts_get_voices_for_language("en")
	if voices.is_empty():
		_log("No English TTS voice on this phone")
		return
	DisplayServer.tts_speak(text, voices[0])

func _explain(result: int, code: int) -> String:
	if result == HTTPRequest.RESULT_TIMEOUT:
		return "Timeout: cannot reach Groq. Try other Wi-Fi/data or VPN"
	if result != HTTPRequest.RESULT_SUCCESS:
		return "Network error %d" % result
	if code == 401:
		return "Wrong API key (401)"
	if code == 403:
		return "Blocked by Groq (403). Try VPN"
	if code == 429:
		return "Too many requests (429). Wait a minute"
	return "HTTP error %d" % code

func _on_ping(result: int, code: int, _h: PackedStringArray, _b: PackedByteArray) -> void:
	if result == HTTPRequest.RESULT_SUCCESS and code == 200:
		_log("Groq connected. Listening...")
	else:
		_log(_explain(result, code))

func _toggle() -> void:
	if not running:
		if key_edit.text.strip_edges() == "":
			_log("Enter API key first")
			return
		if OS.get_name() == "Android" and not OS.request_permission("android.permission.RECORD_AUDIO"):
			_log("Allow microphone, then press START again")
			return
		var f := FileAccess.open(KEY_FILE, FileAccess.WRITE)
		f.store_string(key_edit.text.strip_edges())
		f.close()
		_log("Checking connection...")
		ping.cancel_request()
		ping.request("https://api.groq.com/openai/v1/models", ["Authorization: Bearer " + key_edit.text.strip_edges()])
		capture.clear_buffer()
		mic.play()
	else:
		mic.stop()
		http.cancel_request()
		DisplayServer.tts_stop()
		busy = false
		to_translate.clear()
		to_speak.clear()
		captured = 0
		_reset_segment()
	running = not running
	button.text = "STOP" if running else "START"

func _reset_segment() -> void:
	segment = PackedVector2Array()
	voiced = 0.0
	silence = 0.0

func _process(delta: float) -> void:
	if not running:
		return
	_listen()
	_translate_next()
	_speak_next(delta)

func _listen() -> void:
	var n := capture.get_frames_available()
	if n <= 0:
		return
	var buf := capture.get_buffer(n)
	if speaker_mode.button_pressed and DisplayServer.tts_is_speaking():
		_reset_segment()
		return
	var rate := AudioServer.get_mix_rate()
	var sum := 0.0
	for v in buf:
		var m := (v.x + v.y) * 0.5
		sum += m * m
	var rms := sqrt(sum / buf.size())
	var dur := buf.size() / rate
	level.value = rms
	segment.append_array(buf)
	if rms > threshold.value:
		voiced += dur
		silence = 0.0
		idle = 0.0
	else:
		silence += dur
		idle += dur
		if voiced == 0.0 and segment.size() > rate * 0.3:
			segment = segment.slice(segment.size() - int(rate * 0.3))
	var too_long := segment.size() > rate * MAX_LEN
	if (voiced > 0.0 and silence >= END_SILENCE) or too_long:
		if voiced >= 0.4:
			to_translate.append({"id": captured, "wav": _to_wav(segment, rate)})
			captured += 1
		_reset_segment()

func _to_wav(frames: PackedVector2Array, rate: float) -> PackedByteArray:
	var step := rate / OUT_RATE
	var count := int(frames.size() / step)
	var pcm := PackedByteArray()
	pcm.resize(count * 2)
	for i in count:
		var v := frames[int(i * step)]
		pcm.encode_s16(i * 2, int(clampf((v.x + v.y) * 0.5, -1.0, 1.0) * 32767))
	var h := PackedByteArray()
	h.resize(44)
	for i in 4:
		h[i] = "RIFF".unicode_at(i)
		h[8 + i] = "WAVE".unicode_at(i)
		h[12 + i] = "fmt ".unicode_at(i)
		h[36 + i] = "data".unicode_at(i)
	h.encode_u32(4, 36 + pcm.size())
	h.encode_u32(16, 16)
	h.encode_u16(20, 1)
	h.encode_u16(22, 1)
	h.encode_u32(24, OUT_RATE)
	h.encode_u32(28, OUT_RATE * 2)
	h.encode_u16(32, 2)
	h.encode_u16(34, 16)
	h.encode_u32(40, pcm.size())
	h.append_array(pcm)
	return h

func _translate_next() -> void:
	if busy or to_translate.is_empty():
		return
	var b := "----godotboundary"
	var body := PackedByteArray()
	for field in [["model", "whisper-large-v3"], ["response_format", "json"], ["temperature", "0"]]:
		body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % [b, field[0], field[1]]).to_utf8_buffer())
	body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n" % b).to_utf8_buffer())
	body.append_array(to_translate[0].wav)
	body.append_array(("\r\n--%s--\r\n" % b).to_utf8_buffer())
	var headers := ["Authorization: Bearer " + key_edit.text.strip_edges(), "Content-Type: multipart/form-data; boundary=" + b]
	busy = http.request_raw(URL, headers, HTTPClient.METHOD_POST, body) == OK

func _on_done(result: int, code: int, _h: PackedStringArray, body: PackedByteArray) -> void:
	busy = false
	var item: Dictionary = to_translate.pop_front()
	var text := ""
	if result == HTTPRequest.RESULT_SUCCESS and code == 200:
		var data = JSON.parse_string(body.get_string_from_utf8())
		if data is Dictionary:
			text = str(data.get("text", "")).strip_edges()
	else:
		_log(_explain(result, code))
	if text != "":
		log_box.add_text(text + "\n\n")  # show at once
		_log("Translated")
	# keep empty items so the order stays correct
	to_speak.append({"id": item.id, "text": text})

func _speak_next(_delta: float) -> void:
	if to_speak.is_empty() or DisplayServer.tts_is_speaking():
		return
	var next: Dictionary = to_speak[0]
	# play sentence N after sentence N+1 is heard, or after a long pause
	var next_heard: bool = captured >= next.id + 2
	var long_pause := idle >= FLUSH_SILENCE
	if not (next_heard or long_pause):
		return
	to_speak.pop_front()
	if next.text != "":
		_speak(next.text)
