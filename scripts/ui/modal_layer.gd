extends Control
## Kartu modal generik (event, hasil, tawaran, berita penting, menu jeda).
## Kartu diantre, dan game dijeda selama ada kartu yang tampil.

var _queue: Array[Dictionary] = []
var _current: Dictionary = {}
var _in_callback: bool = false

@onready var title_label: Label = %MTitle
@onready var image_rect: TextureRect = %MImage
@onready var body_label: Label = %MBody
@onready var fact_label: Label = %MFact
@onready var buttons_box: HFlowContainer = %MButtons


const CARD_W := 600.0
## Kartu tanpa teks dan gambar (menu jeda) = menu ramping: tombol bertumpuk ke bawah.
const MENU_W := 300.0
const MENU_BTN_W := 240.0
const IMG_SIZE := Vector2(256, 144)
var _scroll: ScrollContainer
var _fit_pending := false
var _card: Control
## Fakta dunia nyata + sumbernya disembunyikan di balik tombol ini supaya kartu tetap ringkas.
var _fact_btn: Button
var _fact_shown := false


func _ready() -> void:
	hide()
	# Kartu dibuat ringkas: teks panjang (berita, tonggak) bisa digulir, gambar lebih kecil.
	var vbox: VBoxContainer = body_label.get_parent()
	var card: Control = vbox.get_parent()
	_card = card
	card.custom_minimum_size = Vector2(CARD_W, 0)
	card.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	image_rect.custom_minimum_size = IMG_SIZE
	_scroll = ScrollContainer.new()
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_scroll.size_flags_horizontal = Control.SIZE_FILL
	_scroll.custom_minimum_size = Vector2(CARD_W - 20.0, 0)
	var inner := VBoxContainer.new()
	inner.custom_minimum_size = Vector2(CARD_W - 44.0, 0)
	inner.add_theme_constant_override("separation", 10)
	_scroll.add_child(inner)
	vbox.add_child(_scroll)
	vbox.move_child(_scroll, body_label.get_index())
	for n: Control in [body_label, fact_label]:
		n.reparent(inner, false)
		# Lebar tetap (tidak ikut lebar scrollbar) supaya baris teks tidak berubah-ubah dan
		# tata letak tidak berputar tanpa henti.
		n.custom_minimum_size = Vector2(CARD_W - 44.0, 0)
		n.size_flags_horizontal = Control.SIZE_FILL
	# Tombol "Tahukah kamu?" tepat di atas baris pilihan: kartu hanya menampilkan masalah, kesiapan,
	# dan pilihannya; fakta + sumber dibuka kalau pemain mau.
	_fact_btn = Button.new()
	_fact_btn.focus_mode = Control.FOCUS_NONE
	_fact_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_fact_btn.custom_minimum_size = Vector2(0, 32)
	_fact_btn.add_theme_font_size_override("font_size", 16)
	_fact_btn.tooltip_text = "Fakta dunia nyata dan sumbernya"
	_fact_btn.pressed.connect(_toggle_fact)
	_fact_btn.visible = false
	vbox.add_child(_fact_btn)
	vbox.move_child(_fact_btn, buttons_box.get_index())


## buttons: teks tombol. callback menerima index tombol yang dipilih.
## disabled: index tombol yang tidak bisa diklik (mis. pilihan yang belum terjangkau).
## fact_toggle: fakta + sumbernya disembunyikan di balik tombol "Tahukah kamu?" (kartu event).
func show_card(title: String, image: Texture2D, body: String, fact: String, buttons: Array, callback: Callable = Callable(), disabled: Array = [], fact_toggle: bool = false) -> void:
	_queue.append({"title": title, "image": image, "body": body, "fact": fact, "buttons": buttons, "callback": callback, "disabled": disabled, "fact_toggle": fact_toggle})
	Game.hold(&"modal")
	if _current.is_empty() and not _in_callback:
		_show_next()


