extends Control

const API := "https://api.groq.com/openai/v1/"
const STT_MODEL := "whisper-large-v3-turbo"
const LLM_MODEL := "openai/gpt-oss-120b"
const KEY_FILE := "user://key.txt"
const END_SILENCE := 0.6
const MAX_LEN := 10.0
const OUT_RATE := 16000

var capture: AudioEffectCapture
var mic: AudioStreamPlayer
var http: HTTPRequest
var key_edit: LineEdit
var context_edit: LineEdit
var level: ProgressBar
var threshold: HSlider
var status: Label
var log_box: RichTextLabel
var button: Button

var running := false
var busy := false
var stage := ""          # "stt" or "llm"
var thai := ""
var history: Array = []  # [thai, english]
var queue: Array = []    # wav data
var segment := PackedVector2Array()
var voiced := 0.0
var silence := 0.0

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
	http.timeout = 30
	http.use_threads = true
	http.request_completed.connect(_on_done)
	add_child(http)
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
	context_edit = LineEdit.new()
	context_edit.placeholder_text = "Situation (e.g. work, market)"
	box.add_child(context_edit)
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
	button.custom_minimum_size.y = 100
	button.pressed.connect(_toggle)
	box.add_child(button)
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

func _toggle() -> void:
	if not running:
		if key_edit.text.strip_edges() == "":
			status.text = "Enter API key first"
			return
		if OS.get_name() == "Android" and not OS.request_permission("android.permission.RECORD_AUDIO"):
			status.text = "Allow microphone, then press START again"
			return
		var f := FileAccess.open(KEY_FILE, FileAccess.WRITE)
		f.store_string(key_edit.text.strip_edges())
		f.close()
		capture.clear_buffer()
		mic.play()
		status.text = "Listening... (VPN on)"
	else:
		mic.stop()
		http.cancel_request()
		busy = false
		stage = ""
		queue.clear()
		_reset_segment()
		status.text = "Stopped"
	running = not running
	button.text = "STOP" if running else "START"

func _reset_segment() -> void:
	segment = PackedVector2Array()
	voiced = 0.0
	silence = 0.0

func _process(_delta: float) -> void:
	if not running:
		return
	_listen()
	if not busy and not queue.is_empty():
		_transcribe(queue.pop_front())

func _listen() -> void:
	var n := capture.get_frames_available()
	if n <= 0:
		return
	var buf := capture.get_buffer(n)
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
	else:
		silence += dur
		if voiced == 0.0 and segment.size() > rate * 0.3:
			segment = segment.slice(segment.size() - int(rate * 0.3))
	if (voiced > 0.0 and silence >= END_SILENCE) or segment.size() > rate * MAX_LEN:
		if voiced >= 0.4:
			queue.append(_to_wav(segment, rate))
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

func _auth() -> String:
	return "Authorization: Bearer " + key_edit.text.strip_edges()

func _transcribe(wav: PackedByteArray) -> void:
	var b := "----godotboundary"
	var body := PackedByteArray()
	for field in [["model", STT_MODEL], ["language", "th"], ["response_format", "json"], ["temperature", "0"]]:
		body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % [b, field[0], field[1]]).to_utf8_buffer())
	body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n" % b).to_utf8_buffer())
	body.append_array(wav)
	body.append_array(("\r\n--%s--\r\n" % b).to_utf8_buffer())
	stage = "stt"
	var err := http.request_raw(API + "audio/transcriptions", [_auth(), "Content-Type: multipart/form-data; boundary=" + b], HTTPClient.METHOD_POST, body)
	busy = err == OK

func _translate() -> void:
	var prompt := "You are an interpreter. Translate the latest spoken Thai into natural, everyday English as a native speaker would say it. Use earlier lines only as context. The text comes from speech recognition, so fix obvious mishearings. Never add information. Reply with the English only."
	if context_edit.text.strip_edges() != "":
		prompt += " Situation: " + context_edit.text.strip_edges()
	var messages := [{"role": "system", "content": prompt}]
	for h in history:
		messages.append({"role": "user", "content": h[0]})
		messages.append({"role": "assistant", "content": h[1]})
	messages.append({"role": "user", "content": thai})
	var data := {"model": LLM_MODEL, "messages": messages, "reasoning_effort": "low", "include_reasoning": false, "temperature": 0.3, "max_completion_tokens": 600}
	stage = "llm"
	var err := http.request(API + "chat/completions", [_auth(), "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(data))
	busy = err == OK

func _on_done(result: int, code: int, _h: PackedStringArray, body: PackedByteArray) -> void:
	busy = false
	if result != HTTPRequest.RESULT_SUCCESS or code != 200:
		if code == 429:
			status.text = "Free limit reached (429). Wait a minute"
		elif result != HTTPRequest.RESULT_SUCCESS:
			status.text = "Cannot reach Groq. Check VPN (%d)" % result
		else:
			status.text = "%s error %d" % [stage, code]
		return
	var data = JSON.parse_string(body.get_string_from_utf8())
	if not data is Dictionary:
		return
	if stage == "stt":
		thai = str(data.get("text", "")).strip_edges()
		if thai != "":
			_translate()
	else:
		var english := str(data["choices"][0]["message"].get("content", "")).strip_edges()
		if english == "":
			return
		log_box.add_text(english + "\n\n")
		history.append([thai, english])
		if history.size() > 4:
			history.pop_front()
		status.text = "Listening..."