## Buka/tutup fakta dunia nyata (dan sumbernya) di dalam kartu.
func _toggle_fact() -> void:
	Audio.sfx(&"click")
	_fact_shown = not _fact_shown
	fact_label.visible = _fact_shown
	_update_fact_btn()
	_fit_scroll.call_deferred()


func _update_fact_btn() -> void:
	_fact_btn.visible = _current.get("fact_toggle", false) and String(_current.get("fact", "")) != ""
	_fact_btn.text = "- Tahukah kamu?" if _fact_shown else "+ Tahukah kamu?"


func current_title() -> String:
	return _current.get("title", "")


## Tutup kartu sekarang tanpa memanggil callback (mis. Esc di panduan).
func dismiss() -> void:
	if _current.is_empty():
		return
	Audio.sfx(&"click")
	_current = {}
	_show_next()


## Buang semua kartu (dipakai saat permainan berakhir).
func clear_all() -> void:
	_queue.clear()
	if not _current.is_empty() or visible:
		_current = {}
		hide()
		Game.release(&"modal")


func is_busy() -> bool:
	return not _current.is_empty()


func _show_next() -> void:
	if _queue.is_empty():
		_current = {}
		hide()
		Game.release(&"modal")
		return
	_current = _queue.pop_front()
	title_label.text = _current["title"]
	image_rect.texture = _current["image"]
	image_rect.visible = _current["image"] != null
	body_label.text = _current["body"]
	fact_label.text = _current["fact"]
	# Kartu dengan fact_toggle: fakta + sumbernya tersembunyi sampai pemain menekan tombolnya.
	_fact_shown = false
	fact_label.visible = fact_label.text != "" and not _current.get("fact_toggle", false)
	_update_fact_btn()
	for c in buttons_box.get_children():
		c.queue_free()
	var labels: Array = _current["buttons"]
	var menu: bool = _current["body"] == "" and _current["fact"] == "" and _current["image"] == null
	_card.custom_minimum_size.x = MENU_W if menu else CARD_W
	_scroll.visible = not menu
	# Menu dengan banyak tombol: lebar seragam supaya susunan tidak berubah saat teks tombol
	# berganti (mis. "Musik: Nyala" -> "Musik: Mati"). Menu ramping: satu tombol per baris.
	var w := MENU_BTN_W if menu else (200.0 if labels.size() >= 4 else (186.0 if labels.size() == 3 else 160.0))
	var two_lines := false
	for t in labels:
		two_lines = two_lines or String(t).contains("\n")
	var dis: Array = _current.get("disabled", [])
	for i in labels.size():
		var b := Button.new()
		b.text = labels[i]
		b.disabled = dis.has(i)
		b.custom_minimum_size = Vector2(w, 54 if two_lines else 40)
		b.pressed.connect(_on_button.bind(i))
		buttons_box.add_child(b)
	show()
	if not _fit_pending:
		_fit_pending = true
		_fit_scroll.call_deferred()


## Tinggi area teks = isi teks, tapi tidak melebihi sisa layar (selebihnya digulir).
func _fit_scroll() -> void:
	_fit_pending = false
	if _scroll == null or not visible or not _scroll.visible:
		return
	_scroll.scroll_vertical = 0
	var content := body_label.get_combined_minimum_size().y
	if fact_label.visible:
		content += fact_label.get_combined_minimum_size().y + 10.0
	var used := title_label.get_combined_minimum_size().y + buttons_box.get_combined_minimum_size().y + 90.0
	if image_rect.visible:
		used += IMG_SIZE.y + 10.0
	var avail := maxf(120.0, get_viewport_rect().size.y - 80.0 - used)
	_scroll.custom_minimum_size = Vector2(CARD_W - 20.0, minf(content, avail))


func _on_button(index: int) -> void:
	Audio.sfx(&"click")
	var cb: Callable = _current["callback"]
	_current = {}
	_in_callback = true
	if cb.is_valid():
		cb.call(index)
	_in_callback = false
	_show_next()
